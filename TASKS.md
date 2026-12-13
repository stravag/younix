# younix — Roadmap & Agent Tasklist

Single-source tasklist for building out `younix` (UGREEN NASync DXP4800 Plus running GitOps-managed NixOS).

## For Agents: How to Use This File

- **Never execute commands directly on `younix`**: Do not SSH into `younix` or execute remote commands against the NAS (see `AGENTS.md`). Always give the user the exact deployment and verification commands to run on `younix` themselves.
- **Public repository**: `github:stravag/younix` is public. **Never** commit plaintext passwords, API keys, auth keys, or private keys.
- **Module conventions**: Put each feature in its own `modules/<feature>.nix` file and register it in `flake.nix`. Keep host-specific settings in `hosts/younix/configuration.nix`.
- **Safe rollouts**: For risky changes (storage mounts, networking, firewall, SSH, bootloader), test on the `testing-younix` branch first (`comin` activates temporarily via `test`, so a reboot reverts to `main`).
- **Task statuses**:
  - `done` — Completed and deployed.
  - `ready` — Unblocked and has enough context for an agent to implement.
  - `needs-decision` — Requires a user choice (see the **Open Decisions** note in the task) before implementation.
  - `blocked` — Waiting on one or more `Depends on` tasks.
  - `in-progress` — Currently being worked on.
- **When finishing a task**:
  1. Run the task's verification steps (and `nix flake check` if available).
  2. Update the task's `Status` to `done`, check its boxes, and link the added module(s).
  3. Unblock downstream tasks whose dependencies are now all `done` (move them to `ready` or `needs-decision`).
  4. Keep `README.md` updated with any new modules or operational commands.

## Target Architecture

- **Hardware**: UGREEN NASync DXP4800 Plus (Intel Pentium Gold 8505 w/ QuickSync iGPU, 1 TB NVMe for NixOS + fast app data, 128 GB factory UGOS Pro untouched, 4x SATA bays starting with 2x 4 TB HDDs → expanding to 4x 4 TB after migrating from the old NAS).
- **Storage layout**:
  - **1 TB NVMe**: NixOS root, PostgreSQL/Redis databases, Immich thumbnails/cache, Paperless index/data.
  - **HDD array**: Bulk data split into separate subvolumes/datasets (`photos`, `documents`, `media`, `backups`, `share`) so irreplaceable data (`photos`, `documents`, DB dumps) can be snapshotted and backed up offsite without paying to back up large `media` files.
- **Remote access**: Tailscale (zero router port-forwarding) + Caddy reverse proxy for clean HTTPS URLs.
- **Services**: Native NixOS modules (`services.jellyfin`, `services.immich`, `services.paperless`) instead of ad-hoc containers for cleaner upgrades and QuickSync access.

---

## Planned

### T-034 — Subtitle automation (`Bazarr`)
- **Status**: `in-progress`
- **Depends on**: `T-028` (`done`)
- **Scope**: `modules/services/arr.nix`, `modules/backups.nix`
- **Goal**: Automatically download and sync subtitles for movies and TV shows managed by Radarr and Sonarr.
- **Tasks**:
  - [x] Enable native `services.bazarr` in `modules/services/arr.nix` bound to `127.0.0.1:6767` (`group = "media"`, `UMask = 0007`, memory caps `256M`/`512M`, `analytics.enabled = false`).
  - [x] Declaratively configure Radarr (`127.0.0.1:7878`), Sonarr (`127.0.0.1:8989`), `auth.apikey`, and `opensubtitlescom` provider via `services.bazarr.settings` + `_secret` (`arr/radarr_api_key`, `arr/sonarr_api_key`, `arr/bazarr_api_key`, `arr/opensubtitles_username`, `arr/opensubtitles_password`), plus `use_embedded_subs`, `chmod = "0660"`, `backup.frequency = "Manually"`, and `03:00` daily full-update scheduling aligned with the nightly HDD wake window.
  - [x] Expose `bazarr.<domain>` via Caddy (`younix.access.routes.bazarr`, private LAN + Tailscale only).
  - [x] Add Bazarr's SQLite DB (`/var/lib/bazarr/db/bazarr.db` → `/var/backup/arr/bazarr/`) and state directory to offsite `restic` backups in `modules/backups.nix`.
  - [ ] Add `arr.bazarr_api_key`, `arr.opensubtitles_username`, and `arr.opensubtitles_password` to `secrets/secrets.yaml`, deploy on `younix`, enable Forms auth, and create Language Profiles in the UI.
- **Verification**:
  - [ ] `nix flake check` passes.
  - [ ] `systemctl status bazarr` is active and listening on `127.0.0.1:6767`.
  - [ ] `https://bazarr.<domain>` loads over LAN/Tailscale and connects to Radarr & Sonarr.
  - [ ] Downloaded subtitle files in `/mnt/data/media/{movies,shows}` have `media` group ownership and `0660` permissions.

