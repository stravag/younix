{ config, inputs, lib, pkgs, ... }:

let
  host = "127.0.0.1";
  port = 8095;
  stateDir = "/var/lib/filebrowser-quantum";
  cacheDir = "/var/cache/filebrowser-quantum";

  # Pull FileBrowser Quantum v2.x from nixpkgs-unstable (nixos-26.05 ships 1.5.x)
  # so we start directly on the v2 config schema and native OIDC support.
  unstablePkgs = import inputs.nixpkgs-unstable {
    system = pkgs.stdenv.hostPlatform.system;
    config = config.nixpkgs.config;
  };
  filebrowserPkg = unstablePkgs.filebrowser-quantum;
in
{
  # Encrypted Pocket ID OIDC client credentials from secrets/secrets.yaml (`filebrowser.*`).
  sops.secrets."filebrowser/oidc_client_id" = {
    owner = "filebrowser";
    group = "filebrowser";
    mode = "0400";
    restartUnits = [ "filebrowser-quantum.service" ];
  };

  sops.secrets."filebrowser/oidc_client_secret" = {
    owner = "filebrowser";
    group = "filebrowser";
    mode = "0400";
    restartUnits = [ "filebrowser-quantum.service" ];
  };

  # Render FileBrowser Quantum v2 config via sops.templates so the personal domain
  # (`issuerUrl`) and OIDC client credentials never enter Git or the Nix store.
  # Background indexing is disabled per source (`folderPath: "/"`, `viewable: true`)
  # so FileBrowser Quantum never periodically crawls `/mnt/data/*` and wakes
  # spun-down HDDs managed by `hd-idle`.
  sops.templates."filebrowser-quantum.yaml" = {
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [ "filebrowser-quantum.service" ];
    content = ''
      http:
        listen: ${host}
        port: ${toString port}
        trustProxyHeaders: true

      server:
        database:
          path: ${stateDir}/filebrowser.sqlite
        cacheDir: ${cacheDir}
        # Match Samba's 0660/2770 group-writable permissions (FileBrowser Quantum
        # applies explicit chmod using these values, overriding systemd UMask).
        filesystem:
          createFilePermission: "660"
          createDirectoryPermission: "2770"
        sources:
          - name: Share
            path: /mnt/data/share
            config:
              defaultEnabled: true
              rules:
                - folderPath: "/"
                  viewable: true
          - name: Media
            path: /mnt/data/media
            config:
              defaultEnabled: true
              rules:
                - folderPath: "/"
                  viewable: true
          - name: Photos
            path: /mnt/data/photos
            config:
              defaultEnabled: true
              rules:
                - folderPath: "/"
                  viewable: true

      auth:
        methods:
          noauth: false
          password:
            enabled: false
          oidc:
            enabled: true
            clientId: "${config.sops.placeholder."filebrowser/oidc_client_id"}"
            clientSecret: "${config.sops.placeholder."filebrowser/oidc_client_secret"}"
            issuerUrl: "https://auth.${config.sops.placeholder."caddy/domain"}"
            scopes: "openid email profile groups"
            userIdentifier: "preferred_username"
            adminGroup: "admins"

      frontend:
        name: "younix Files"
    '';
  };
  users.groups.filebrowser = { };

  users.users.filebrowser = {
    isSystemUser = true;
    group = "filebrowser";
    # Join the Samba share groups so FileBrowser Quantum can read/write
    # `/mnt/data/{share,media,photos}` while preserving group ownership.
    extraGroups = [ "share" "media" "photos" ];
    home = stateDir;
  };

  systemd.services.filebrowser-quantum = {
    description = "FileBrowser Quantum Web File Manager";
    wantedBy = [ "multi-user.target" ];
    after = [
      "network.target"
      "mnt-data.mount"
      "younix-samba-dirs.service"
    ];
    wants = [ "younix-samba-dirs.service" ];
    requires = [ "mnt-data.mount" ];

    path = [ pkgs.ffmpeg ];

    serviceConfig = {
      User = "filebrowser";
      Group = "filebrowser";
      # Match Samba's group-writable 0660/2770 model (combined with setgid on
      # `/mnt/data/{share,media,photos}`) so uploads stay writable via SMB.
      UMask = "0007";

      StateDirectory = "filebrowser-quantum";
      StateDirectoryMode = "0750";
      CacheDirectory = "filebrowser-quantum";
      CacheDirectoryMode = "0750";
      WorkingDirectory = stateDir;

      # Pass the rendered config via systemd LoadCredential so FileBrowser Quantum v2
      # can list its config directory (%d) without needing read access to /run/secrets/rendered.
      LoadCredential = "config.yaml:${config.sops.templates."filebrowser-quantum.yaml".path}";
      ExecStart = "${lib.getExe filebrowserPkg} -c %d/config.yaml";
      Restart = "on-failure";
      RestartSec = "5s";

      # Hardening
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
      ReadWritePaths = [
        "/mnt/data/share"
        "/mnt/data/media"
        "/mnt/data/photos"
      ];

      # Resource limits (8 GB RAM NAS)
      MemoryHigh = "256M";
      MemoryMax = "512M";
    };
  };

  # Expose FileBrowser Quantum over HTTPS at https://files.<domain> via Caddy (LAN + tailscale0).
  younix.proxy.routes.files = {
    upstream = "${host}:${toString port}";
  };
}
