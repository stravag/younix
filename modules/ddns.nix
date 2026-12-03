{ config, lib, pkgs, ... }:

let
  # Automatically derive public subdomains from `younix.proxy.routes` where `public = true`
  # (single source of truth alongside modules/proxy.nix). Wildcard `*` remains pointed at
  # younix's private Tailscale IP so private services stay invisible on the public internet.
  publicSubdomains = builtins.attrNames (
    lib.filterAttrs (_: route: route.public) config.younix.proxy.routes
  );

  subdomainsCsv = lib.concatStringsSep "," publicSubdomains;

  ddnsScript = pkgs.writeShellScript "younix-ddns" ''
    set -euo pipefail

    state_file="/var/lib/younix-ddns/state"

    if [ -z "''${YOUNIX_DOMAIN:-}" ] || [ -z "''${DESEC_TOKEN:-}" ]; then
      echo "ERROR: YOUNIX_DOMAIN or DESEC_TOKEN is missing from environment." >&2
      exit 1
    fi

    # Detect current public IPv4 via deSEC's official endpoint (fallback to ipify).
    ip="$(${pkgs.curl}/bin/curl -4 -fsS --max-time 10 https://checkipv4.dedyn.io 2>/dev/null \
       || ${pkgs.curl}/bin/curl -4 -fsS --max-time 10 https://api.ipify.org)"
    ip="$(printf '%s' "$ip" | ${pkgs.coreutils}/bin/tr -d '[:space:]')"

    if ! printf '%s\n' "$ip" | ${pkgs.gnugrep}/bin/grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$'; then
      echo "ERROR: Unexpected IPv4 response: '$ip'" >&2
      exit 1
    fi

    # Refuse to publish private/CGNAT addresses into public DNS.
    case "$ip" in
      10.*|127.*|192.168.*|169.254.*|172.1[6-9].*|172.2[0-9].*|172.3[0-1].*|100.6[4-9].*|100.[7-9][0-9].*|100.1[0-1][0-9].*|100.12[0-7].*)
        echo "ERROR: Detected non-public IPv4 address '$ip' (CGNAT/private); refusing to update DNS." >&2
        exit 1
        ;;
    esac

    desired_state="$ip|${subdomainsCsv}"
    if [ -r "$state_file" ] && [ "$(${pkgs.coreutils}/bin/cat "$state_file")" = "$desired_state" ]; then
      exit 0
    fi

    payload="$(
      ${pkgs.jq}/bin/jq -nc --arg ip "$ip" '[${lib.concatMapStringsSep ", " (sub:
        ''{"subname": ${builtins.toJSON sub}, "type": "A", "ttl": 3600, "records": [$ip]}''
      ) publicSubdomains}]'
    )"

    echo "Updating deSEC A records (${subdomainsCsv}) -> $ip"

    # Pass Authorization header via curl stdin config so DESEC_TOKEN never appears in argv.
    http_code="$(
      printf 'header = "Authorization: Token %s"\n' "$DESEC_TOKEN" \
        | ${pkgs.curl}/bin/curl -sS --max-time 20 \
            -K - \
            -X PUT \
            -H "Content-Type: application/json" \
            --data "$payload" \
            -o /tmp/younix-ddns-response.txt \
            -w '%{http_code}' \
            "https://desec.io/api/v1/domains/''${YOUNIX_DOMAIN}/rrsets/"
    )"

    if [ "$http_code" -lt 200 ] || [ "$http_code" -ge 300 ]; then
      echo "ERROR: deSEC API returned HTTP $http_code:" >&2
      ${pkgs.coreutils}/bin/cat /tmp/younix-ddns-response.txt >&2
      exit 1
    fi

    printf '%s' "$desired_state" > "$state_file"
    echo "Successfully updated deSEC A records (${subdomainsCsv}) -> $ip"
  '';
in
{
  config = lib.mkIf (publicSubdomains != [ ]) {
    assertions = [
      {
        assertion = config.services.caddy.enable;
        message = "modules/ddns.nix requires modules/proxy.nix (uses sops.templates.\"caddy.env\").";
      }
    ];

    # Reuse the sops-rendered caddy.env (YOUNIX_DOMAIN + DESEC_TOKEN).
    # If you later scope caddy/desec_token strictly to _acme-challenge TXT via the deSEC API,
    # add a separate `ddns/desec_token` secret in secrets/secrets.yaml and point EnvironmentFile at it.
    systemd.services.younix-ddns = {
      description = "Update deSEC public A records for public younix subdomains (${subdomainsCsv})";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        DynamicUser = true;
        StateDirectory = "younix-ddns";
        PrivateTmp = true;
        EnvironmentFile = config.sops.templates."caddy.env".path;
        ExecStart = ddnsScript;
      };
    };

    systemd.timers.younix-ddns = {
      description = "Periodically sync public younix subdomains in deSEC DNS";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "1m";
        OnUnitActiveSec = "5m";
        RandomizedDelaySec = "30s";
        Unit = "younix-ddns.service";
      };
    };

    younix.alerts.extraMonitoredUnits = [ "younix-ddns" ];
  };
}