### T-033 — Backup & parity freshness checks (`younix-healthcheck`)
- **Status**: `ready`
- **Depends on**: `T-007`, `T-017`, `T-018` (all `done`)
- **Scope**: `modules/uptime.nix`, `modules/backups.nix`, `modules/storage.nix`, `docs/runbook.md`
- **Goal**: Catch silent timer skips or stalled nightly jobs (which `OnFailure` alerts alone miss) by checking in `younix-healthcheck` that critical backup and parity jobs completed successfully within a configurable max age (default `36h`), reporting stale jobs to Healthchecks.io.
- **Tasks**:
  - [ ] Write reboot-safe NVMe timestamp markers (e.g. under `/var/lib/younix-freshness/<job>`) via `ExecStartPost` on successful completion of `postgresqlBackup.service`, `restic-backups-offsite.service`, and `snapraid-sync.service` (systemd `ExecMainExitTimestamp` resets on reboot, so NVMe stamp files keep checks accurate across reboots without touching HDDs).
  - [ ] Add declarative freshness-check options to `modules/uptime.nix` (e.g. `younix.uptime.maxBackupAgeHours = 36`), dynamically enabled for whichever of PostgreSQL backup, `restic` offsite backup, and SnapRAID sync are configured.
  - [ ] Extend `younix-healthcheck` to verify each marker's age without accessing `/mnt/*` (100% HDD standby-safe) and include freshness status in the Healthchecks.io summary payload (listing exact job name + age on failure).
  - [ ] Seed initial stamp files (or handle first-deploy cleanly) so deploying doesn't immediately false-alarm before the next `03:00–04:00` window.
- **Verification**:
  - [ ] `nix flake check` passes.
  - [ ] `younix-healthcheck --dry-run` reports healthy with fresh markers.
  - [ ] Backdating a marker (`touch -d '40 hours ago' ...`) causes `younix-healthcheck --dry-run` to fail with the stale job name and age.
  - [ ] `sudo hdparm -C /dev/sd*` confirms sleeping HDDs remain in `standby` after running `younix-healthcheck --dry-run`.

---

## Completed

### T-001 — Bootstrap instructions & key commands in README
- **Status**: `done`
- **Artifacts**: `README.md`
- **Summary**: Documented USB creation, BIOS watchdog disable, 1 TB NVMe partitioning (preserving factory 128 GB UGOS SSD), `nixos-install` from GitHub flake, and daily `comin` commands.

### T-002 — Pull-based GitOps with `comin`
- **Status**: `done`
- **Artifacts**: `modules/gitops.nix`
- **Summary**: Enabled `services.comin` polling `https://github.com/stravag/younix.git` (`main` branch, with `testing-younix` support for safe test deployments).

### T-003 — Thermal & fan control
- **Status**: `done`
- **Artifacts**: `modules/thermals.nix`
- **Summary**: Built out-of-tree `it87` driver (IT8613E), enabled `thermald` and `powersave` governor, and configured a one-shot `udev` rule to tune the IT8613E's native hardware Smart Fan idle floor and ramp-start points (`pwm2`: start `30` / `60 °C`, `pwm3`: start `42` / `45 °C`) while keeping BIOS hardware auto mode (`pwmX_enable = 2`), slopes, and full-speed limits untouched (zero background fan daemon).

### T-004 — UGREEN front-panel LED controller
- **Status**: `done`
- **Artifacts**: `modules/leds.nix`
- **Summary**: Built out-of-tree `led-ugreen` kernel module (I2C @ `0x3a`) and `younix-leds` daemon controlling power, LAN (`netdev`), and bay 1–4 disk LEDs (activity blinking + standby-safe SMART fault indicator).

### T-005 — Sync `README.md` with current repo state
- **Status**: `done`
- **Artifacts**: `README.md`, `docs/bootstrap.md`, `docs/runbook.md`
- **Summary**: Updated layout with `thermals.nix`, `leds.nix`, `storage.nix`, and `TASKS.md`, corrected `comin` polling interval to 1 hour, and split documentation into a concise `README.md`, one-time `docs/bootstrap.md`, and day-to-day/recovery `docs/runbook.md`.

### T-006 — Secrets management with `sops-nix`
- **Status**: `done`
- **Artifacts**: `.sops.yaml`, `flake.nix`, `flake.lock`, `modules/secrets.nix`, `secrets/secrets.yaml`, `docs/bootstrap.md`, `docs/runbook.md`, `README.md`
- **Summary**: Enabled `sops-nix` using a dedicated host `age` key at `/etc/keys/sops.key` (backed up alongside `/etc/keys/hdd.key`) plus a macOS admin `age` key (`~/Library/Application Support/sops/age/keys.txt`). Verified end-to-end encryption on macOS and tmpfs decryption to `/run/secrets/test_secret` on `younix`.

