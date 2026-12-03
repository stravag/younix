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

## Phase 3 — Self-Hosted Services

### T-030 — Pocket ID passkey OIDC identity provider (`https://auth.<domain>`)
- **Status**: `in-progress`
- **Depends on**: `T-006`, `T-012`, `T-017`, `T-018`
- **Goal**: Deploy native `services.pocket-id` as a lightweight, passkey-only OpenID Connect (OIDC) provider on `https://auth.<domain>` backed by the shared NVMe PostgreSQL instance, ready for incremental per-service SSO integration.
- **Scope**:
  - Create `modules/services/pocket-id.nix` and register it in `flake.nix`.
  - Provision a `pocket-id` PostgreSQL database & role (`ensureDatabases` / `ensureUsers` with `ensureDBOwnership = true`) using local Unix socket peer auth (`/run/postgresql`) so it is automatically included in nightly `services.postgresqlBackup` (`pg_dumpall`) and mirrored to `/mnt/data/backups/postgres`.
  - Encrypt `pocket_id/encryption_key` in `secrets/secrets.yaml` and render `sops.templates."pocket-id.env"` with `APP_URL=https://auth.<domain>` and `ENCRYPTION_KEY` (keeping the personal domain and encryption key out of the public repo).
  - Configure `services.pocket-id` bound to loopback (`127.0.0.1:1411`, `TRUST_PROXY = "127.0.0.1"`, `ALLOW_INSECURE_CALLBACK_URLS = false`, `ANALYTICS_DISABLED = true`), ordered after `postgresql.service`, with systemd cgroup memory limits (`MemoryHigh`/`MemoryMax`) suitable for 8 GB RAM.
  - Add Caddy reverse-proxy route `younix.proxy.routes.auth` (`https://auth.<domain>`, LAN + Tailscale only).
  - Include Pocket ID's NVMe state directory (`/var/lib/pocket-id`, for uploads/avatars/keys) in `modules/backups.nix` (`restic` offsite backup).
  - Document bootstrap (`/setup`, registering ≥ 2 passkeys to prevent lockout, and one-time invite links for family users) in `docs/runbook.md`.
- **Verification**:
  - Deploy via `comin` and confirm `pocket-id.service` is active and connected to PostgreSQL cleanly.
  - Verify from `younix` that `https://auth.<domain>/.well-known/openid-configuration` resolves and returns valid OIDC discovery JSON (confirming server-to-server hairpin access for downstream apps).
  - Complete `/setup` at `https://auth.<domain>/setup` and register at least two passkeys (e.g. iCloud Keychain + secondary device/password manager).

### T-031 — Integrate `younix` services with Pocket ID OIDC (one by one)
- **Status**: `blocked` (waiting on `T-030`)
- **Depends on**: `T-030`
- **Goal**: Incrementally connect OIDC-capable `younix` services to Pocket ID (`https://auth.<domain>`) one at a time, replacing temporary passwordless/local-only logins while keeping break-glass access intact.
- **Scope** (integrate sequentially, verifying each before moving to the next):
  - [ ] **Immich** (`https://photos.<domain>`): Register OIDC client in Pocket ID (web + mobile `app.immich:///oauth-callback`), add declarative OIDC config to `services.immich.settings` in `modules/services/immich.nix` (with secrets/domain via `sops-nix`), and keep local admin password as break-glass.
  - [ ] **Beszel** (`https://status.<domain>`): Register OIDC client in Pocket ID, configure OIDC provider in PocketBase admin (`/_/`), and remove `AUTO_LOGIN` from `modules/services/beszel.nix`.
  - [ ] **FileBrowser Quantum v2** (`https://files.<domain>`): Register OIDC client in Pocket ID, store client credentials in `secrets/secrets.yaml`, and switch `modules/services/filebrowser.nix` from `auth.methods.noauth` to `auth.methods.oidc` via `sops.templates`.
  - [ ] **Paperless-ngx** (`https://docs.<domain>`): Register OIDC client in Pocket ID and enable `django-allauth` OIDC in `modules/services/paperless.nix` (with client credentials/domain via `sops-nix`).
  - *(Intentionally out of scope: **Jellyfin** stays on local auth so TV/10-foot clients keep working; **`*arr` + SABnzbd** stay on `Forms` + API keys for mobile companion apps like Helmarr.)*
- **Verification**:
  - Sign in to each integrated service via Pocket ID passkey over LAN and Tailscale (and verify Immich iOS app OAuth callback).

### T-032 — SMTP email notifications for Pocket ID
- **Status**: `blocked` (waiting on `T-030`)
- **Depends on**: `T-030`
- **Goal**: Configure outbound SMTP in `modules/services/pocket-id.nix` (credentials in `secrets/secrets.yaml` via `sops-nix`) so Pocket ID can send login/passkey alerts and one-time access emails instead of relying solely on admin-generated invite links.
- **Scope**:
  - Choose an SMTP provider/relay and add encrypted `pocket_id/smtp_*` secrets to `secrets/secrets.yaml`.
  - Wire `SMTP_HOST`, `SMTP_PORT`, `SMTP_FROM`, `SMTP_USER`, `SMTP_PASSWORD`, and `SMTP_TLS` into `sops.templates."pocket-id.env"`.
- **Verification**:
  - Send a test email from Pocket ID's Admin UI and confirm delivery.

---

## Phase 4 — Backups, Observability & CI

### T-021 — Backup & restore drill + simplified emergency runbook
- **Status**: `ready`
- **Depends on**: `T-017`, `T-018`
- **Goal**: Simplify the backup/restore sections of `docs/runbook.md` into a short, scannable, stress-proof checklist executable without an LLM, and validate it end-to-end with a real restore drill.
- **Scope**:
  - Trim and restructure `docs/runbook.md` so emergency recovery steps are concise, step-by-step, and free of explanatory clutter (moving reference/architecture notes elsewhere if needed).
  - Run an end-to-end restore drill from Backblaze B2 (`restic-offsite` and standalone `restic` using password-manager credentials) covering file recovery, PostgreSQL dump verification/restore, and Jellyfin state restore.
  - Fix any friction or missing steps discovered during the drill.
- **Verification**:
  - Complete the restore drill following only the simplified runbook (no LLM assistance) and confirm restored data/DB integrity.

### T-022 — Disk failure recovery drill + simplified emergency runbook
- **Status**: `ready`
- **Depends on**: `T-007`
- **Goal**: Simplify the drive-failure sections of `docs/runbook.md` into a short, stress-proof checklist executable without an LLM, and rehearse a disk-failure recovery scenario end-to-end.
- **Scope**:
  - Condense `docs/runbook.md` drive-failure procedures (failed data drive, failed parity drive, accidental deletion, NVMe keyfile recovery) into minimal, unambiguous copy-paste steps.
  - Design and run a safe disk-failure drill (e.g., simulated/safe test recovery or spare drive swap) verifying LUKS2 setup, SnapRAID rebuild (`snapraid fix`), MergerFS remount, and front-panel LED behavior.
  - Refine the runbook based on anything that felt unclear or slow during the drill.
- **Verification**:
  - Complete the disk-failure drill following only the simplified runbook (no LLM assistance) with zero data loss and `snapraid status` reporting clean.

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
