{ config, lib, ... }:

{
  assertions = [
    {
      assertion = config.services.caddy.enable;
      message = "modules/crowdsec.nix requires modules/proxy.nix (services.caddy.enable = true) for HTTP access log ingestion.";
    }
    {
      assertion = !config.networking.nftables.enable;
      message = "modules/crowdsec.nix assumes iptables mode (matching modules/remote-access.nix); update bouncer mode if migrating to nftables.";
    }
  ];

  # Ensure log directories exist and are group-traversable/readable before CrowdSec
  # starts (systemd ReadOnlyPaths fails with 226/NAMESPACE if a path does not exist yet).
  systemd.tmpfiles.rules = [
    "d /var/log/caddy 0750 ${config.services.caddy.user} ${config.services.caddy.group} -"
    "z ${config.services.jellyfin.dataDir} 0750 ${config.services.jellyfin.user} ${config.services.jellyfin.group} -"
    "z ${config.services.jellyfin.logDir} 0750 ${config.services.jellyfin.user} ${config.services.jellyfin.group} -"
  ];

  # CrowdSec Security Engine: ingests Caddy JSON access logs, Jellyfin logs, and SSH journal
  # events, detects web scanners / CVE exploit bots / Jellyfin brute-forcers, and pulls the
  # free CrowdSec Community Blocklist via CAPI.
  services.crowdsec = {
    enable = true;
    autoUpdateService = true;

    # Grant read-only access to journald, Caddy access logs, and Jellyfin logs.
    extraGroups = [
      "systemd-journal"
      config.services.caddy.group
      config.services.jellyfin.group
    ];

    readOnlyPaths = [
      "/var/log/caddy"
      config.services.jellyfin.logDir
    ];

    hub.collections = [
      "crowdsecurity/linux"
      "crowdsecurity/caddy"
      "crowdsecurity/http-cve"
      "LePresidente/jellyfin"
    ];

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
        {
          filenames = [ "${config.services.jellyfin.logDir}/log_*.log" ];
          labels.type = "jellyfin";
        }
      ];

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
      ];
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
    after = [ "caddy.service" "jellyfin.service" ];
  };

  younix.alerts.extraMonitoredUnits = [
    "crowdsec"
    "crowdsec-firewall-bouncer"
  ];
}
