{ config, lib, pkgs, ... }:

let
  cfg = config.younix.uptime;
  storageCfg = config.younix.storage;
  pingUrlFile = config.sops.secrets."healthchecks/ping_url".path;
  caddyDomainFile = config.sops.secrets."caddy/domain".path;

  # All HDD array mountpoints + MergerFS pool (checked via /proc/self/mountinfo
  # so we never touch disk metadata or wake spun-down HDDs).
  arrayMounts =
    [ "/mnt/data" ]
    ++ map (d: d.mountPoint) (storageCfg.parityDisks ++ storageCfg.dataDisks);

  # Core always-on systemd units derived dynamically from enabled NixOS services.
  checkedUnits =
    lib.optionals config.services.caddy.enable [ "caddy" ]
    ++ lib.optionals config.services.tailscale.enable [ "tailscaled" ]
    ++ lib.optionals config.services.comin.enable [ "comin" ]
    ++ lib.optionals config.services.postgresql.enable [ "postgresql" ]
    ++ lib.optionals config.services.smartd.enable [ "smartd" ]
    ++ lib.optionals config.younix.access.crowdsec.enable [ "crowdsec" ]
    ++ lib.optionals config.services.samba.enable [ "samba-smbd" ]
    ++ lib.optionals config.services.pocket-id.enable [ "pocket-id" ]
    ++ lib.optionals config.services.jellyfin.enable [ "jellyfin" ]
    ++ lib.optionals config.services.immich.enable [ "immich-server" ]
    ++ lib.optionals config.services.paperless.enable [ "paperless-web" ]
    ++ lib.optionals config.services.beszel.hub.enable [ "beszel-hub" ]
    ++ lib.optionals config.services.beszel.agent.enable [ "beszel-agent" ]
    ++ lib.optionals (config.younix.access.routes ? files) [ "filebrowser-quantum" ]
    ++ cfg.extraCheckedUnits;

  younixHealthcheckBin = pkgs.writeShellScriptBin "younix-healthcheck" ''
    set -euo pipefail

    dry_run=0
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --dry-run) dry_run=1; shift ;;
        *)
          echo "Usage: younix-healthcheck [--dry-run]" >&2
          exit 2
          ;;
      esac
    done

    MOUNTS=(
      ${lib.concatMapStringsSep "\n      " lib.escapeShellArg arrayMounts}
    )

    UNITS=(
      ${lib.concatMapStringsSep "\n      " lib.escapeShellArg checkedUnits}
    )

    ROOT_WARN_PCT=${toString cfg.rootDiskWarnPercent}
    CADDY_ENABLED=${if config.services.caddy.enable then "1" else "0"}

    # Runs all standby-safe local health checks and populates:
    #   FAILURES (array of human-readable failure lines)
    #   ROOT_PCT (integer root NVMe usage %)
    #   CADDY_STATUS ("ok" | "skipped" | "failed")
    run_checks() {
      FAILURES=()
      CADDY_STATUS="skipped"

      # 1. Array mounts via /proc/self/mountinfo (pure kernel memory — never wakes sleeping HDDs)
      local mounted_targets
      mounted_targets="$(${pkgs.gawk}/bin/awk '{print $5}' /proc/self/mountinfo)"
      local mp
      for mp in "''${MOUNTS[@]}"; do
        if ! printf '%s\n' "$mounted_targets" | ${pkgs.gnugrep}/bin/grep -Fxq "$mp"; then
          FAILURES+=("mount missing: $mp")
        fi
      done

      # 2. Core systemd services
      local unit state
      for unit in "''${UNITS[@]}"; do
        state="$(${pkgs.systemd}/bin/systemctl is-active "$unit" 2>/dev/null || true)"
        if [ "$state" != "active" ]; then
          FAILURES+=("unit not active: $unit ($state)")
        fi
      done

      # 3. Local Caddy HTTPS + TLS certificate check (hits loopback only, zero HDD I/O)
      if [ "$CADDY_ENABLED" = "1" ]; then
        if [ -r ${lib.escapeShellArg caddyDomainFile} ]; then
          local domain body
          domain="$(${pkgs.coreutils}/bin/tr -d '[:space:]' < ${lib.escapeShellArg caddyDomainFile})"
          if [ -n "$domain" ]; then
            if body="$(${pkgs.curl}/bin/curl --fail --silent --show-error --max-time 5 \
                --resolve "health.''${domain}:443:127.0.0.1" \
                "https://health.''${domain}" 2>&1)"; then
              if [ "$body" = "younix proxy ok" ]; then
                CADDY_STATUS="ok"
              else
                CADDY_STATUS="failed"
                FAILURES+=("caddy health unexpected body: $body")
              fi
            else
              CADDY_STATUS="failed"
              FAILURES+=("caddy HTTPS health probe failed: $body")
            fi
          fi
        else
          CADDY_STATUS="failed"
          FAILURES+=("caddy domain secret unreadable: ${caddyDomainFile}")
        fi
      fi

      # 4. Root NVMe disk space (never checks /mnt/* HDDs)
      ROOT_PCT="$(${pkgs.coreutils}/bin/df --output=pcent / | ${pkgs.coreutils}/bin/tail -n 1 | ${pkgs.coreutils}/bin/tr -dc '0-9')"
      if [ -n "$ROOT_PCT" ] && [ "$ROOT_PCT" -ge "$ROOT_WARN_PCT" ]; then
        FAILURES+=("root NVMe disk usage high: ''${ROOT_PCT}% (threshold: ''${ROOT_WARN_PCT}%)")
      fi
    }

    run_checks

    # If anything failed, wait briefly and re-check once so transient comin
    # deployments or brief service restarts don't trigger false /fail alerts.
    if [ "''${#FAILURES[@]}" -gt 0 ] && [ "$dry_run" -eq 0 ]; then
      ${pkgs.coreutils}/bin/sleep 10
      run_checks
    fi

    host=${lib.escapeShellArg config.networking.hostName}
    if [ "''${#FAILURES[@]}" -eq 0 ]; then
      summary="$host ok | root: ''${ROOT_PCT}% | units: ''${#UNITS[@]}/''${#UNITS[@]} | mounts: ''${#MOUNTS[@]}/''${#MOUNTS[@]} | caddy: $CADDY_STATUS"
      status="ok"
    else
      summary="$host UNHEALTHY (''${#FAILURES[@]} issue(s)):
