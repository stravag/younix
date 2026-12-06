{ config, lib, pkgs, ... }:

let
  host = "127.0.0.1";
  port = 28981;

  nvmeDataDir = "/var/lib/paperless";
  consumeParentDir = "/var/lib/paperless-inbox";
  consumeDir = "${consumeParentDir}/consume";
  hddMediaDir = "/mnt/data/documents";

  paperlessDirsScript = pkgs.writeShellScript "younix-paperless-dirs" ''
    set -euo pipefail

    # Keep the NVMe consume inbox parent restricted to the `inbox` group so
    # Samba users and the `paperless` service can access `consume/` without
    # loosening permissions on `/var/lib/paperless` or exposing the inbox to
    # other local users.
    ${pkgs.coreutils}/bin/install -d -m 0750 -o root -g inbox ${lib.escapeShellArg consumeParentDir}

    # Never create directories under /mnt/data if the MergerFS HDD pool is unmounted.
    if ! ${pkgs.util-linux}/bin/mountpoint -q /mnt/data; then
      echo "Skipping ${hddMediaDir}: /mnt/data is not mounted."
      exit 0
    fi

    ${pkgs.coreutils}/bin/mkdir -p ${lib.escapeShellArg hddMediaDir}
    ${pkgs.coreutils}/bin/chown paperless:paperless ${lib.escapeShellArg hddMediaDir}
    ${pkgs.coreutils}/bin/chmod 0750 ${lib.escapeShellArg hddMediaDir}

    for sub in documents documents/originals documents/archive documents/thumbnails; do
      ${pkgs.coreutils}/bin/mkdir -p ${lib.escapeShellArg hddMediaDir}/"$sub"
      ${pkgs.coreutils}/bin/chown paperless:paperless ${lib.escapeShellArg hddMediaDir}/"$sub"
      ${pkgs.coreutils}/bin/chmod 0750 ${lib.escapeShellArg hddMediaDir}/"$sub"
    done
  '';

  paperlessUnits = [
    "paperless-web.service"
    "paperless-task-queue.service"
    "paperless-consumer.service"
    "paperless-scheduler.service"
  ];