### T-007 — HDD storage array setup (initial 2x 4 TB, single-disk expandable)
- **Status**: `done`
- **Artifacts**: `modules/storage.nix`, `flake.nix`, `docs/bootstrap.md`, `docs/runbook.md`
- **Summary**: Deployed **LUKS2 + MergerFS + SnapRAID** (`LUKS-PARITY1`/`PARITY1` at `/mnt/parity1` + `LUKS-DATA1`/`DATA1` at `/mnt/disk1`, unattended Stage 2 unlock via `/etc/crypttab` + `/etc/keys/hdd.key`, MergerFS pool at `/mnt/data`, nightly `snapraid sync` with mount + >100-deletion `snapraid-precheck` guard, and weekly `snapraid scrub`). Verified across reboot.

### T-008 — Disk health monitoring (`smartd`) & HDD power/acoustics
- **Status**: `done`
- **Artifacts**: `modules/storage.nix`, `modules/thermals.nix`, `docs/runbook.md`, `README.md`
- **Summary**: Enabled `services.smartd` (`DEVICESCAN` covering both SATA HDDs and NVMe SSDs, `-n standby,q`, weekly Short self-tests Sat `04:xx`, monthly Long self-tests 1st `04:xx` aligned with the `04:00` SnapRAID window), deployed `hd-idle` (`1800s` ATA spindown scoped dynamically to `allDisks` via `PARTLABEL`), and hardened `younix-fancontrol` (`hdparm -C` standby check + 30 s HDD poll interval + per-sensor `OSError` handling) so `drivetemp` never wakes sleeping HDDs. Verified all 4 services (`smartd`, `hd-idle`, `younix-fancontrol`, `younix-leds`) and confirmed `/dev/sda` remains in standby across poll cycles with zero log errors.

### T-011 — Local file sharing via Samba (macOS-friendly)
- **Status**: `done`
- **Artifacts**: `modules/samba.nix`, `modules/secrets.nix`, `hosts/younix/configuration.nix`, `flake.nix`, `secrets/secrets.yaml`, `docs/runbook.md`, `README.md`
- **Summary**: Enabled authenticated SMB3-only `services.samba` (macOS `vfs_fruit` + `streams_xattr`, `dos filetimes = yes`, `nmbd` disabled), `services.samba-wsdd`, and Avahi `_smb._tcp` Bonjour discovery. Configured declarative `sambaUsers` & `sharedFolders` (`media`, `photos`, group-scoped `2770`/`0660`, ready for multi-user family access and per-user `personalShare` folders) with per-user `sops-nix` password sync (`samba_passwords/<user>` via `younix-samba-passwd.service`) and mount-safe directory provisioning (`younix-samba-dirs.service`). Verified live services and macOS Finder read/write access.

### T-010 — Remote access via Tailscale (zero port-forwarding)
- **Status**: `done`
- **Artifacts**: `modules/remote-access.nix`, `flake.nix`, `docs/runbook.md`, `README.md`
- **Summary**: Enabled `services.tailscale` (`openFirewall = true` for local WireGuard NAT traversal with zero router port-forwarding, `useRoutingFeatures = "none"`, `checkReversePath = "loose"`). Enrolled interactively with `--ssh=false --accept-routes=false --accept-dns=false` (no auth keys in git) and enforced strict per-port `tailscale0` firewall isolation via `younix-tailscale-in` (`iptables`/`ip6tables`), allowing only explicitly allowlisted `tailscale0` ports (`22` + `443`) + ping while keeping Samba/WSDD/Avahi LAN-only.

### T-012 — Reverse proxy & HTTPS with Caddy
- **Status**: `done`
- **Artifacts**: `modules/proxy.nix`, `flake.nix`, `secrets/secrets.yaml`, `docs/runbook.md`, `README.md`
- **Summary**: Deployed `services.caddy` built with `github.com/caddy-dns/desec@v1.1.0` and wildcard DNS-01 TLS (`propagation_delay 60s`, `propagation_timeout 5m`, `resolvers 1.1.1.1 9.9.9.9`) using a dedicated delegated subdomain (`NS` → deSEC) pointing to `younix`'s private Tailscale IP. Both domain and deSEC API token are encrypted in `secrets/secrets.yaml` via `sops.templates."caddy.env"`. Added declarative `younix.proxy.routes`, security headers, built-in `health` endpoint, `abort` for unknown subdomains, and `tailscale0`-only TCP `443` access. Verified valid Let's Encrypt wildcard HTTPS over Tailscale and LAN port `443` isolation.

