{ config, lib, ... }:

let
  host = "127.0.0.1";
  port = 1411;
  dbName = "pocket-id";
  dbUser = "pocket-id";
in
{
  assertions = [
    {
      assertion = config.services.caddy.enable;
      message = "modules/services/pocket-id.nix requires modules/access/proxy.nix (services.caddy.enable = true) for HTTPS (required by WebAuthn passkeys).";
    }
  ];

  # Encrypted Pocket ID encryption key from secrets/secrets.yaml (`pocket_id.*`).
  sops.secrets."pocket_id/encryption_key" = {
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [ "pocket-id.service" ];
  };

  # Render APP_URL (using the encrypted Caddy base domain) and ENCRYPTION_KEY
  # into a root-owned systemd EnvironmentFile so neither the personal domain nor
  # the encryption key ever appears in this public repository.
  sops.templates."pocket-id.env" = {
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [ "pocket-id.service" ];
    content = ''
      APP_URL=https://auth.${config.sops.placeholder."caddy/domain"}
      ENCRYPTION_KEY=${config.sops.placeholder."pocket_id/encryption_key"}
    '';
  };

  # Provision a dedicated PostgreSQL database on the shared NVMe PostgreSQL
  # instance (automatically dumped nightly by `services.postgresqlBackup` and
  # mirrored to `/mnt/data/backups/postgres` + offsite `restic`).
  services.postgresql = {
    enable = true;
    ensureDatabases = [ dbName ];
    ensureUsers = [
      {
        name = dbUser;
        ensureDBOwnership = true;
      }
    ];
  };

  # Native Pocket ID passkey-only OIDC identity provider:
  # - Bound to loopback behind Caddy HTTPS at https://auth.<domain> (LAN + tailscale0)
  # - Backed by local PostgreSQL over Unix socket peer auth (`/run/postgresql`)
  # - OIDC signing keys are stored in PostgreSQL and encrypted with `ENCRYPTION_KEY`,
  #   so nightly DB dumps capture all identity & key state atomically
  services.pocket-id = {
    enable = true;
    user = dbUser;
    group = dbUser;

    settings = {
      HOST = host;
      PORT = port;
      TRUST_PROXY = true;
      ALLOW_INSECURE_CALLBACK_URLS = false;
      ANALYTICS_DISABLED = true;
      VERSION_CHECK_DISABLED = true;
      DB_CONNECTION_STRING = "postgresql:///${dbName}?host=/run/postgresql&user=${dbUser}";
    };
  };

  systemd.services.pocket-id = {
    after = [ "postgresql.service" ];
    requires = [ "postgresql.service" ];
    serviceConfig = {
      # Load sops-rendered env file AFTER NixOS's generated `pocket-id-env-vars`
      # so `APP_URL=https://auth.<domain>` overrides the module's default `http://localhost`.
      EnvironmentFile = lib.mkAfter [
        config.sops.templates."pocket-id.env".path
      ];
      MemoryHigh = "128M";
      MemoryMax = "256M";
    };
  };

  # Register Pocket ID HTTPS route (https://auth.<domain>).
  # Passkey-only with signups disabled, vetted for public exposure via hosts/younix/server.nix.
  younix.access.routes.auth = {
    upstream = "${host}:${toString port}";
    allowPublic = true;
  };
}