in
{
  assertions = [
    {
      assertion = builtins.hasAttr "inbox" config.users.groups;
      message = "modules/services/paperless.nix expects the 'inbox' group (defined in modules/samba.nix) for the Samba consume share.";
    }
  ];

  # Encrypted Paperless-ngx secrets from secrets/secrets.yaml (`paperless.*`).
  sops.secrets."paperless/admin_password" = {
    owner = "paperless";
    group = "paperless";
    mode = "0400";
    restartUnits = [ "paperless-web.service" ];
  };

  sops.secrets."paperless/secret_key" = {
    owner = "paperless";
    group = "paperless";
    mode = "0400";
    restartUnits = paperlessUnits;
  };

  sops.secrets."paperless/oidc_client_id" = {
    owner = "paperless";
    group = "paperless";
    mode = "0400";
    restartUnits = [ "paperless-web.service" ];
  };

  # Render PAPERLESS_URL (using the encrypted Caddy base domain), Django
  # SECRET_KEY, and Pocket ID OIDC provider config (Public Client + PKCE so both
  # Paperless Web and Swift Paperless iOS share the same client) into an env file
  # so no personal domain or secret lives in Git.
  sops.templates."paperless.env" = {
    owner = "paperless";
    group = "paperless";
    mode = "0400";
    restartUnits = paperlessUnits;
    content = ''
      PAPERLESS_URL=https://docs.${config.sops.placeholder."caddy/domain"}
      PAPERLESS_SECRET_KEY=${config.sops.placeholder."paperless/secret_key"}
      PAPERLESS_SOCIALACCOUNT_PROVIDERS={"openid_connect":{"OAUTH_PKCE_ENABLED":true,"SCOPE":["openid","profile","email","groups"],"APPS":[{"provider_id":"pocket-id","name":"Pocket ID","client_id":"${config.sops.placeholder."paperless/oidc_client_id"}","settings":{"server_url":"https://auth.${config.sops.placeholder."caddy/domain"}/.well-known/openid-configuration"}}]}}
      PAPERLESS_DISABLE_REGULAR_LOGIN=true
    '';
  };

  # Provision a dedicated PostgreSQL database on the shared NVMe PostgreSQL
  # instance (automatically backed up nightly by modules/backups.nix).
  services.postgresql = {
    enable = true;
    ensureDatabases = [ "paperless" ];
    ensureUsers = [
      {
        name = "paperless";
        ensureDBOwnership = true;
      }
    ];
  };

  # Native Paperless-ngx document management with:
  # - Hybrid storage:
  #   * /mnt/data/documents       — archived PDFs, originals, and thumbnails on HDD pool
  #   * /var/lib/paperless        — search index & classification model on 1 TB NVMe
  #   * /var/lib/paperless-inbox/consume — NVMe-backed Samba `inbox` share (native inotify,
  #     never wakes sleeping HDDs while idle)
  #   * PostgreSQL & Redis on the 1 TB NVMe SSD
  # - English + German OCR (`eng+deu`), PDF/image ingestion (Tika/Gotenberg disabled
  #   to keep RAM usage lean on 8 GB)
  # - HTTPS access via Caddy at https://docs.<domain> (LAN + tailscale0)
  services.paperless = {
    enable = true;
    address = host;
    inherit port;

    dataDir = nvmeDataDir;
    mediaDir = hddMediaDir;
    consumptionDir = consumeDir;
    # Parent `/var/lib/paperless-inbox` is `0750 root:inbox`, so only `inbox`
    # group members (Samba users + `paperless`) can traverse into `consume/`.
    consumptionDirIsPublic = true;

    configureTika = false;
    passwordFile = config.sops.secrets."paperless/admin_password".path;
    environmentFile = config.sops.templates."paperless.env".path;

    settings = {
      # Shared local PostgreSQL over Unix socket (peer auth as `paperless`).
      PAPERLESS_DBENGINE = "postgresql";
      PAPERLESS_DBHOST = "/run/postgresql";
      PAPERLESS_DBNAME = "paperless";
      PAPERLESS_DBUSER = "paperless";

      PAPERLESS_ADMIN_USER = "admin";
      PAPERLESS_TIME_ZONE = "Europe/Zurich";
      PAPERLESS_ENABLE_UPDATE_CHECK = false;

      # Pocket ID OIDC SSO via django-allauth (provider config rendered in paperless.env
      # with PAPERLESS_DISABLE_REGULAR_LOGIN=true; for break-glass recovery, temporarily
      # flip that flag to false and log in with `admin` + `paperless/admin_password`).
      PAPERLESS_APPS = "allauth.socialaccount.providers.openid_connect";
      PAPERLESS_SOCIAL_AUTO_SIGNUP = true;
      PAPERLESS_SOCIAL_ACCOUNT_ALLOW_SIGNUPS = true;

      # OCR: English + German; auto-detects already-searchable PDFs to preserve crisp text.
      PAPERLESS_OCR_LANGUAGE = "eng+deu";
      PAPERLESS_OCR_MODE = "auto";
      PAPERLESS_OCR_USER_ARGS = builtins.toJSON {
        continue_on_soft_render_error = true;
      };

      # Tuned for Pentium Gold 8505 + 8 GB RAM so OCR bursts stay quiet and
      # never starve interactive services or hit OOM.
      PAPERLESS_WEBSERVER_WORKERS = 1;
      PAPERLESS_TASK_WORKERS = 1;
      PAPERLESS_THREADS_PER_WORKER = 2;

      # Samba / macOS Finder-friendly consumption inbox (rely on Paperless-ngx
      # v3.5+'s built-in ignore patterns for .DS_Store / macOS clutter).
      PAPERLESS_CONSUMER_RECURSIVE = true;

      # Align HDD-touching periodic maintenance tasks with the nightly
      # 03:00-04:00 backup/SnapRAID window so sleeping HDDs wake once per night.
      PAPERLESS_EMPTY_TRASH_TASK_CRON = "25 3 * * *";
      PAPERLESS_SANITY_TASK_CRON = "30 3 * * 0";

      # OIDC Group Sync
      PAPERLESS_SOCIAL_ACCOUNT_SYNC_GROUPS = true;
      # grant Superuser/Staff automatically to members of your `admin` group
      PAPERLESS_SOCIAL_ACCOUNT_SYNC_SUPERUSER_GROUP = "admin";
      PAPERLESS_SOCIAL_ACCOUNT_SYNC_STAFF_GROUP = "admin";
    };
  };

  # Join the Samba `inbox` group so Paperless can read and remove files dropped
  # via SMB into `/var/lib/paperless-inbox/consume`.
  users.users.paperless.extraGroups = [ "inbox" ];

  # Ensure the inbox parent dir and mount-safe HDD mediaDir exist before Paperless starts.
  systemd.services.younix-paperless-dirs = {
    description = "Ensure Paperless-ngx NVMe inbox and HDD document directories exist";
    after = [ "mnt-data.mount" ];
    wants = [ "mnt-data.mount" ];
    before = [ "younix-samba-dirs.service" ] ++ paperlessUnits;
    wantedBy = [ "multi-user.target" ] ++ paperlessUnits;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = paperlessDirsScript;
    };
  };

  # Order all Paperless services after PostgreSQL and /mnt/data, and guard against
  # writing documents onto the root NVMe if the MergerFS HDD pool is unmounted.
  systemd.services.paperless-web = {
    after = [
      "mnt-data.mount"
      "postgresql.service"
      "younix-paperless-dirs.service"
    ];
    wants = [
      "mnt-data.mount"
      "younix-paperless-dirs.service"
    ];
    requires = [ "postgresql.service" ];
    unitConfig.ConditionPathIsMountPoint = "/mnt/data";
    serviceConfig = {
      # PrivateUsers=true only maps User=/Group= into the user namespace, so
      # files owned by `ranil:inbox` (0660) appear as `nobody:nogroup`.
      PrivateUsers = lib.mkForce false;
      SupplementaryGroups = [ "inbox" ];
      MemoryHigh = "512M";
      MemoryMax = "768M";
      OOMScoreAdjust = 200;
    };
  };

  systemd.services.paperless-task-queue = {
    after = [
      "mnt-data.mount"
      "postgresql.service"
      "younix-paperless-dirs.service"
    ];
    wants = [
      "mnt-data.mount"
      "younix-paperless-dirs.service"
    ];
    requires = [ "postgresql.service" ];
    unitConfig.ConditionPathIsMountPoint = "/mnt/data";
    serviceConfig = {
      PrivateUsers = lib.mkForce false;
      SupplementaryGroups = [ "inbox" ];
      Nice = 10;
      IOSchedulingClass = "best-effort";
      IOSchedulingPriority = 7;
      CPUQuota = "200%";
      MemoryHigh = "1024M";
      MemoryMax = "1536M";
      OOMScoreAdjust = 400;
    };
  };

  systemd.services.paperless-consumer = {
    after = [
      "mnt-data.mount"
      "postgresql.service"
      "younix-samba-dirs.service"
      "younix-paperless-dirs.service"
    ];
    wants = [
      "mnt-data.mount"
      "younix-samba-dirs.service"
      "younix-paperless-dirs.service"
    ];
    requires = [ "postgresql.service" ];
    unitConfig.ConditionPathIsMountPoint = "/mnt/data";
    serviceConfig = {
      PrivateUsers = lib.mkForce false;
      SupplementaryGroups = [ "inbox" ];
      MemoryHigh = "256M";
      MemoryMax = "384M";
      OOMScoreAdjust = 300;
    };
  };

  systemd.services.paperless-scheduler = {
    after = [
      "mnt-data.mount"
      "postgresql.service"
      "younix-paperless-dirs.service"
    ];
    wants = [
      "mnt-data.mount"
      "younix-paperless-dirs.service"
    ];
    requires = [ "postgresql.service" ];
    unitConfig.ConditionPathIsMountPoint = "/mnt/data";
    serviceConfig = {
      MemoryHigh = "256M";
      MemoryMax = "384M";
      OOMScoreAdjust = 300;
    };
  };

  # Register Paperless-ngx HTTPS route (https://docs.<domain>) and CrowdSec whitelist.
  # Hardened for public exposure:
  # - Regular web login is disabled (`PAPERLESS_DISABLE_REGULAR_LOGIN=true`, passkey Pocket ID OIDC)
  # - `/admin/*` and `/api/token/*` (DRF password-to-token exchange) are restricted strictly
  #   to LAN + Tailscale so bots cannot probe or brute-force the local `admin` password.
  younix.access = {
    routes.docs = {
      upstream = "${host}:${toString port}";
      allowPublic = true;
      extraConfig = ''
        @paperless_password_endpoints {
          path /admin /admin/* /api/token /api/token/*
          not remote_ip private_ranges 100.64.0.0/10 fd7a:115c:a1e0::/48
        }
        handle @paperless_password_endpoints {
          abort
        }
      '';
    };

    crowdsec.whitelists = [
      {
        name = "younix/paperless-whitelist";
        description = "Prevent false-positive http-crawl-non_statics bans while scrolling Paperless thumbnails & previews";
        filter = "evt.Meta.log_type == 'http_access-log'";
        whitelist = {
          reason = "Paperless-ngx authenticated document thumbnail, preview, and metadata traffic";
          expression = [
            "evt.Meta.target_fqdn startsWith 'docs.' && evt.Meta.http_status in ['200', '201', '204', '206', '304'] && (evt.Meta.http_path startsWith '/api/documents/' || evt.Meta.http_path startsWith '/api/tags/' || evt.Meta.http_path startsWith '/api/correspondents/' || evt.Meta.http_path startsWith '/api/document_types/' || evt.Meta.http_path startsWith '/api/saved_views/' || evt.Meta.http_path startsWith '/api/storage_paths/')"
          ];
        };
      }
    ];
  };
}