### T-013 — Intel QuickSync hardware acceleration
- **Status**: `done`
- **Artifacts**: `modules/graphics.nix`, `hosts/younix/configuration.nix`, `flake.nix`, `docs/runbook.md`, `README.md`
- **Summary**: Enabled Intel Alder Lake iGPU (`/dev/dri/renderD128`, PCI `8086:46b3`) hardware acceleration via `hardware.graphics` with `intel-media-driver` (VA-API `iHD`), `vpl-gpu-rt` (oneVPL / QuickSync), `intel-compute-runtime` (OpenCL / Level Zero for HDR tone-mapping), `hardware.enableRedistributableFirmware = true`, `LIBVA_DRIVER_NAME = "iHD"`, and diagnostic tools (`libva-utils`, `intel-gpu-tools`, `clinfo`). Added `video` and `render` groups to `ranil`. Verified live on `younix`: `vainfo` reports Intel `iHD` driver 26.1.6 with H.264/HEVC/VP9/AV1 decode and H.264/HEVC/VP9 encode (`EncSlice`/`EncSliceLP`), `clinfo --list` exposes `Intel(R) OpenCL Graphics`, and `dmesg` confirms `i915` DMC, GuC submission/SLPC/RC, and HuC authentication active out of the box.

### T-014 — Jellyfin media server
- **Status**: `done`
- **Artifacts**: `modules/services/jellyfin.nix`, `flake.nix`, `docs/runbook.md`, `README.md`
- **Summary**: Deployed native `services.jellyfin` with declarative Intel Alder Lake QuickSync (QSV) hardware transcoding (`hardwareAcceleration.type = "qsv"`, `/dev/dri/renderD128`, `forceEncodingConfig = true`, low-power H.264/HEVC encoding, OpenCL HDR tone-mapping, transcode throttling, and Alder Lake decode/encode codecs). Kept DB/metadata/caches on the 1 TB NVMe (`/var/lib/jellyfin`, `/var/cache/jellyfin`), granted `jellyfin` `video`, `render`, and `media` group memberships with boot ordering after `mnt-data.mount` and `younix-samba-dirs.service`, enabled LAN HTTP/discovery access (`openFirewall = true` for smart TVs while `tailscale0` remains restricted to `22`/`443`), and exposed HTTPS via Caddy (`younix.proxy.routes.jellyfin` over `tailscale0`). Verified live playback, library access, and active Intel GPU transcoding in `intel_gpu_top`.

### T-015 — Immich photo & video management
- **Status**: `done`
- **Artifacts**: `modules/services/immich.nix`, `hosts/younix/configuration.nix`, `flake.nix`, `flake.lock`, `docs/runbook.md`, `README.md`
- **Summary**: Deployed native `services.immich` v3.x (pulled selectively from `nixpkgs-unstable` while keeping the base OS on `nixos-26.05`) behind Caddy HTTPS (`younix.proxy.routes.photos` over `tailscale0`). Configured hybrid storage: Samba-managed `/mnt/data/photos` exposed read-only (`ReadOnlyPaths`, `photos` group) as an External Library owned by `family` (shared via Partner Sharing), `/mnt/data/immich` on the HDD pool for Immich-managed uploads/libraries/backups, and NVMe-backed `/var/lib/immich/{thumbs,encoded-video}` projected via systemd `BindPaths` alongside NVMe PostgreSQL (VectorChord), Redis, and OpenVINO/CPU ML (`immich-machine-learning`). Enabled `/dev/dri/renderD128` (`video`, `render`, `LIBVA_DRIVER_NAME=iHD`), `zramSwap` (`zstd`, 50% RAM), and systemd CPU/I/O/RAM/OOM caps (`MemoryHigh`/`MemoryMax`) on `immich-server` and `immich-machine-learning`. Verified 16k+ photo/video library scan, ML face recognition, and resource isolation live on `younix`.

### T-017 — Local database dumps & versioned snapshots
- **Status**: `done`
- **Artifacts**: `modules/backups.nix`, `flake.nix`, `docs/runbook.md`, `README.md`
- **Summary**: Configured `services.postgresqlBackup` (`backupAll = true`, `zstd` compression, nightly at `03:00` to `/var/backup/postgresql` on NVMe) paired with `younix-postgres-hdd-sync.service` mirroring dumps to `/mnt/data/backups/postgres` on the MergerFS HDD pool (ahead of `03:15` offsite `restic` and `04:00` SnapRAID sync), plus online atomic `sqlite3 .backup` snapshots of Jellyfin databases into `/var/backup/jellyfin`. Verified both manual and scheduled `03:00` runs producing `all.sql.zstd` and `all.prev.sql.zstd` (`76M` each) under `/var/backup/postgresql` and `/mnt/data/backups/postgres`.

