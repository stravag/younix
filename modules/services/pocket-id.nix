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

  # Encrypted Pocket ID encryption key and SMTP relay credentials from
  # secrets/secrets.yaml (`pocket_id.*`).
  sops.secrets =
    let
      pocketIdSecret = {
        owner = "root";
        group = "root";
        mode = "0400";
        restartUnits = [ "pocket-id.service" ];
      };
    in
    {
      "pocket_id/encryption_key" = pocketIdSecret;
      "pocket_id/smtp_host" = pocketIdSecret;
      "pocket_id/smtp_port" = pocketIdSecret;
      "pocket_id/smtp_tls" = pocketIdSecret;
      "pocket_id/smtp_from" = pocketIdSecret;
      "pocket_id/smtp_user" = pocketIdSecret;
      "pocket_id/smtp_password" = pocketIdSecret;
    };

  # Render APP_URL (using the encrypted Caddy base domain), ENCRYPTION_KEY, and
  # outbound SMTP settings into a root-owned systemd EnvironmentFile so neither
  # personal domains nor credentials ever appear in this public repository.
  sops.templates."pocket-id.env" = {
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [ "pocket-id.service" ];
    content = ''
      APP_URL=https://auth.${config.sops.placeholder."caddy/domain"}
      ENCRYPTION_KEY=${config.sops.placeholder."pocket_id/encryption_key"}
      SMTP_HOST=${config.sops.placeholder."pocket_id/smtp_host"}
      SMTP_PORT=${config.sops.placeholder."pocket_id/smtp_port"}
      SMTP_TLS=${config.sops.placeholder."pocket_id/smtp_tls"}
      SMTP_FROM=${config.sops.placeholder."pocket_id/smtp_from"}
      SMTP_USER=${config.sops.placeholder."pocket_id/smtp_user"}
      SMTP_PASSWORD=${config.sops.placeholder."pocket_id/smtp_password"}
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

      # Declarative Application Configuration: locks Admin UI App Configuration
      # so SMTP, signup policy, and email notification toggles are managed via
      # NixOS + sops-nix rather than database state.
      UI_CONFIG_DISABLED = true;
      APP_NAME = "younix";
      ALLOW_USER_SIGNUPS = "disabled";
      ALLOW_OWN_ACCOUNT_EDIT = false;

      # Outbound email notifications & one-time access emails (via SMTP_* in pocket-id.env)
      EMAIL_LOGIN_NOTIFICATION_ENABLED = true;
      EMAIL_ONE_TIME_ACCESS_AS_ADMIN_ENABLED = true;
      EMAIL_ONE_TIME_ACCESS_AS_UNAUTHENTICATED_ENABLED = false;
      EMAIL_API_KEY_EXPIRATION_ENABLED = true;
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
