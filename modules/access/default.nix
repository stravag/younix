{ config, lib, ... }:

let
  cfg = config.younix.access;
  knownRoutes = builtins.attrNames cfg.routes;
in
{
  imports = [
    ./tailscale.nix
    ./proxy.nix
    ./ddns.nix
    ./crowdsec.nix
  ];

  options.younix.access = {
    publicRoutes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "auth" "jellyfin" ];
      description = ''
        Authoritative list of subdomains exposed to the public internet (via router
        port 443). Drives Caddy public/private enforcement, automated deSEC DDNS
        (including automatic cleanup when a route is removed), and CrowdSec.
        Every entry must match a registered `younix.access.routes.<name>` whose
        module opted into `allowPublic = true`.
      '';
    };

    routes = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          upstream = lib.mkOption {
            type = lib.types.str;
            description = "Local backend address to reverse-proxy (e.g. 127.0.0.1:8096).";
          };
          allowPublic = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Safety audit gate set by the service module once the app has been
              hardened for internet exposure (auth, proxy headers, CrowdSec tuning).
              Prevents accidentally exposing unaudited apps (e.g. *arr, docs, status)
              by typo in `younix.access.publicRoutes`.
            '';
          };
          extraConfig = lib.mkOption {
            type = lib.types.lines;
            default = "";
            description = "Optional extra Caddy directives inside this route's handle block.";
          };
        };
      });
      default = { };
      description = ''
        Subdomain reverse-proxy routes registered by service modules under the
        shared `*.{$YOUNIX_DOMAIN}` wildcard HTTPS certificate.
      '';
    };

    crowdsec = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = cfg.publicRoutes != [ ];
        defaultText = lib.literalExpression "config.younix.access.publicRoutes != [ ]";
        description = "Enable CrowdSec security engine and iptables firewall bouncer.";
      };

      collections = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Additional CrowdSec hub collections registered by service modules.";
      };

      acquisitions = lib.mkOption {
        type = lib.types.listOf lib.types.attrs;
        default = [ ];
        description = "Additional CrowdSec log acquisitions registered by service modules.";
      };

      extraGroups = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Additional Unix groups granted to the `crowdsec` user for log access.";
      };

      readOnlyPaths = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Additional read-only log directories exposed to `crowdsec.service`.";
      };

      whitelists = lib.mkOption {
        type = lib.types.listOf lib.types.attrs;
        default = [ ];
        description = "Additional s02-enrich parser whitelists registered by service modules.";
      };

      afterUnits = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Additional systemd units that `crowdsec.service` should start after.";
      };
    };
  };

  config = {
    assertions =
      [
        {
          assertion = !(builtins.elem "*" cfg.publicRoutes);
          message = "younix.access.publicRoutes must never contain '*' (wildcard stays pointed at Tailscale).";
        }
      ]
      ++ map (name: {
        assertion = builtins.hasAttr name cfg.routes;
        message = "younix.access.publicRoutes contains unknown route '${name}'. Known routes: ${lib.concatStringsSep ", " knownRoutes}.";
      }) cfg.publicRoutes
      ++ map (name: {
        assertion = !(builtins.hasAttr name cfg.routes) || cfg.routes.${name}.allowPublic;
        message = "younix.access.publicRoutes includes '${name}', but its service module has not set `allowPublic = true` (audit auth, proxy headers, and CrowdSec tuning before exposing publicly).";
      }) cfg.publicRoutes;
  };
}