### T-018 — Automated offsite backups (`restic`)
- **Status**: `done`
- **Artifacts**: `modules/backups.nix`, `flake.nix`, `secrets/secrets.yaml`, `docs/runbook.md`, `README.md`
- **Summary**: Deployed encrypted offsite `services.restic.backups.offsite` (`03:15` nightly, `restic-offsite` CLI wrapper, `initialize = true`) targeting **Backblaze B2 (EU Central)** via S3-compatible API with repository URL, encryption password, and scoped B2 Application Key encrypted in `secrets/secrets.yaml` via `sops-nix`. Backs up all irreplaceable data and non-declarative state (`/mnt/data/photos`, `/mnt/data/immich`, `/mnt/data/documents`, `/mnt/data/share`, `/mnt/data/backups/postgres`, `/var/backup/jellyfin`, `/var/lib/jellyfin`, `/var/lib/tailscale`, `/var/lib/caddy`, plus `/mnt/data/users` and `/var/lib/paperless` automatically when enabled) while excluding bulk `/mnt/data/media` and regenerable caches/thumbnails. Configured `/mnt/data` mount-check guard, retention (`pruneOpts`: 7 daily / 4 weekly / 12 monthly / 3 yearly), integrity verification (`checkOpts`: `--with-cache --read-data-subset=500M`), and cgroup CPU/I/O/RAM limits (`GOMEMLIMIT=1200MiB`). Verified initial full upload (`284 GiB`), unattended scheduled `03:15` incremental run, and 3-second test restore of `/mnt/data/backups/postgres` to `/tmp`.

### T-025 — System metrics & logs dashboard (`Beszel`)
- **Status**: `done`
- **Artifacts**: `modules/services/beszel.nix`, `flake.nix`, `docs/runbook.md`, `README.md`
- **Summary**: Deployed lightweight native `services.beszel.hub` (`127.0.0.1:8090`) and `services.beszel.agent` (`127.0.0.1:45876`) behind Caddy HTTPS (`younix.proxy.routes.status` → `https://status.<domain>`, Tailscale-only, ~26 MB combined RAM peak) with passwordless `AUTO_LOGIN=admin@younix.local` and `SHARE_ALL_SYSTEMS=true` (ready for future Pocket-ID OIDC). Provisioned `younix` declaratively via `/var/lib/beszel-hub/beszel_data/config.yml` and auto-paired the local agent via `younix-beszel-agent-key.service`. Enabled Intel QuickSync GPU telemetry (`intel_gpu_top` + `CAP_PERFMON` + `perf_event_open`), systemd service status & per-service `journald` logs (`systemd-journal`), extra filesystems (`/mnt/data`, `/mnt/disk1`, `/mnt/parity1`), and standby-safe S.M.A.R.T. monitoring (`smartmon.enable = true`, `SMART_INTERVAL = "1h"`, `tags = [ ]` override working around the nixpkgs `testing` build-tag bug). Verified live metrics, Intel GPU, S.M.A.R.T. drives, systemd logs, and `/dev/sda` remaining in `standby`.

### T-023 — Enhanced front-panel LED states (standby color & status feedback)
- **Status**: `done`
- **Artifacts**: `modules/leds.nix`, `docs/runbook.md`, `README.md`
- **Summary**: Extended `younix-leds` to poll drive power state via standby-safe `hdparm -C` (showing dim blue for spun-down bays and white + I/O blink for active bays without waking sleeping HDDs), show red on SMART/offline faults, and switch the Power LED to steady amber when any configured array mountpoint is missing. Verified active/standby transitions live on `younix` alongside `hd-idle` and documented the LED legend in `docs/runbook.md`.

### T-019 — System health & failure notifications (`ntfy.sh`)
- **Status**: `done`
- **Artifacts**: `modules/alerts.nix`, `modules/storage.nix`, `flake.nix`, `secrets/secrets.yaml`, `docs/runbook.md`, `README.md`
- **Summary**: Deployed `ntfy.sh` push failure alerts with topic URL and optional access token encrypted in `secrets/secrets.yaml` (`ntfy/url`, `ntfy/token` → `/run/secrets/rendered/ntfy.env`). Added `younix-notify` CLI (with 4 KB inline payload truncation) and reusable `younix-notify@.service` (`OnFailure=younix-notify@%n.service` with unit exit status and last 25 `journalctl` lines) wired to `snapraid-precheck`, `snapraid-sync`, `snapraid-scrub`, `postgresqlBackup`, `younix-postgres-hdd-sync`, `restic-backups-offsite`, `comin`, and `smartd`. Wired `smartd` S.M.A.R.T. warnings (`-m root -M exec`, `urgent` priority) and `comin` `postBuildCommand` / `postDeploymentCommand` failure hooks (`COMIN_STATUS=failed`). Verified live delivery of `younix: restic-backups-offsite failed` on phone/Mac and confirmed `smartd` monitoring all 4 drives cleanly.

