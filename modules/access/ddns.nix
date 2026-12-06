{ config, lib, pkgs, ... }:

let
  # Single source of truth: synced directly from `younix.access.publicRoutes`
  # declared in `hosts/younix/server.nix`. Wildcard `*` remains pointed at
  # younix's private Tailscale IP so private services stay invisible publicly.
  publicSubdomains = lib.unique (lib.sort builtins.lessThan config.younix.access.publicRoutes);
  desiredJson = builtins.toJSON publicSubdomains;

  ddnsScript = pkgs.writeShellScript "younix-ddns" ''
    set -euo pipefail

    state_dir="/var/lib/younix-ddns"
    published_file="$state_dir/published.json"
    ip_file="$state_dir/last_ip"
    legacy_state_file="$state_dir/state"

    if [ -z "''${YOUNIX_DOMAIN:-}" ] || [ -z "''${DESEC_TOKEN:-}" ]; then
      echo "ERROR: YOUNIX_DOMAIN or DESEC_TOKEN is missing from environment." >&2
      exit 1
    fi

    # Seamless one-time migration from the legacy `ip|sub1,sub2` state format.
    if [ ! -f "$published_file" ] && [ -r "$legacy_state_file" ]; then
      legacy="$(${pkgs.coreutils}/bin/cat "$legacy_state_file")"
      legacy_ip="''${legacy%%|*}"
      legacy_subs="''${legacy#*|}"
      if [ -n "$legacy_subs" ] && [ "$legacy_subs" != "$legacy" ]; then
        printf '%s' "$legacy_subs" \
          | ${pkgs.jq}/bin/jq -Rc 'split(",") | map(select(length > 0)) | unique | sort' \
          > "$published_file"
        printf '%s' "$legacy_ip" > "$ip_file"
      fi
      ${pkgs.coreutils}/bin/rm -f "$legacy_state_file"
    fi

    prev_json='[]'
    if [ -r "$published_file" ]; then
      prev_json="$(${pkgs.coreutils}/bin/cat "$published_file")"
    fi
    prev_ip=""
    if [ -r "$ip_file" ]; then
      prev_ip="$(${pkgs.coreutils}/bin/cat "$ip_file")"
    fi

    desired_json=${lib.escapeShellArg desiredJson}
    desired_count="$(${pkgs.jq}/bin/jq -n --argjson d "$desired_json" '$d | length')"
    removed_json="$(${pkgs.jq}/bin/jq -n --argjson prev "$prev_json" --argjson desired "$desired_json" '$prev - $desired')"
    removed_count="$(${pkgs.jq}/bin/jq -n --argjson r "$removed_json" '$r | length')"

    # Nothing to publish and no stale records to clean up -> fast no-op.
    if [ "$desired_count" -eq 0 ] && [ "$removed_count" -eq 0 ]; then
      exit 0
    fi

    ip=""
    if [ "$desired_count" -gt 0 ]; then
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

      # Skip API call if neither IP nor published subdomain set has changed.
      if [ "$ip" = "$prev_ip" ] && [ "$desired_json" = "$prev_json" ]; then
        exit 0
      fi
    fi

    # Build a single atomic deSEC bulk PUT payload:
    # - `records: [ip]` creates/updates A records for active publicRoutes
    # - `records: []`   deletes stale A records for removed routes so they fall back to `*` (Tailscale)
    payload="$(
      ${pkgs.jq}/bin/jq -nc \
        --arg ip "$ip" \
        --argjson desired "$desired_json" \
        --argjson removed "$removed_json" '
          ($desired | map({ subname: ., type: "A", ttl: 3600, records: [$ip] }))
          + ($removed | map({ subname: ., type: "A", ttl: 3600, records: [] }))
        '
    )"

    echo "Syncing deSEC A records (publish=$desired_json -> ''${ip:-none}, delete=$removed_json)"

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

    printf '%s' "$desired_json" > "$published_file"
    printf '%s' "$ip" > "$ip_file"
    echo "Successfully synced deSEC A records (publish=$desired_json -> ''${ip:-none}, delete=$removed_json)"
  '';
in
{
  assertions = [
    {
      assertion = config.services.caddy.enable;
      message = "modules/access/ddns.nix requires modules/access/proxy.nix (uses sops.templates.\"caddy.env\").";
    }
  ];

  # Keep the timer always active (a 0ms no-op when `publicRoutes` is empty and no stale
  # records remain) so removing the last public route automatically cleans up its deSEC A record.
  systemd.services.younix-ddns = {
    description = "Sync deSEC public A records with younix.access.publicRoutes";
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
}
