{ config, lib, ... }:

let
  cfg = config.younix.access.crowdsec;
in
{
  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.services.caddy.enable;
        message = "modules/access/crowdsec.nix requires modules/access/proxy.nix (services.caddy.enable = true) for HTTP access log ingestion.";
      }
      {
        assertion = !config.networking.nftables.enable;
        message = "modules/access/crowdsec.nix assumes iptables mode (matching modules/access/tailscale.nix); update bouncer mode if migrating to nftables.";
      }
    ];

    # Ensure /var/log/caddy exists with group-readable permissions before CrowdSec starts
    # (systemd ReadOnlyPaths fails with 226/NAMESPACE if a path does not exist yet).
    systemd.tmpfiles.rules = [
      "d /var/log/caddy 0750 ${config.services.caddy.user} ${config.services.caddy.group} -"
    ];

    # CrowdSec Security Engine: ingests Caddy JSON access logs, SSH journal events,
    # and any service-specific logs registered via `younix.access.crowdsec.*`, plus
    # pulls the free CrowdSec Community Blocklist via CAPI.
    services.crowdsec = {
      enable = true;
      autoUpdateService = true;

      extraGroups = lib.unique ([
        "systemd-journal"
        config.services.caddy.group
      ] ++ cfg.extraGroups);

      readOnlyPaths = lib.unique ([
        "/var/log/caddy"
      ] ++ cfg.readOnlyPaths);

      hub.collections = lib.unique ([
        "crowdsecurity/linux"
        "crowdsecurity/caddy"
        "crowdsecurity/http-cve"
      ] ++ cfg.collections);

      settings = {
        config.api.server = {
          enable = true;
          # Port 8080 is already used by SABnzbd (modules/services/arr.nix).
          listen_uri = "127.0.0.1:8082";
          # Auto-register with CrowdSec Central API (CAPI) to receive the free community
          # blocklist of active scanners and malicious bots before they ever hit port 443.
          online_client.credentials_path = "/var/lib/crowdsec/data/online_api_credentials.yaml";
        };

        acquisitions = [
          {
            source = "journalctl";
            journalctl_filter = [ "_SYSTEMD_UNIT=sshd.service" ];
            labels.type = "syslog";
          }
          {
            filenames = [ "/var/log/caddy/access.log" ];
            labels.type = "caddy";
          }
        ] ++ cfg.acquisitions;

        # Never ban local LAN or Tailscale mesh clients (Tailscale's 100.64.0.0/10 CGNAT
        # range is not included in CrowdSec's default RFC1918 whitelist).
        parsers.s02Enrich = [
          {
            name = "younix/local-and-tailscale-whitelist";
            description = "Whitelist loopback, LAN RFC1918, and Tailscale mesh ranges";
            whitelist = {
              reason = "Local LAN and Tailscale mesh clients";
              cidr = [
                "127.0.0.0/8"
                "::1/128"
                "10.0.0.0/8"
                "172.16.0.0/12"
                "192.168.0.0/16"
                "100.64.0.0/10"
                "fd7a:115c:a1e0::/48"
              ];
            };
          }
        ] ++ cfg.whitelists;
      };
    };

    # Kernel-level iptables/ipset firewall bouncer: drops banned public IPs before
    # they can even complete a TCP handshake with Caddy.
    services.crowdsec-firewall-bouncer = {
      enable = true;
      createRulesets = true;
      registerBouncer.enable = true;
      settings.mode = "iptables";
    };

    systemd.services.crowdsec = {
      after = lib.unique ([ "caddy.service" ] ++ cfg.afterUnits);
    };

    younix.alerts.extraMonitoredUnits = [
      "crowdsec"
      "crowdsec-firewall-bouncer"
    ];
  };
}