### T-009 — Expand HDD array with 2nd pair of 4 TB drives (post-migration)
- **Status**: `done`
- **Artifacts**: `modules/storage.nix`, `modules/services/beszel.nix`, `docs/runbook.md`, `README.md`
- **Summary**: Decommissioned the old NAS, installed its two 4 TB drives into bays 3 & 4 (`LUKS-DATA2`/`DATA2` on `WD40EFRX` in bay 3 and `LUKS-DATA3`/`DATA3` on `WD40EFAX` in bay 4), wiped old `linux_raid_member` signatures, LUKS2-encrypted with `/etc/keys/hdd.key`, formatted `ext4 -m 1`, locked `/mnt/disk2` and `/mnt/disk3` with `chattr +i`, added `d2`/`d3` to `dataDisks` in `modules/storage.nix` and `Disk2`/`Disk3` to Beszel `EXTRA_FILESYSTEMS`, and documented the expansion procedure in `docs/runbook.md`. Verified unattended 4-drive LUKS2 unlock across reboot, MergerFS pool at `11T` (`9.3T` free), `snapraid sync` + `snapraid status` with 0 errors and `.snapraid.content` on all 3 data drives + NVMe, `hd-idle` managing all 4 drives at `1800s`, and `younix-leds` showing all 4 bays active white + steady white Power LED.

### T-026 — Idle power optimization & BIOS PCIe ASPM
- **Status**: `done`
- **Artifacts**: `modules/power.nix`, `modules/services/beszel.nix`, `flake.nix`, `README.md`
- **Summary**: Switched Ethernet to the 2.5GbE Intel I226-V port (`enp4s0`) and disabled the unused 10GbE Marvell AQC113 (`Onboard LAN 1`) in the UGREEN BIOS (`Ctrl+F1` advanced menu), alongside enabling CPU C-states and PCIe ASPM across all root ports. Added `modules/power.nix` (`pcie_aspm.policy=powersave`, PCI/USB runtime PM excluding SATA AHCI `0x0106*` and USB HID, Intel HWP `balance_power` EPP, and `ethtool`) and wrapped `smartctl` in `modules/services/beszel.nix` with a standby-safe `hdparm -C` check + `--scan-open` → `--scan` rewrite so Beszel's hourly S.M.A.R.T. poll never wakes sleeping HDDs. Verified all 4 PCIe root ports and devices report `ASPM L1` / `L0s L1 Enabled` with zero AER/PCIe/SATA errors, CPU package idles at `0.75 W` (RAPL), and both HDDs remain in `standby` across `beszel-agent` restarts.

### T-027 — Web file browser (`FileBrowser Quantum`)
- **Status**: `done`
- **Artifacts**: `modules/services/filebrowser.nix`, `modules/samba.nix`, `flake.nix`, `README.md`
- **Summary**: Deployed native FileBrowser Quantum v2 (`2.0.2-stable` from `nixpkgs-unstable`) on `127.0.0.1:8095` behind Caddy HTTPS (`https://files.<domain>`, LAN + Tailscale, passwordless `noauth` ready for future Pocket-ID OIDC). Exposed `/mnt/data/{share,media,photos}` with background indexing disabled (`folderPath: "/"`, `viewable: true`) to preserve `hd-idle` HDD spindown, NVMe-backed SQLite DB & cache (`/var/lib/filebrowser-quantum`, `/var/cache/filebrowser-quantum`), `ffmpeg` previews, `server.filesystem` `0660`/`2770` permissions, and hardened systemd limits (`MemoryHigh=256M`, `MemoryMax=512M`). Updated `younix-samba-dirs.service` in `modules/samba.nix` to enforce `root:<share>` + `2770` (setgid) across every mounted `/mnt/disk*` MergerFS branch so files created by non-Samba apps inherit the share group on all drives. Verified live browsing of Share/Media/Photos and `0660` group-writable file creation.

### T-020 — GitHub Actions CI & Dependabot for NixOS flake updates
- **Status**: `done`
- **Artifacts**: `.github/workflows/check.yml`, `.github/dependabot.yml`, `README.md`
- **Summary**: Added GitHub Actions CI (`.github/workflows/check.yml`) using `cachix/install-nix-action@v32` to run fast `nix flake check` on pushes to `main`/`testing-younix` (ignoring docs-only changes) and full `nix build .#nixosConfigurations.younix.config.system.build.toplevel --no-link` on pull requests and manual `workflow_dispatch` runs. Added `.github/dependabot.yml` for weekly Monday `06:00` (`Europe/Zurich`) grouped PRs tracking `nix` (`flake.lock`) and `github-actions`. Verified green CI runs on `main` and end-to-end Dependabot PR validation (catching a `caddy.withPlugins` hash mismatch on a Caddy `2.11.9` bump before `comin` could pull it).

