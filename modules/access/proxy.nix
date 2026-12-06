{ config, lib, pkgs, ... }:

let
  access = config.younix.access;
  tsIface = config.services.tailscale.interfaceName;

  # Build Caddy with the deSEC DNS-01 plugin so wildcard TLS certificates are
  # issued and renewed automatically without opening port 80.
  caddyWithDesec = pkgs.caddy.withPlugins {
    plugins = [ "github.com/caddy-dns/desec@v1.1.0" ];
    hash = "sha256-Ha0Rmc9946Er9rT1qc0FxlglIjjYutDOras0LzKUf2M=";
  };

  mkRouteBlock = name: route:
    if builtins.elem name access.publicRoutes then ''
      @${name} host ${name}.{$YOUNIX_DOMAIN:example.invalid}
      handle @${name} {
        ${route.extraConfig}
        reverse_proxy ${route.upstream}
      }
    '' else ''
      @${name} {
        host ${name}.{$YOUNIX_DOMAIN:example.invalid}
        remote_ip private_ranges 100.64.0.0/10 fd7a:115c:a1e0::/48
      }
      handle @${name} {
        ${route.extraConfig}
        reverse_proxy ${route.upstream}
      }
    '';
in
{
  assertions = [
    {
      assertion = config.services.tailscale.enable;
      message = "modules/access/proxy.nix requires modules/access/tailscale.nix (services.tailscale.enable = true).";
    }
  ];

  # Encrypted base domain and deSEC API token from secrets/secrets.yaml (keeps
  # both the personal domain and DNS credentials out of this public repo).
  sops.secrets."caddy/domain" = {
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [ "caddy.service" ];
  };

  sops.secrets."caddy/desec_token" = {
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [ "caddy.service" ];
  };

  sops.templates."caddy.env" = {
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [ "caddy.service" ];
    content = ''
      YOUNIX_DOMAIN=${config.sops.placeholder."caddy/domain"}
      DESEC_TOKEN=${config.sops.placeholder."caddy/desec_token"}
    '';
  };

  services.caddy = {
    enable = true;
    package = caddyWithDesec;
    environmentFile = config.sops.templates."caddy.env".path;

    # Port 80 is not exposed; keep full automatic HTTPS/ACME but disable :80 redirects.
    globalConfig = ''
      auto_https disable_redirects
    '';

    # Single wildcard site block so individual service hostnames never appear in
    # public Certificate Transparency logs. Default placeholders keep Nix build-time
    # `caddy validate` passing while runtime loads real values from caddy.env.
    extraConfig = ''
      *.{$YOUNIX_DOMAIN:example.invalid} {
        # Structured JSON access log (group-readable by `caddy` group for CrowdSec).
        log {
          output file /var/log/caddy/access.log {
            mode 0640
            roll_size 50MiB
            roll_keep 5
            roll_keep_for 168h
          }
          format json
        }

        tls {
          dns desec {
            token {$DESEC_TOKEN:placeholder}
          }
          # Wait for deSEC's global Anycast PoPs to sync before checking DNS or
          # triggering Let's Encrypt's multi-region secondary validation.
          propagation_delay 60s
          propagation_timeout 5m
          resolvers 1.1.1.1 9.9.9.9
        }

        header {
          Strict-Transport-Security "max-age=31536000; includeSubDomains"
          X-Content-Type-Options "nosniff"
          Referrer-Policy "strict-origin-when-cross-origin"
          -Server
        }

        # Built-in health endpoint (private LAN + Tailscale only)
        @health {
          host health.{$YOUNIX_DOMAIN:example.invalid}
          remote_ip private_ranges 100.64.0.0/10 fd7a:115c:a1e0::/48
        }
        handle @health {
          respond "younix proxy ok" 200
        }

        ${lib.concatStringsSep "\n" (lib.mapAttrsToList mkRouteBlock access.routes)}

        # Drop requests for unconfigured subdomains or public requests to private routes
        handle {
          abort
        }
      }
    '';
  };

  # Expose HTTPS (TCP 443) on both LAN (for split-horizon DNS + router port-forward)
  # and tailscale0 (explicitly required by modules/access/tailscale.nix's allowlist).
  networking.firewall.allowedTCPPorts = [ 443 ];
  networking.firewall.interfaces.${tsIface}.allowedTCPPorts = [ 443 ];
}
