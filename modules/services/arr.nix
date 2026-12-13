{ config, lib, pkgs, ... }:

let
  downloadsRoot = "/mnt/data/media/downloads";
  # Stage active/unpacking Usenet downloads on the 1 TB NVMe to avoid random
  # I/O thrashing on spinning HDDs; unpacked files stream sequentially once into
  # `completeDir` on MergerFS for instant atomic moves into movies/shows.
  incompleteDir = "/var/cache/sabnzbd/incomplete";
  completeDir = "${downloadsRoot}/complete";

  # Ensure download subdirectories exist with `root:media` + `2770` (setgid)
  # once /mnt/data is mounted, matching modules/samba.nix and FileBrowser so
  # SABnzbd, Radarr, Sonarr, Jellyfin, and Samba share seamless write access
  # and atomic moves across MergerFS.
  arrDirsScript = pkgs.writeShellScript "younix-arr-dirs" ''
    set -euo pipefail

    if ! ${pkgs.util-linux}/bin/mountpoint -q /mnt/data; then
      echo "Skipping ${downloadsRoot}: /mnt/data is not mounted."
      exit 0
    fi

    for dir in \
      ${lib.escapeShellArg downloadsRoot} \
      ${lib.escapeShellArg completeDir} \
      ${lib.escapeShellArg "${completeDir}/movies"} \
      ${lib.escapeShellArg "${completeDir}/shows"}; do
      ${pkgs.coreutils}/bin/mkdir -p "$dir"
      ${pkgs.coreutils}/bin/chown root:media "$dir"
      ${pkgs.coreutils}/bin/chmod 2770 "$dir"
    done
  '';