### T-028 — Usenet `*arr` media automation stack (`SABnzbd`, `Prowlarr`, `Radarr`, `Sonarr`)
- **Status**: `done`
- **Artifacts**: `modules/services/arr.nix`, `modules/storage.nix`, `modules/backups.nix`, `flake.nix`, `secrets/secrets.yaml`, `README.md`
- **Summary**: Deployed native `services.sabnzbd`, `services.prowlarr`, `services.radarr`, and `services.sonarr` bound to loopback behind Caddy HTTPS (`{sabnzbd,prowlarr,radarr,sonarr}.<domain>`, LAN + Tailscale only) with tightly scoped `allowUnfreePredicate` for `unrar`, `Forms` login enabled, shared `media` group (`UMask = 0007`, SABnzbd `permissions = "770"`, `younix-arr-dirs.service` provisioning `/mnt/data/media/downloads/{incomplete,complete/{movies,shows}}`), and cgroup memory caps. Configured SABnzbd declaratively (`Eweka`, `movies`/`shows` categories, `inet_exposure = 4`, `host_whitelist`, `allowConfigWrite = true`) and pinned all `*arr`/SABnzbd API keys + Eweka credentials via `sops-nix` (`secrets/secrets.yaml` under `arr.*`). Excluded `/media/downloads/` from SnapRAID in `modules/storage.nix` and added atomic online SQLite snapshots (`/var/backup/arr`) + state dirs to offsite `restic` backups in `modules/backups.nix`. Verified live end-to-end NZBgeek → Prowlarr → Radarr/Sonarr → SABnzbd (Eweka) → Jellyfin downloads and Helmarr iOS connectivity.

### T-029 — Media discovery & request UI (`Seerr`)
- **Status**: `done`
- **Artifacts**: `modules/services/arr.nix`, `modules/backups.nix`, `README.md`
- **Summary**: Deployed native `services.seerr` (the unified successor to Jellyseerr/Overseerr) bound to `127.0.0.1:5055` with systemd memory caps (`MemoryHigh=384M`, `MemoryMax=768M`) behind Caddy HTTPS (`https://requests.<domain>`, LAN + Tailscale only). Added atomic online SQLite snapshots (`/var/backup/seerr`) and `services.seerr.configDir` to offsite `restic` backups in `modules/backups.nix` (excluding logs, caches, and live `.sqlite3*` files). Verified live Jellyfin sign-in and end-to-end Seerr → Sonarr/Radarr → SABnzbd → Jellyfin requests.

### T-024 — Declarative Immich configuration (`services.immich.settings`)
- **Status**: `done`
- **Artifacts**: `modules/services/immich.nix`, `docs/runbook.md`, `README.md`
- **Summary**: Exported live Immich `system-config` from PostgreSQL and migrated `modules/services/immich.nix` from `settings = null` to declarative `services.immich.settings` (zero secrets/domains in Git). Configured Intel QuickSync QSV hardware video transcoding & decoding (`ffmpeg.accel = "qsv"`, `/dev/dri/renderD128`), `storageTemplate` (`{{y}}/{{MM}}/{{dd}}/{{filename}}`), ML (`clip`, `facialRecognition`, and `duplicateDetection` enabled; `ocr` disabled to avoid OpenVINO dynamic-shape memory bloat), Pentium Gold 8505-tuned job concurrency, `newVersionCheck.enabled = false`, and nightly DB dump (`03:05`) + External Library scan (`03:10`) aligned with the `03:00–04:00` backup/SnapRAID window so sleeping HDDs wake once per night. Verified clean `comin` deployment and `immich-server` v3.4.2 startup on `younix`.

### T-016 — Paperless-ngx document management
- **Status**: `done`
- **Artifacts**: `modules/services/paperless.nix`, `modules/samba.nix`, `modules/backups.nix`, `flake.nix`, `secrets/secrets.yaml`, `README.md`
- **Summary**: Deployed native `services.paperless` (Paperless-ngx v3.5.1) behind Caddy HTTPS (`younix.proxy.routes.docs` → `https://docs.<domain>`, LAN + Tailscale) with `eng+deu` OCR (`PAPERLESS_OCR_MODE = "auto"`, Tika/Gotenberg disabled for 8 GB RAM), dedicated `paperless` database on the shared NVMe PostgreSQL instance (backed up nightly via `modules/backups.nix`), and hybrid storage (`/mnt/data/documents` on HDD pool guarded by `ConditionPathIsMountPoint`, `/var/lib/paperless` on NVMe, and a standby-safe NVMe Samba `inbox` consume share at `/var/lib/paperless-inbox/consume` with `SupplementaryGroups = [ "inbox" ]` and `PrivateUsers = false`). Encrypted `paperless/admin_password` and `paperless/secret_key` via `sops-nix`, tuned worker concurrency and systemd cgroup limits for 8 GB RAM, and aligned trash/sanity crons to the nightly `03:00–04:00` wake window. Verified live login at `https://docs.<domain>` and end-to-end PDF ingestion from macOS Finder via `smb://younix.local/inbox`.