$(printf ' - %s\n' "''${FAILURES[@]}")"
      status="fail"
    fi

    if [ "$dry_run" -eq 1 ]; then
      printf '%s\n' "$summary"
      [ "$status" = "ok" ]
      exit $?
    fi

    if [ ! -r ${lib.escapeShellArg pingUrlFile} ]; then
      echo "ERROR: ${pingUrlFile} not readable; cannot ping Healthchecks.io." >&2
      exit 1
    fi

    ping_url="$(${pkgs.coreutils}/bin/tr -d '[:space:]' < ${lib.escapeShellArg pingUrlFile})"
    ping_url="''${ping_url%/}"

    if [ -z "$ping_url" ]; then
      echo "healthchecks/ping_url is empty; skipping heartbeat ping."
      exit 0
    fi

    target_url="$ping_url"
    if [ "$status" = "fail" ]; then
      target_url="''${ping_url}/fail"
    fi

    printf '%s\n' "$summary" | ${pkgs.curl}/bin/curl \
      --fail --silent --show-error \
      --max-time 15 --retry 2 --retry-delay 3 \
      --data-binary @- \
      "$target_url" > /dev/null

    if [ "$status" = "fail" ]; then
      printf '%s\n' "$summary" >&2
      exit 1
    fi
  '';
in
{
  options.younix.uptime = {
    enable = lib.mkEnableOption "younix external Healthchecks.io uptime heartbeat & local health checks" // {
      default = true;
    };

    interval = lib.mkOption {
      type = lib.types.str;
      default = "5min";
      description = "How often to run local health checks and ping Healthchecks.io (match this with the Period configured on Healthchecks.io).";
    };

    rootDiskWarnPercent = lib.mkOption {
      type = lib.types.ints.between 50 99;
      default = 90;
      description = "Fail the health check when root NVMe filesystem usage reaches or exceeds this percentage.";
    };

    extraCheckedUnits = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Additional systemd service names (without .service suffix) to verify are active.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ younixHealthcheckBin ];

    # Encrypted Healthchecks.io ping URL (e.g. https://hc-ping.com/<uuid>).
    # Set to "" to temporarily disable pinging without removing the module.
    sops.secrets."healthchecks/ping_url" = {
      owner = "root";
      group = "root";
      mode = "0400";
    };

    systemd.services.younix-uptime = {
      description = "younix local health check & Healthchecks.io heartbeat";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${younixHealthcheckBin}/bin/younix-healthcheck";
      };
    };

    systemd.timers.younix-uptime = {
      description = "Periodic Healthchecks.io uptime heartbeat for younix";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = cfg.interval;
        RandomizedDelaySec = "15s";
        Unit = "younix-uptime.service";
      };
    };
  };
}