in
{
  assertions = [
    {
      assertion = builtins.hasAttr "media" config.users.groups;
      message = "modules/services/arr.nix expects the 'media' group (defined in modules/samba.nix) for access to /mnt/data/media.";
    }
    {
      assertion = config.services.caddy.enable;
      message = "modules/services/arr.nix requires modules/access/proxy.nix (services.caddy.enable = true) for HTTPS routing and sabnzbd host_whitelist.";
    }
  ];

  # SABnzbd depends on `unrar` (unfreeRedistributable) to unpack Usenet RAR
  # archives. Keep unfree packages tightly allowlisted to just `unrar`.
  nixpkgs.config.allowUnfreePredicate = pkg:
    builtins.elem (lib.getName pkg) [ "unrar" ];

  # ---------------------------------------------------------------------------
  # Encrypted secrets (`secrets/secrets.yaml` under `arr.*`)
  #
  # Pins all *arr/SABnzbd API keys and Eweka credentials declaratively via
  # sops-nix so keys survive rebuilds/reinstalls without re-pairing clients.
  # ---------------------------------------------------------------------------
  sops.secrets = {
    "arr/radarr_api_key" = {
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = [
        "radarr.service"
        "bazarr.service"
      ];
    };
    "arr/sonarr_api_key" = {
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = [
        "sonarr.service"
        "bazarr.service"
      ];
    };
    "arr/prowlarr_api_key" = {
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = [ "prowlarr.service" ];
    };
    "arr/sabnzbd_api_key" = {
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = [ "sabnzbd.service" ];
    };
    "arr/sabnzbd_nzb_key" = {
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = [ "sabnzbd.service" ];
    };
    "arr/eweka_username" = {
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = [ "sabnzbd.service" ];
    };
    "arr/eweka_password" = {
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = [ "sabnzbd.service" ];
    };
    "arr/bazarr_api_key" = {
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = [ "bazarr.service" ];
    };
    "arr/opensubtitles_username" = {
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = [ "bazarr.service" ];
    };
    "arr/opensubtitles_password" = {
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = [ "bazarr.service" ];
    };
  };

  sops.templates = {
    # Merged into sabnzbd.ini at startup via `services.sabnzbd.secretFiles`
    "sabnzbd-secrets.ini" = {
      owner = config.services.sabnzbd.user;
      group = config.services.sabnzbd.group;
      mode = "0400";
      restartUnits = [ "sabnzbd.service" ];
      content = ''
        [misc]
        host_whitelist = sabnzbd.${config.sops.placeholder."caddy/domain"}, younix.local, localhost, 127.0.0.1
        api_key = ${config.sops.placeholder."arr/sabnzbd_api_key"}
        nzb_key = ${config.sops.placeholder."arr/sabnzbd_nzb_key"}

        [servers]
        [[news.eweka.nl]]
        name = news.eweka.nl
        displayname = Eweka
        host = news.eweka.nl
        port = 563
        username = ${config.sops.placeholder."arr/eweka_username"}
        password = ${config.sops.placeholder."arr/eweka_password"}
        connections = 20
        ssl = 1
        ssl_verify = 2
        ssl_ciphers = ""
        enable = 1
        required = 0
        optional = 0
        retention = 0
        expire_date = ""
        quota = ""
        usage_at_start = 0
        priority = 0
        notes = ""
      '';
    };

    # Systemd EnvironmentFiles (read by root before dropping privileges, so
    # they work uniformly for static users and Prowlarr's DynamicUser).
    "radarr.env" = {
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = [ "radarr.service" ];
      content = ''
        RADARR__AUTH__APIKEY=${config.sops.placeholder."arr/radarr_api_key"}
      '';
    };

    "sonarr.env" = {
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = [ "sonarr.service" ];
      content = ''
        SONARR__AUTH__APIKEY=${config.sops.placeholder."arr/sonarr_api_key"}
      '';
    };

    "prowlarr.env" = {
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = [ "prowlarr.service" ];
      content = ''
        PROWLARR__AUTH__APIKEY=${config.sops.placeholder."arr/prowlarr_api_key"}
      '';
    };
  };

  # Provision NVMe staging directory for incomplete Usenet downloads
  systemd.tmpfiles.rules = [
    "d /var/cache/sabnzbd 0770 ${config.services.sabnzbd.user} ${config.services.sabnzbd.group} -"
    "d ${incompleteDir} 0770 ${config.services.sabnzbd.user} ${config.services.sabnzbd.group} -"
  ];

  # Provision /mnt/data/media/downloads/complete/{movies,shows} on boot
  systemd.services.younix-arr-dirs = {
    description = "Ensure *arr / SABnzbd download directories and permissions exist";
    after = [
      "mnt-data.mount"
      "younix-samba-dirs.service"
    ];
    wants = [
      "mnt-data.mount"
      "younix-samba-dirs.service"
    ];
    before = [
      "sabnzbd.service"
      "radarr.service"
      "sonarr.service"
    ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = arrDirsScript;
    };
  };

  # ---------------------------------------------------------------------------
  # 1. SABnzbd — 100% declarative Usenet download client (Eweka via sops-nix)
  # ---------------------------------------------------------------------------
  services.sabnzbd = {
    enable = true;
    group = "media";
    openFirewall = false;
    # Keep sabnzbd.ini writable so SABnzbd doesn't warn "Cannot write to INI file"
    # at runtime; NixOS's preStart still merges `settings` + `secretFiles` on every start.
    allowConfigWrite = true;

    secretFiles = [
      config.sops.templates."sabnzbd-secrets.ini".path
    ];

    settings = {
      misc = {
        host = "127.0.0.1";
        port = 8080;
        download_dir = incompleteDir;
        download_free = "20G";
        complete_dir = completeDir;
        # Match Samba's group-writable model for /mnt/data/media: SABnzbd
        # applies this mode to folders (770) and strips the execute bit on files (660).
        permissions = "770";
        # Allow Full Web UI + API access via the LAN + Tailscale Caddy reverse proxy
        # (SABnzbd treats Tailscale 100.64.x.x IPs as external).
        inet_exposure = 4;
      };

      categories = {
        "*" = {
          name = "*";
          order = 0;
          pp = "3";
          script = "None";
          dir = "";
          priority = 0;
        };
        movies = {
          name = "movies";
          order = 1;
          pp = "";
          script = "Default";
          dir = "movies";
          priority = -100;
        };
        shows = {
          name = "shows";
          order = 2;
          pp = "";
          script = "Default";
          dir = "shows";
          priority = -100;
        };
        tv = {
          name = "tv";
          order = 3;
          pp = "";
          script = "Default";
          dir = "shows";
          priority = -100;
        };
      };
    };
  };

  systemd.services.sabnzbd = {
    after = [
      "mnt-data.mount"
      "younix-samba-dirs.service"
      "younix-arr-dirs.service"
    ];
    wants = [
      "mnt-data.mount"
      "younix-samba-dirs.service"
      "younix-arr-dirs.service"
    ];
    serviceConfig = {
      CacheDirectory = "sabnzbd";
      CacheDirectoryMode = "0770";
      UMask = lib.mkForce "0007";
      Nice = 5;
      IOSchedulingClass = "best-effort";
      IOSchedulingPriority = 6;
      MemoryHigh = "512M";
      MemoryMax = "1G";
    };
  };

  # ---------------------------------------------------------------------------
  # 2. Prowlarr — Indexer manager (syncs Usenet indexers to Radarr & Sonarr)
  # ---------------------------------------------------------------------------
  services.prowlarr = {
    enable = true;
    openFirewall = false;
    settings = {
      server = {
        bindaddress = "127.0.0.1";
        port = 9696;
      };
      auth = {
        method = "Forms";
        required = "Enabled";
      };
      log.analyticsEnabled = false;
    };
  };

  systemd.services.prowlarr.serviceConfig = {
    EnvironmentFile = [ config.sops.templates."prowlarr.env".path ];
    MemoryHigh = "256M";
    MemoryMax = "512M";
  };

  # ---------------------------------------------------------------------------
  # 3. Radarr — Movie manager (/mnt/data/media/movies)
  # ---------------------------------------------------------------------------
  services.radarr = {
    enable = true;
    group = "media";
    openFirewall = false;
    settings = {
      server = {
        bindaddress = "127.0.0.1";
        port = 7878;
      };
      auth = {
        method = "Forms";
        required = "Enabled";
      };
      log.analyticsEnabled = false;
    };
  };

  systemd.services.radarr = {
    after = [
      "mnt-data.mount"
      "younix-samba-dirs.service"
      "younix-arr-dirs.service"
    ];
    wants = [
      "mnt-data.mount"
      "younix-samba-dirs.service"
      "younix-arr-dirs.service"
    ];
    serviceConfig = {
      EnvironmentFile = [ config.sops.templates."radarr.env".path ];
      UMask = lib.mkForce "0007";
      MemoryHigh = "384M";
      MemoryMax = "768M";
    };
  };

  # ---------------------------------------------------------------------------
  # 4. Sonarr — TV show manager (/mnt/data/media/shows)
  # ---------------------------------------------------------------------------
  services.sonarr = {
    enable = true;
    group = "media";
    openFirewall = false;
    settings = {
      server = {
        bindaddress = "127.0.0.1";
        port = 8989;
      };
      auth = {
        method = "Forms";
        required = "Enabled";
      };
      log.analyticsEnabled = false;
    };
  };

  systemd.services.sonarr = {
    after = [
      "mnt-data.mount"
      "younix-samba-dirs.service"
      "younix-arr-dirs.service"
    ];
    wants = [
      "mnt-data.mount"
      "younix-samba-dirs.service"
      "younix-arr-dirs.service"
    ];
    serviceConfig = {
      EnvironmentFile = [ config.sops.templates."sonarr.env".path ];
      UMask = lib.mkForce "0007";
      MemoryHigh = "384M";
      MemoryMax = "768M";
    };
  };

  # ---------------------------------------------------------------------------
  # 5. Bazarr — Subtitle manager (declaratively wired to Radarr + Sonarr)
  # ---------------------------------------------------------------------------
  services.bazarr = {
    enable = true;
    group = "media";
    openFirewall = false;
    settings = {
      general = {
        ip = "127.0.0.1";
        port = 6767;
        base_url = "";
        use_sonarr = true;
        use_radarr = true;
        # Respect embedded MKV subtitle tracks before searching external providers.
        use_embedded_subs = true;
        # Match Samba / Radarr / Sonarr group-writable `media` permissions (`0660`).
        chmod_enabled = true;
        chmod = "0660";
        utf8_encode = true;
        # Protect OpenSubtitles free daily quota and HDD spindown: never spend
        # downloads upgrading existing subtitles, back off misses, and only run
        # background wanted searches once per day.
        upgrade_subs = false;
        adaptive_searching = true;
        wanted_search_frequency = 24;
        wanted_search_frequency_movie = 24;
        enabled_providers = [
          "opensubtitlescom"
          "podnapisi"
          "gestdown"
          "tvsubtitles"
          "yifysubtitles"
        ];
      };
      auth = {
        apikey._secret = config.sops.secrets."arr/bazarr_api_key".path;
      };
      opensubtitlescom = {
        username._secret = config.sops.secrets."arr/opensubtitles_username".path;
        password._secret = config.sops.secrets."arr/opensubtitles_password".path;
        use_hash = true;
      };
      # Automatic audio-based subtitle sync (ffsubsync) for non-exact matches.
      subsync = {
        use_subsync = true;
        max_offset_seconds = 60;
        use_subsync_threshold = true;
        subsync_threshold = 90;
        use_subsync_movie_threshold = true;
        subsync_movie_threshold = 70;
      };
      sonarr = {
        ip = "127.0.0.1";
        port = 8989;
        base_url = "";
        ssl = false;
        apikey._secret = config.sops.secrets."arr/sonarr_api_key".path;
        only_monitored = true;
        # Align full disk/library sync with the 03:00–04:00 nightly HDD wake window.
        full_update = "Daily";
        full_update_hour = 3;
      };
      radarr = {
        ip = "127.0.0.1";
        port = 7878;
        base_url = "";
        ssl = false;
        apikey._secret = config.sops.secrets."arr/radarr_api_key".path;
        only_monitored = true;
        full_update = "Daily";
        full_update_hour = 3;
      };
      # Nightly atomic SQLite online `.backup` + offsite restic is handled by
      # modules/backups.nix, so skip redundant in-app backup zip archives.
      backup.frequency = "Manually";
      analytics.enabled = false;
    };
  };

  systemd.services.bazarr = {
    after = [
      "mnt-data.mount"
      "younix-samba-dirs.service"
      "radarr.service"
      "sonarr.service"
    ];
    wants = [
      "mnt-data.mount"
      "younix-samba-dirs.service"
      "radarr.service"
      "sonarr.service"
    ];
    serviceConfig = {
      UMask = lib.mkForce "0007";
      Nice = 10;
      IOSchedulingClass = "best-effort";
      IOSchedulingPriority = 6;
      MemoryHigh = "512M";
      MemoryMax = "1G";
    };
  };

  # ---------------------------------------------------------------------------
  # 6. Seerr — Media discovery & request UI (Jellyfin + Radarr + Sonarr)
  # ---------------------------------------------------------------------------
  services.seerr = {
    enable = true;
    openFirewall = false;
  };

  systemd.services.seerr = {
    after = [
      "jellyfin.service"
      "radarr.service"
      "sonarr.service"
    ];
    wants = [
      "jellyfin.service"
      "radarr.service"
      "sonarr.service"
    ];
    environment = {
      HOST = "127.0.0.1";
    };
    serviceConfig = {
      MemoryHigh = "384M";
      MemoryMax = "768M";
    };
  };

  # ---------------------------------------------------------------------------
  # 7. Caddy HTTPS reverse-proxy routes (private LAN + Tailscale only)
  # ---------------------------------------------------------------------------
  younix.access.routes = {
    sabnzbd.upstream = "127.0.0.1:8080";
    prowlarr.upstream = "127.0.0.1:9696";
    radarr.upstream = "127.0.0.1:7878";
    sonarr.upstream = "127.0.0.1:8989";
    bazarr.upstream = "127.0.0.1:6767";
    requests.upstream = "127.0.0.1:5055";
  };
}