### T-030 — Pocket ID passkey OIDC identity provider (`https://auth.<domain>`)
- **Status**: `done`
- **Artifacts**: `modules/services/pocket-id.nix`, `modules/backups.nix`, `flake.nix`, `secrets/secrets.yaml`, `docs/runbook.md`, `README.md`
- **Summary**: Deployed native `services.pocket-id` (v2.19.3) bound to `127.0.0.1:1411` behind Caddy HTTPS (`younix.proxy.routes.auth` → `https://auth.<domain>`, LAN + Tailscale) backed by a dedicated `pocket-id` database on the shared NVMe PostgreSQL instance (Unix socket peer auth via `/run/postgresql`, automatically captured in nightly `pg_dumpall` + HDD mirror + `restic`), with `ALLOW_INSECURE_CALLBACK_URLS = false`, `TRUST_PROXY = true`, `MemoryHigh=128M`/`MemoryMax=256M`, and `/var/lib/pocket-id` included in offsite `restic`. Loaded `sops.templates."pocket-id.env"` (`APP_URL` + `ENCRYPTION_KEY`) via `lib.mkAfter` on `EnvironmentFile` so it cleanly overrides NixOS's default `http://localhost`. Verified OIDC discovery and passkey bootstrap at `https://auth.<domain>/setup`.

### T-031 — Integrate `younix` services with Pocket ID OIDC
- **Status**: `done`
- **Artifacts**: `modules/services/beszel.nix`, `modules/services/filebrowser.nix`, `modules/services/paperless.nix`, `modules/services/immich.nix`, `secrets/secrets.yaml`, `README.md`
- **Summary**: Integrated `younix` services with Pocket ID (`https://auth.<domain>`) while preserving local break-glass admin logins: **Beszel** (`USER_CREATION = "true"`, OAuth2 `oidc` provider configured in `/_/`), **FileBrowser Quantum v2** (`auth.methods.oidc` rendered via `sops.templates` + systemd `LoadCredential`, `adminGroup` mapping), **Paperless-ngx** (`django-allauth` OpenID Connect + `PAPERLESS_SOCIAL_ACCOUNT_SYNC_GROUPS` with `groups` scope and `admin` superuser/staff mapping), **Immich** (declarative `services.immich.settings.oauth` using `._secret` for issuer URL & client credentials, supporting web + `app.immich:///oauth-callback` mobile auth), and **Jellyfin** (`K0lin/jellyfin-plugin-sso` with `groups` scope & `Role Claim = groups` mapping, sealing new SSO users with `SSOController` + random password hash while keeping Quick Connect for TV clients). Verified live passkey sign-in across all five services.

### T-022 — Disk failure recovery drill + simplified emergency runbook
- **Status**: `done`
- **Artifacts**: `docs/runbook.md`, `modules/storage.nix`, `modules/leds.nix`
- **Summary**: Condensed Sections 4 & 5 of `docs/runbook.md` (NVMe keyfile recovery, failed data/parity drive replacement, accidental deletion, bit-rot repair, and a non-destructive Scenario 5 drill) and executed the drill end-to-end. Caught and fixed real-world recovery traps: switched NVMe keyfile recovery to macOS `pbpaste | ... | ssh` (avoiding Linux's 4095-byte `MAX_CANON` single-line TTY paste truncation on the 5464-char base64 `hdd.key`, terminal echo, and shell history), added `younix-perms` (`younix-perms-save.service` chained after nightly `snapraid-sync`) to preserve & restore exact per-file `uid`/`gid`/`mode` after `snapraid fix`, replaced `systemctl restart mnt-data.mount` with `sudo reboot` in Scenario 1, added `wipefs -a` and physical SATA bay (`by-path`) mapping, and upgraded the degraded-array front-panel Power LED in `modules/leds.nix` from amber (`255 120 0`, brightness `32`) to unmistakable bright red (`255 0 0`, brightness `128`). Verified password-manager keyfile integrity, degraded-array LED + `snapraid-precheck` abort + `ntfy.sh` alert, full 64 MB loopback `sfdisk` → LUKS2 → `ext4` workflow, and `snapraid status` reporting 0 errors.

### T-032 — SMTP email notifications for Pocket ID
- **Status**: `done`
- **Artifacts**: `modules/services/pocket-id.nix`, `secrets/secrets.yaml`, `docs/runbook.md`
- **Summary**: Configured declarative outbound SMTP for Pocket ID via Metanet (`SMTP_HOST`, `SMTP_PORT`, `SMTP_TLS`, `SMTP_FROM`, `SMTP_USER`, `SMTP_PASSWORD` encrypted in `secrets/secrets.yaml` under `pocket_id.smtp_*` and rendered into `sops.templates."pocket-id.env"`). Enabled `UI_CONFIG_DISABLED = true` with declarative `APP_NAME = "younix"`, `ALLOW_USER_SIGNUPS = "disabled"`, `ALLOW_OWN_ACCOUNT_EDIT = false`, and email notifications/one-time access toggles (`EMAIL_LOGIN_NOTIFICATION_ENABLED`, `EMAIL_ONE_TIME_ACCESS_AS_ADMIN_ENABLED`, `EMAIL_ONE_TIME_ACCESS_AS_UNAUTHENTICATED_ENABLED`, `EMAIL_API_KEY_EXPIRATION_ENABLED`). Verified live test email delivery from Pocket ID's Admin UI.
