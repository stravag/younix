# Operations & Recovery Runbook

Day-to-day administration, storage maintenance, and failure recovery procedures for `younix`.
For initial one-time OS and disk setup, see the [Bootstrap Guide](bootstrap.md).

### Emergency Quick Jump

| Emergency                                               | Go To                                                                                    |
| :------------------------------------------------------ | :--------------------------------------------------------------------------------------- |
| Accidental file deletion (before `04:00` SnapRAID sync) | [Scenario 3: Recover Deleted Files](#scenario-3-recovering-accidentally-deleted-files)   |
| Restore file/folder from offsite Backblaze B2           | [12.1 Restore a File or Folder](#121-restore-a-file-or-folder-on-younix)                 |
| Restore from B2 on another machine (no `younix`)        | [12.2 Standalone Restore](#122-standalone-restore-from-another-machine)                  |
| Restore PostgreSQL (Immich / Paperless / Pocket ID)     | [12.3 Restore PostgreSQL Databases](#123-restore-postgresql-databases)                   |
| Restore Jellyfin / `*arr` / Seerr state & SQLite DBs    | [12.4 Restore Jellyfin & SQLite Services](#124-restore-jellyfin-and-arr-sqlite-services) |
| Full bare-metal recovery (NVMe + HDD total loss)        | [12.5 Full Bare-Metal Disaster Recovery](#125-full-bare-metal-disaster-recovery)         |
| Failed data or parity HDD                               | [Section 5: Drive Failure & Recovery](#5-drive-failure-and-recovery-runbook)             |
| Reinstalled NVMe (restore LUKS + `sops` keys)           | [Section 4: Keyfile Recovery](#4-keyfile-recovery-if-the-1-tb-nvme-is-reinstalled)       |

---

## 1. Day-to-Day GitOps Workflow (`comin`)

1. Edit Nix files locally on your Mac, commit, and `git push` to `main`.
2. `comin` on `younix` polls `origin/main` every **60 seconds** (`60s` in `modules/gitops.nix`), builds the new system,
   and switches to it automatically.
3. For risky changes (storage, networking, firewall, SSH, bootloader), push to branch **`testing-younix`** instead—
   `comin` activates it temporarily (`test` mode), so a reboot automatically reverts to `main`.

```bash
# Connect from macOS
ssh ranil@younix.local

# Check GitOps deployment status
comin status

# Trigger an immediate fetch & deploy without waiting for the 1h poll
sudo comin fetch

# Follow deployment logs
journalctl -u comin -f
```

---

## 2. Storage Operations (LUKS2 + MergerFS + SnapRAID)

### Health & Status Cheatsheet

```bash
# Inspect LUKS mappers, filesystems, and mounts
lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINT
findmnt -R /mnt
df -h /mnt/parity1 /mnt/disk1 /mnt/disk2 /mnt/disk3 /mnt/data

# Inspect SnapRAID parity status & pending changes
sudo snapraid status
sudo snapraid diff

# Check scheduled nightly sync (04:00) and weekly scrub (Sun 05:30) logs
journalctl -u snapraid-precheck -u snapraid-sync -u snapraid-scrub -n 50
systemctl list-timers 'snapraid*'

# Check disk health (smartd) & HDD spindown state (hd-idle) without waking sleeping drives
systemctl status smartd hd-idle
journalctl -u smartd -u hd-idle -n 30
sudo hdparm -C /dev/sd?
for d in /dev/sd?; do echo "=== $d ==="; sudo smartctl -n standby -H -l selftest "$d"; done
```

### Disk Health (`smartd`) & HDD Spindown (`hd-idle`)

- **`smartd`** monitors all SATA HDDs and NVMe SSDs (`DEVICESCAN`), runs weekly **Short** self-tests (Saturday `04:xx`)
  and monthly **Long** self-tests (1st of the month `04:xx`, aligned with the `04:00` SnapRAID sync window while HDDs
  are awake), and uses `-n standby,q` so routine 30-minute polls never spin up sleeping drives.
- **`hd-idle`** spins down idle array HDDs after **30 minutes** (`1800s`) via ATA standby commands (`-c ata`), leaving
  NVMe SSDs and USB devices untouched (`-i 0`). `younix-leds` (`smartctl -n standby`) and `smartd` (`-n standby,q`) are
  standby-safe and will not wake sleeping drives.
- If you run a **manual Long SMART self-test** (`sudo smartctl -t long /dev/sdX`, ~8–9 h on 4 TB WD Red Plus), pause
  `hd-idle` while it runs so standby commands don't interrupt it:
  ```bash
  sudo systemctl stop hd-idle
  sudo smartctl -t long /dev/sdX
  # Once complete (check with `sudo smartctl -l selftest /dev/sdX`):
  sudo systemctl start hd-idle
  ```

### When Automated Sync Aborts (`snapraid-precheck` Delete Threshold)

`snapraid-precheck.service` automatically aborts nightly `snapraid sync` if **more than 100 files** were deleted since
the last sync, protecting your parity against accidental `rm -rf` or app bugs.

1. Inspect what changed:
   ```bash
   sudo snapraid diff
   ```
2. **If the deletions were accidental:** Jump
   to [Scenario 3: Recovering Accidentally Deleted Files](#scenario-3-recovering-accidentally-deleted-files).
3. **If the deletions were intentional** (e.g., cleaning up old media): Run a manual sync once to commit them to parity:
   ```bash
   sudo snapraid sync
   ```
   Automated nightly syncs will resume normally afterward.

### Expanding the Array (Adding Data Drives)

To add one or more new data drives (each must be ≤ the parity drive size):

1. **Power down, install the drive(s), and inspect them:**
   ```bash
   lsblk -bo NAME,SIZE,MODEL,SERIAL,FSTYPE,PARTLABEL,MOUNTPOINT
   ls -l /dev/disk/by-id/ata-*
   for d in /dev/sd?; do echo "=== $d ==="; sudo smartctl -H "$d"; done
   ```
2. **Wipe old signatures, partition (`LUKS-DATA<N>`), encrypt with `/etc/keys/hdd.key`, format `ext4`, and lock mountpoints:**
   ```bash
   N=2  # <-- next data disk number (2 for d2/DATA2, 3 for d3/DATA3, ...)
   NEW_DISK=/dev/disk/by-id/ata-<MODEL_SERIAL_NEW_DRIVE>

   # Wipe any leftover RAID/filesystem signatures from a previous NAS (if present)
   sudo wipefs -a "${NEW_DISK}"-part* "$NEW_DISK" 2>/dev/null || sudo wipefs -a "$NEW_DISK"

   # Partition, encrypt (LUKS2), and format (1% reserved keeps usage safely below parity)
   printf "label: gpt\ntype=linux, name=\"LUKS-DATA${N}\"\n" | sudo sfdisk "$NEW_DISK"
   sudo udevadm settle
   sudo cryptsetup luksFormat --type luks2 --batch-mode --key-file /etc/keys/hdd.key "/dev/disk/by-partlabel/LUKS-DATA${N}"
   sudo cryptsetup open --key-file /etc/keys/hdd.key "/dev/disk/by-partlabel/LUKS-DATA${N}" "crypt_data${N}"
   sudo mkfs.ext4 -m 1 -L "DATA${N}" "/dev/mapper/crypt_data${N}"
   sudo cryptsetup close "crypt_data${N}"

   # Lock empty mountpoint immutable so nothing can write to NVMe if unmounted
   sudo mkdir -p "/mnt/disk${N}"
   sudo chattr +i "/mnt/disk${N}"
   ```
3. **Register the drive(s) in NixOS:**
   - Append the new `d<N>` entry to `younix.storage.dataDisks` in `hosts/younix/server.nix` (automatically updates `/etc/crypttab`, ext4 mounts, MergerFS `/mnt/data`, SnapRAID `dataDisks` + `.snapraid.content`, `snapraid-precheck`, `hd-idle`, and `younix-leds`).
   - Add `/mnt/disk<N>__Disk<N>` to `EXTRA_FILESYSTEMS` in `modules/services/beszel.nix`.
   - Test on `testing-younix` first (`sudo comin fetch`), then merge to `main`, run `sudo comin fetch`, and `sudo reboot` once so `/mnt/data` remounts cleanly across all services and unattended boot unlock is verified.
4. **Sync SnapRAID (and optionally rebalance):**
   ```bash
   sudo snapraid sync
   sudo snapraid status
   df -h /mnt/parity1 /mnt/disk1 /mnt/disk2 /mnt/disk3 /mnt/data
   ```
   - MergerFS uses `category.create=mfs` (most free space), so new writes naturally fill the new drive(s) without rebalancing.
   - To spread existing data evenly right away instead, pause `snapraid-sync.timer`, run `sudo mergerfs.balance /mnt/data` inside `tmux`, then run `sudo snapraid sync` and restart `snapraid-sync.timer`.

---

## 3. Secrets Management (`sops-nix`)

Encrypted secrets live in `secrets/secrets.yaml` and are encrypted with `age` for two recipients listed in `.sops.yaml`:

- Your macOS admin key (`~/Library/Application Support/sops/age/keys.txt`) — used to view and edit secrets locally.
- `younix`'s host key (`/etc/keys/sops.key`) — used by `sops-nix` to decrypt secrets into in-memory
  `/run/secrets/<name>` at boot/activation.

### Day-to-Day: Adding or Editing Secrets (on macOS)

```bash
# Edit secrets/secrets.yaml in $EDITOR (decrypts locally, re-encrypts on save)
sops secrets/secrets.yaml

# Optional: inspect decrypted contents in your terminal without editing
sops --decrypt secrets/secrets.yaml
```

To expose a secret to a NixOS service:

1. Add the key/value inside `sops secrets/secrets.yaml`.
2. Declare it in the relevant module (e.g., `sops.secrets.<name> = { owner = "..."; };`) and point the service's
   `*File` / `environmentFile` option at `config.sops.secrets.<name>.path`.
3. Commit and push; verify on `younix` with `sudo ls -la /run/secrets/`.

### Re-keying After Rotating Keys

If you ever add or replace a public key in `.sops.yaml`, re-encrypt existing secret files from your Mac:

```bash
sops updatekeys secrets/secrets.yaml
```

---

## 4. Keyfile Recovery (If the 1 TB NVMe Is Reinstalled)

Both `/etc/keys/hdd.key` (LUKS2 HDD encryption) and `/etc/keys/sops.key` (`sops-nix` decryption) live on the 1 TB NVMe
SSD and are backed up in your password manager. If you ever reinstall NixOS on a replacement NVMe SSD, restore both
keyfiles from your password manager:

### Restore `/etc/keys/hdd.key` (before unlocking/mounting HDDs)

```bash
sudo install -d -m 0700 /etc/keys
echo '<BASE64_HDD_KEY_FROM_PASSWORD_MANAGER>' | base64 -d | sudo tee /etc/keys/hdd.key > /dev/null
sudo chmod 0400 /etc/keys/hdd.key

# Verify size is exactly 4096 bytes, then unlock & mount
sudo ls -l /etc/keys/hdd.key
sudo systemctl start systemd-cryptsetup@crypt_parity1 systemd-cryptsetup@crypt_data1 systemd-cryptsetup@crypt_data2 systemd-cryptsetup@crypt_data3
sudo systemctl start mnt-parity1.mount mnt-disk1.mount mnt-disk2.mount mnt-disk3.mount mnt-data.mount
```

### Restore `/etc/keys/sops.key` (for `/run/secrets/*` decryption)

```bash
sudo install -d -m 0700 /etc/keys
sudo install -m 0600 /dev/null /etc/keys/sops.key
sudo tee /etc/keys/sops.key > /dev/null <<'EOF'
<PASTE_FULL_SOPS_AGE_KEY_FROM_PASSWORD_MANAGER>
EOF
sudo chmod 0400 /etc/keys/sops.key

# Re-activate secrets (or reboot)
sudo /run/current-system/activate
sudo ls -la /run/secrets/
```

---

## 5. Drive Failure and Recovery Runbook

### Step 0 — Identify the Failed Drive

```bash
# Check front-panel LEDs (a red bay LED = offline or SMART failure on that bay)
journalctl -u younix-leds -n 30

# Inspect attached disks, mappers, and mount points
lsblk -o NAME,SIZE,MODEL,SERIAL,FSTYPE,LABEL,MOUNTPOINT
ls -l /dev/disk/by-partlabel/

# Check SMART health on SATA drives
for d in /dev/sd?; do echo "=== $d ==="; sudo smartctl -H "$d"; done

# Check kernel I/O errors
dmesg -T | grep -iE 'ata|sd[a-z]|ext4|i/o error' | tail -n 40
```

> **Before touching anything:** Pause the nightly SnapRAID sync timer during active recovery so parity is never
> overwritten while a drive is missing or empty:
> ```bash
> sudo systemctl stop snapraid-sync.timer
> ```

---

### Scenario 1: Replacing a Failed Data Drive

Because `modules/storage.nix` uses `PARTLABEL` (`LUKS-DATA1`, `LUKS-DATA2`, `LUKS-DATA3`), **no Git changes are needed**
when replacing a failed drive with one of equal or larger size *(note: any data drive must remain ≤ the parity drive
size)*.

In the commands below, adjust `N` (`1`, `2`, or `3`) to match the failed data drive (`d1` → `1`, `d2` → `2`, `d3` →
`3`).

1. **Power down and physically replace the failed drive:**
   ```bash
   sudo poweroff
   ```
   Swap the dead drive in its bay and power `younix` back on.

2. **Pause automated sync and identify the new replacement drive:**
   ```bash
   sudo systemctl stop snapraid-sync.timer
   lsblk -o NAME,SIZE,MODEL,SERIAL,FSTYPE,MOUNTPOINT
   ls -l /dev/disk/by-id/ata-*
   ```

3. **Partition, encrypt (LUKS2), and format the replacement drive with the same labels:**
   ```bash
   N=1  # <-- 1 for d1/DATA1, 2 for d2/DATA2, 3 for d3/DATA3
   NEW_DISK=/dev/disk/by-id/ata-<MODEL_SERIAL_NEW_DRIVE>

   printf "label: gpt\ntype=linux, name=\"LUKS-DATA${N}\"\n" | sudo sfdisk "$NEW_DISK"
   sudo udevadm settle

   sudo cryptsetup luksFormat --type luks2 --batch-mode --key-file /etc/keys/hdd.key "/dev/disk/by-partlabel/LUKS-DATA${N}"
   sudo cryptsetup open --key-file /etc/keys/hdd.key "/dev/disk/by-partlabel/LUKS-DATA${N}" "crypt_data${N}"
   sudo mkfs.ext4 -m 1 -L "DATA${N}" "/dev/mapper/crypt_data${N}"
   sudo cryptsetup close "crypt_data${N}"
   ```

4. **Unlock and mount the empty replacement drive:**
   ```bash
   sudo systemctl daemon-reload
   sudo systemctl start "systemd-cryptsetup@crypt_data${N}"
   sudo systemctl start "mnt-disk${N}.mount"
   findmnt "/mnt/disk${N}"
   ```

5. **Rebuild all files on `dN` from SnapRAID parity:**
   ```bash
   # Preview/recover everything belonging to dN and save a recovery log
   sudo snapraid -d "d${N}" -l /tmp/snapraid-fix.log fix
   ```
   *(Depending on how full the 4 TB drive was, this can take several hours—run it inside `tmux` so an SSH disconnect
   won't interrupt it.)*

6. **Restore exact original Unix ownership & permissions** *(SnapRAID does not store `uid`/`gid`/`mode`; `younix-perms` replays the nightly manifest from `/var/lib/snapraid/permissions.jsonl.zst`)*:
   ```bash
   sudo younix-perms restore "/mnt/disk${N}"
   ```

7. **Verify recovered data, refresh MergerFS, and re-enable nightly sync:**
   ```bash
   # Verify checksums of every recovered file on dN
   sudo snapraid -d "d${N}" -a check

   # Update SnapRAID content files with the new drive's filesystem UUID
   sudo snapraid sync
   sudo snapraid status

   # Remount MergerFS so /mnt/data picks up the restored drive cleanly
   sudo systemctl restart mnt-data.mount

   # Re-enable nightly sync timer
   sudo systemctl start snapraid-sync.timer
   ```

---

### Scenario 2: Replacing a Failed Parity Drive

A parity drive failure loses **zero user data**—your files remain intact on the data drives, you just have no parity
redundancy until the replacement is synced.

> **Important:** The replacement parity drive must be **at least as large as your largest data drive**.

1. **Power down and physically replace the parity drive:**
   ```bash
   sudo poweroff
   ```
   Swap the dead drive and power `younix` back on.

2. **Pause automated sync and identify the new drive:**
   ```bash
   sudo systemctl stop snapraid-sync.timer
   lsblk -o NAME,SIZE,MODEL,SERIAL,FSTYPE,MOUNTPOINT
   ls -l /dev/disk/by-id/ata-*
   ```

3. **Partition, encrypt (LUKS2), and format as `PARITY1`:**
   ```bash
   NEW_PARITY=/dev/disk/by-id/ata-<MODEL_SERIAL_NEW_PARITY>

   printf 'label: gpt\ntype=linux, name="LUKS-PARITY1"\n' | sudo sfdisk "$NEW_PARITY"
   sudo udevadm settle

   sudo cryptsetup luksFormat --type luks2 --batch-mode --key-file /etc/keys/hdd.key /dev/disk/by-partlabel/LUKS-PARITY1
   sudo cryptsetup open --key-file /etc/keys/hdd.key /dev/disk/by-partlabel/LUKS-PARITY1 crypt_parity1
   sudo mkfs.ext4 -m 0 -T largefile4 -L PARITY1 /dev/mapper/crypt_parity1
   sudo cryptsetup close crypt_parity1
   ```

4. **Unlock, mount, and rebuild parity (run inside `tmux`):**
   ```bash
   sudo systemctl daemon-reload
   sudo systemctl start systemd-cryptsetup@crypt_parity1
   sudo systemctl start mnt-parity1.mount
   findmnt /mnt/parity1

   # Rebuild parity from scratch across all data drives
   sudo snapraid --force-full sync
   sudo snapraid status

   # Re-enable nightly sync timer
   sudo systemctl start snapraid-sync.timer
   ```

---

### Scenario 3: Recovering Accidentally Deleted Files

As long as `snapraid sync` has **not** run since the deletion:

```bash
# 1. Inspect deleted/missing files
sudo snapraid diff

# 2. Restore ALL deleted/missing files across the array:
sudo snapraid fix -m
#    Or restore only a specific folder or file (path relative to disk root):
#    sudo snapraid -f /share/Arzt/ fix

# 3. Restore exact original uid/gid/mode from the nightly SnapRAID permissions manifest:
sudo younix-perms restore "/mnt/data/share/Arzt"
#    (or pass `/mnt/data` to check/restore the entire pool)
```

*(If nightly `snapraid sync` already committed the deletion, restore the file from your offsite `restic` backup —
see [Section 12: Backups & Disaster Recovery](#12-backups-and-disaster-recovery).)*

---

### Scenario 4 — Repairing Silent Bit-Rot Detected by `snapraid scrub`

If `sudo snapraid status` or `journalctl -u snapraid-scrub` reports bad/corrupted blocks:

```bash
# Inspect status and affected files
sudo snapraid status

# Repair only the damaged blocks/files from parity
sudo snapraid -e fix

# Re-scrub the previously bad blocks to confirm they are clean
sudo snapraid -p bad scrub
sudo snapraid status
```

If the same drive repeatedly develops bad blocks, check `sudo smartctl -a /dev/sdX`—it is likely beginning to fail and
should be proactively replaced using [Scenario 1](#scenario-1-replacing-a-failed-data-drive)
or [Scenario 2](#scenario-2-replacing-a-failed-parity-drive).

---

## 6. File Sharing (Samba)

SMB3 shares are managed declaratively in `modules/samba.nix` with macOS Finder optimizations (`vfs_fruit` +
`streams_xattr`), Avahi/Bonjour discovery, WSDD (Windows discovery), and declarative password provisioning via
`sops-nix`.

### Connecting from macOS

1. Open **Finder** → **Locations / Network** → **`younix`** (or press **`Cmd + K`** and enter `smb://younix.local`).
2. Connect as **Registered User** with your username (e.g. `ranil`) and the matching password under
   `samba_passwords.<username>` in `secrets/secrets.yaml`.

### Setting or Rotating a Samba Password

Edit `secrets/secrets.yaml` on your Mac and set/update the user's entry under `samba_passwords`:

```bash
sops secrets/secrets.yaml
```

```yaml
samba_passwords:
  ranil: your-strong-samba-password
```

Commit and push; when `comin` deploys, `sops-nix` automatically restarts `younix-samba-passwd.service` to update Samba's
password database.

### Adding a New Share or Family Member

- **New shared folder:** Add an entry under `younix.samba.shares` in `hosts/younix/server.nix` and include its name in each user's
  `shares` list under `younix.samba.users` (its Unix group, `2770` directory permissions, and `smb.conf` section are created
  automatically).
- **New family member:** Define their NixOS account in `hosts/younix/configuration.nix`, add `samba_passwords.<name>`
  via `sops secrets/secrets.yaml`, and add them to `younix.samba.users` in `hosts/younix/server.nix` (set `personalShare = true` for a
  private `/mnt/data/users/<name>` folder).

### Diagnostics

```bash
# Check Samba, discovery, and setup services
systemctl status samba-smbd samba-wsdd younix-samba-dirs younix-samba-passwd

# Inspect effective Samba config and active client connections
testparm -s
sudo smbstatus

# Verify Samba user exists and check share directory permissions
sudo pdbedit -L
ls -ld /mnt/data/media /mnt/data/photos
```

---

## 7. Remote Access (Tailscale)

Remote access is provided by `modules/access/tailscale.nix` using **Tailscale** (outbound-only WireGuard mesh — zero router
port-forwarding). To minimize the attack surface, `tailscale0` is **not** a trusted interface: a dedicated
`younix-tailscale-in` firewall chain allows only explicitly allowlisted `tailscale0` ports (`22` for SSH, and `443` via
`modules/access/proxy.nix`) plus ICMP echo, keeping LAN services (Samba `445/139`, WSDD, Avahi) unreachable over
Tailscale.

### One-Time Enrollment (Interactive, No Auth Keys in Git)

After deploying `modules/access/tailscale.nix` to `younix`, authenticate interactively once over SSH:

```bash
sudo tailscale up --ssh=false --accept-routes=false --accept-dns=false
```

- `--ssh=false`: Keeps SSH strictly bound to OpenSSH + your `ed25519` key (a compromised Tailscale login alone cannot
  shell into `younix`).
- `--accept-routes=false`: Prevents other nodes from injecting routes into `younix`.
- `--accept-dns=false`: Keeps `younix`'s local DNS resolution untouched (important for LAN mDNS and Caddy DNS-01
  queries).

Open the printed login URL in your browser to authorize `younix`, then record its private Tailscale IPv4 address:

```bash
tailscale status
tailscale ip -4
```

### Recommended Tailscale Admin Console Hardening

1. **Device Approval:** Enable *Device approval* under **Settings → Device management** so no new device can join your
   tailnet without explicit admin approval.
2. **Key Expiry:** Disable key expiry **only** on `younix` (so the headless NAS stays online unattended); keep key
   expiry enabled on personal laptops and phones.
3. **Least-Privilege ACLs / Grants:** Restrict access in **Access Controls** so only your admin Mac can reach
   `younix:22` (SSH), while phones/family devices can only reach `younix:443` (HTTPS). Keep **Tailscale Funnel**
   disabled.
4. **Tailnet Lock (Optional):** Enable Tailnet Lock for cryptographic node-key signing if you want zero trust in
   Tailscale's control plane.

### Diagnostics

```bash
# Check Tailscale daemon and peers
systemctl status tailscaled
tailscale status
tailscale ip -4

# Verify strict tailscale0 firewall chain (only allowlisted ports + ping)
sudo iptables -L younix-tailscale-in -n -v
sudo ip6tables -L younix-tailscale-in -n -v
```

---

## 8. Reverse Proxy & HTTPS (Caddy + deSEC DNS-01)

`modules/access/proxy.nix` runs **Caddy** built with `github.com/caddy-dns/desec` to serve all web apps over HTTPS using
a single wildcard Let's Encrypt certificate (`*.<domain>`):

- **Fail-closed public/private isolation:** Routes are private by default (restricted via Caddy `remote_ip` to RFC1918 LAN and Tailscale ranges; public internet IPs are aborted). Only subdomains listed in `younix.access.publicRoutes` in `hosts/younix/server.nix` (whose service modules also opt into `allowPublic = true`) are served to WAN clients arriving via router port `443`.
- **Private domain & credentials:** Both `caddy.domain` and `caddy.desec_token` live encrypted in `secrets/secrets.yaml`
  and are rendered at runtime into `/run/secrets/rendered/caddy.env`.
- **Adding a new service route:** Any NixOS service module simply declares
  `younix.access.routes.<subdomain>.upstream = "127.0.0.1:<port>";` (with optional `allowPublic = true;` and `extraConfig`) to inherit the wildcard
  TLS cert and security headers automatically.

### Updating Caddy Secrets

```bash
sops secrets/secrets.yaml
```

```yaml
caddy:
  domain: <your-delegated-subdomain>
  desec_token: <your-desec-api-token>
```

Saving, committing, and pushing automatically restarts `caddy.service` once `comin` deploys.

### Split-Horizon LAN DNS (EdgeRouter X SFP)

Public DNS (deSEC) resolves `*.<your-delegated-subdomain>` to `younix`'s Tailscale IP (`100.x.y.z`) for remote access.
To access the same HTTPS URLs on the home LAN **without** Tailscale, DNS forwarding (`dnsmasq`) is enabled on the
EdgeRouter X SFP with a wildcard override pointing to `younix`'s static DHCP LAN IP, and the LAN DHCP server hands out
the router itself as the sole DNS server (forwarding upstream to Cloudflare `1.1.1.1` / `1.0.0.1`):

```bash
configure
set service dns forwarding listen-on switch0
set service dns forwarding cache-size 1000
set service dns forwarding name-server 1.1.1.1
set service dns forwarding name-server 1.0.0.1
set service dns forwarding options address=/<your-delegated-subdomain>/<younix-lan-ip>

delete service dhcp-server shared-network-name LAN subnet <lan-subnet> dns-server
set service dhcp-server shared-network-name LAN subnet <lan-subnet> dns-server <router-lan-ip>

commit
save
exit
```

- **ACME safety:** Caddy's DNS-01 challenge in `modules/access/proxy.nix` explicitly queries `1.1.1.1` and `9.9.9.9`, so the
  local router override never interferes with wildcard certificate renewal.
- **No secondary external DNS in DHCP:** Keep only `<router-lan-ip>` in DHCP `dns-server`; adding a public secondary DNS
  causes LAN clients to intermittently resolve the Tailscale IP instead of `<younix-lan-ip>`.

### Diagnostics

```bash
# Check Caddy service and ACME DNS-01 certificate issuance logs
systemctl status caddy
journalctl -u caddy -n 50

# Verify wildcard HTTPS certificate & proxy routing from a LAN or Tailscale device
curl -i https://health.<your-delegated-subdomain>

# Confirm port 443 is allowed on tailscale0 and LAN
sudo iptables -L younix-tailscale-in -n -v
sudo iptables -L nixos-fw -n -v | grep 443
```

### Public Access for Selected Routes (`jellyfin` & `auth`) — DDNS, CrowdSec & EdgeRouter Port-Forward

To allow access to **only** `jellyfin.<domain>` and `auth.<domain>` without Tailscale while keeping all other services (`photos`, `docs`, `files`, `status`, `*arr`, `health`) private:

1. **Automated DDNS (`modules/access/ddns.nix`):** `younix-ddns.timer` runs every 5 minutes, checks your public IPv4 (`checkipv4.dedyn.io`), and syncs deSEC `A` records strictly with `younix.access.publicRoutes` in `hosts/younix/server.nix` — creating/updating active routes and automatically deleting stale `A` records (`records: []`) when a route is removed so it falls back to `*` (Tailscale). Your EdgeRouter split-horizon DNS keeps LAN traffic local.
2. **Active Bot Defense (`modules/access/crowdsec.nix`):** Automatically enabled whenever `younix.access.publicRoutes` is non-empty. `crowdsec` (LAPI on `127.0.0.1:8082` to avoid SABnzbd on `8080`) ingests `/var/log/caddy/access.log`, `sshd`, and any service-registered logs (via `younix.access.crowdsec.*`), pulls the CrowdSec Community Blocklist via CAPI, whitelists LAN + Tailscale CIDRs, and feeds `crowdsec-firewall-bouncer` (`iptables`) to drop malicious IPs at the kernel firewall.
3. **EdgeRouter X SFP Port-Forward (TCP `443` only — never `80`, `22`, `445`, or `8096`):**
   Replace `<wan-if>` (e.g. `eth0` or `pppoe0`), `<router-lan-ip>`, and `<younix-lan-ip>`.
   *(Keep `hairpin-nat enable` so LAN devices with Tailscale Split DNS or browser DoH resolving your WAN IP still forward to Caddy instead of hitting EdgeOS GUI, and bind the EdgeOS GUI strictly to `<router-lan-ip>`.)*
   ```bash
   configure
   set service gui listen-address <router-lan-ip>
   set port-forward auto-firewall enable
   set port-forward hairpin-nat enable
   set port-forward wan-interface <wan-if>
   set port-forward lan-interface switch0
   set port-forward rule 1 description "younix HTTPS (Caddy)"
   set port-forward rule 1 forward-to address <younix-lan-ip>
   set port-forward rule 1 forward-to port 443
   set port-forward rule 1 original-port 443
   set port-forward rule 1 protocol tcp
   commit
   save
   exit
   ```
4. **App-Level Hardening Checklist:**
   - **Jellyfin:** In **Dashboard → Networking → Known proxies**, add `127.0.0.1` so Jellyfin logs and locks out real external IPs. Under **Users**, hide your admin account from login screens and set failed-login lockout (e.g. `5` attempts).
   - **Pocket ID (`auth`):** Confirm public user signups are disabled and restrict non-Jellyfin OIDC clients (`immich`, `paperless`, `filebrowser`, `beszel`) by user group so Jellyfin-only accounts cannot log into admin/personal services.

```bash
# Check DDNS & CrowdSec health
systemctl status younix-ddns.timer crowdsec crowdsec-firewall-bouncer
journalctl -u younix-ddns -n 20

# Inspect CrowdSec parsers, bouncer registration, metrics, and active bans
sudo cscli bouncers list
sudo cscli collections list
sudo cscli metrics
sudo cscli decisions list

# Verify Caddy logs show the REAL external client IP (not 192.168.x.x) when testing from cellular
sudo tail -n 5 /var/log/caddy/access.log
```

---

## 9. Intel QuickSync Hardware Acceleration

`modules/graphics.nix` exposes the UGREEN DXP4800 Plus's Intel Alder Lake iGPU (Pentium Gold 8505,
`/dev/dri/renderD128`) for native hardware video transcoding and tone-mapping:

- **VA-API (`intel-media-driver` / `iHD`)**: Hardware decode (H.264, HEVC, VP9, AV1) and encode (H.264, HEVC, VP9).
- **oneVPL (`vpl-gpu-rt`)**: Intel QuickSync Video (QSV) runtime for Gen 12+ media pipelines (Jellyfin, Immich).
- **OpenCL (`intel-compute-runtime`)**: NEO OpenCL/Level Zero runtime for hardware HDR-to-SDR tone-mapping and subtitle
  burn-in filters.
- **Permissions**: Any service using `/dev/dri/renderD128` must belong to the `video` and `render` Unix groups (already
  granted to `ranil` for interactive diagnostics).

### Diagnostics

```bash
# Confirm DRM render node exists and has render/video group permissions
ls -la /dev/dri

# Verify Intel iHD VA-API driver and supported decode/encode profiles
vainfo --display drm --device /dev/dri/renderD128

# Verify Intel OpenCL platform (used for HDR tone-mapping)
clinfo --list

# Confirm Intel i915 GuC/HuC firmware loaded and authenticated cleanly
sudo dmesg | grep -iE 'i915|guc|huc'

# Monitor live GPU & video engine utilization (e.g. during transcoding)
sudo intel_gpu_top
```

---

## 10. Jellyfin Media Server

`modules/services/jellyfin.nix` deploys Jellyfin natively behind Caddy HTTPS
(`https://jellyfin.<your-delegated-subdomain>`, Tailscale-only) with Intel QuickSync (QSV) hardware transcoding:

- **Hardware transcoding:** Declaratively managed via `services.jellyfin.hardwareAcceleration` (`type = "qsv"`,
  `/dev/dri/renderD128`) and `services.jellyfin.transcoding` (`forceEncodingConfig = true`, low-power H.264/HEVC
  encoding, OpenCL HDR tone-mapping, Alder Lake decode/encode codecs). Edit `modules/services/jellyfin.nix` rather than
  the web UI to persist transcoding changes across restarts.
- **Storage layout:** SQLite DB, metadata, and trickplay/transcode caches live on the fast 1 TB NVMe
  (`/var/lib/jellyfin`, `/var/cache/jellyfin`); media libraries live on the HDD array (`/mnt/data/media`, accessible via
  the shared `media` Unix group).
- **Network access:** Exposed over HTTPS via Caddy (`https://jellyfin.<your-delegated-subdomain>`) on `tailscale0`, and
  directly on the local LAN via `http://<younix-lan-ip>:8096` (`openFirewall = true`, plus UDP `7359` LAN discovery) for
  non-Tailscale devices like smart TVs. `tailscale0` remains strictly restricted to ports `22` and `443`
  (`modules/access/tailscale.nix`).

### One-Time First-Run Setup

1. Open `https://jellyfin.<your-delegated-subdomain>` from a Tailscale-connected device and complete the initial setup
   wizard (create your admin account and add media libraries pointing at `/mnt/data/media/...`).
2. Under **Dashboard → Networking → Known Proxies**, add `127.0.0.1,::1` and save (then restart `jellyfin.service` if
   prompted) so activity logs record real client Tailscale IPs rather than `127.0.0.1`.

### Diagnostics & Transcoding Verification

```bash
# Check Jellyfin service status and logs
systemctl status jellyfin
journalctl -u jellyfin -n 50

# Confirm jellyfin group memberships (video, render, media) and render node access
id jellyfin
sudo -u jellyfin LIBVA_DRIVER_NAME=iHD vainfo --display drm --device /dev/dri/renderD128

# Inspect declaratively generated encoding.xml
sudo cat /var/lib/jellyfin/config/encoding.xml

# Verify Intel QuickSync GPU usage while streaming a transcoded video (watch Video / Render/3D engines)
sudo intel_gpu_top
```

---

## 11. Immich Photo & Video Server

`modules/services/immich.nix` deploys Immich natively (pulled from `nixpkgs-unstable` for current v3.x releases while
the base OS stays on stable `nixos-26.11`) behind Caddy HTTPS (`https://photos.<your-delegated-subdomain>`,
LAN + Tailscale) with a hybrid storage layout, declarative `services.immich.settings`, and Intel QuickSync hardware video transcoding:

- **Declarative system settings (`services.immich.settings`):** System settings are version-controlled in
  `modules/services/immich.nix` (rendering **Administration → Settings** read-only in the Web UI). This enforces Intel
  QuickSync (`qsv` on `/dev/dri/renderD128` + hardware decode), Storage Template (`{{y}}/{{MM}}/{{dd}}/{{filename}}`),
  ML (`clip` & `facialRecognition` enabled, `ocr` disabled), tuned job concurrency for the Pentium Gold 8505, and
  nightly schedules (`03:05` DB dump, `03:10` External Library scan) aligned with the `03:00–04:00` backup/SnapRAID
  window so sleeping HDDs wake once per night. Edit `modules/services/immich.nix` rather than the Web UI to change any
  system setting.
- **Hybrid storage layout:**
    - `/mnt/data/photos` — Clean, human-organized **Family Album** managed via Samba (`modules/samba.nix`), exposed
      strictly **read-only** (`ReadOnlyPaths`) to `immich-server` (via the `photos` Unix group) for indexing as an
      **External Library**.
    - `/mnt/data/immich` — Immich-managed `mediaLocation` on the MergerFS HDD pool (not exposed over Samba) holding
      mobile/web uploads (`upload/`, `library/`), profile avatars (`profile/`), and Immich DB dumps (`backups/`).
    - `/var/lib/immich/{thumbs,encoded-video}` — Fast NVMe cache projected onto
      `/mnt/data/immich/{thumbs,encoded-video}` inside `immich-server`'s mount namespace via systemd `BindPaths`. The
      underlying HDD folders stay empty (avoiding SnapRAID churn and offsite backup bloat), and timeline browsing /
      transcoded playback never wake sleeping HDDs.
    - PostgreSQL (with vector extension), Valkey/Redis, and ML models (`immich-machine-learning`) all run on the 1 TB
      NVMe SSD.
- **Hardware acceleration:** `/dev/dri/renderD128` is exposed via `services.immich.accelerationDevices` + `video`/
  `render` group memberships and `LIBVA_DRIVER_NAME=iHD`.
- **Resource isolation:** Both `immich-server` (`Nice=10`, `CPUQuota=400%`, `MemoryHigh=2500M`, `MemoryMax=3500M`,
  `OOMScoreAdjust=300`) and `immich-machine-learning` (`Nice=15`, `IOSchedulingClass=idle`, `CPUQuota=150%`,
  `MemoryHigh=3G`, `MemoryMax=4G`, `OOMScoreAdjust=500`) are cgroup-bounded alongside `zramSwap` (`zstd`, 50% RAM) so
  bulk imports never starve SSH or OOM-kill Jellyfin.
- **Mount safety:** `younix-immich-dirs.service` creates directories and `.immich` sentinel files only when `/mnt/data`
  is mounted, and `immich-server.service` uses `ConditionPathIsMountPoint=/mnt/data` so a degraded HDD array never
  writes uploads to the root NVMe.

### One-Time First-Run Setup (Users & Family Album)

*(System settings—QuickSync QSV, Storage Template, ML, and nightly cron schedules—are already applied automatically by `services.immich.settings`.)*

1. **Create your admin account:** Open `https://photos.<your-delegated-subdomain>` and register your personal admin
   account (e.g., Ranil).
2. **Wire up the shared Family Album (`/mnt/data/photos`):**
    - Under **Administration → Users**, create a dedicated **`family`** account (plus personal accounts for any other
      family members).
    - Under **Administration → External Libraries**, create an external library owned by **`family`** with import path
      **`/mnt/data/photos`**, add RAW/clutter exclusion patterns (`**/*.nef`, `**/*.dng`, `**/*.cr2`, `**/*.psd`,
      `**/Unsorted/**`, `**/._*`, `**/.DS_Store`), and trigger an initial scan.
    - Sign in once as **`family`**, open **Account Settings → Sharing (Partner Sharing)**, and share with your personal
      account and each family member's account.
    - In each family member's personal account (**Account Settings → Sharing**), turn on **"Show in timeline"** for
      **`family`**.
    - **Result:** Everyone sees the shared `/mnt/data/photos` family album in their timeline (or can log into `family`
      directly for full People/Folders views), while every user's own account & mobile backups stay private by default.

### Diagnostics & Verification

```bash
# Check Immich services (server, ML, PostgreSQL, Redis, and directory setup)
systemctl status younix-immich-dirs immich-server immich-machine-learning postgresql redis-immich
journalctl -u immich-server -u immich-machine-learning -n 50

# Confirm immich group memberships (video, render, photos) and Intel iHD access
id immich
sudo -u immich LIBVA_DRIVER_NAME=iHD vainfo --display drm --device /dev/dri/renderD128

# Verify NVMe storage vs HDD storage split (HDD thumbs/encoded-video should remain empty; NVMe fills up)
ls -la /var/lib/immich/thumbs /var/lib/immich/encoded-video
ls -la /mnt/data/immich /mnt/data/immich/thumbs /mnt/data/immich/encoded-video

# Confirm immich-server sees /mnt/data/photos read-only and has NVMe bind-mounts active
sudo nsenter -t "$(systemctl show -p MainPID --value immich-server)" -m findmnt /mnt/data/immich/thumbs /mnt/data/immich/encoded-video /mnt/data/photos

# Verify Intel QuickSync GPU usage while transcoding an uploaded video
sudo intel_gpu_top
```

---

## 12. Backups and Disaster Recovery

Nightly schedule: **`03:00`** PostgreSQL `pg_dumpall` (NVMe + mirrored to `/mnt/data/backups/postgres`) → **`03:15`** atomic SQLite snapshots + encrypted Backblaze B2 `restic` backup (`restic-offsite`).

---

### 12.1 Restore a File or Folder (on `younix`)

```bash
# 1. List snapshots (use `latest` or a specific snapshot ID)
sudo restic-offsite snapshots

# 2. (Optional) Search for a filename or path
sudo restic-offsite find "IMG_1234*"

# 3A. Safe preview into /tmp/restore-test (snapshot:subpath avoids nested /mnt/data/... dirs)
sudo rm -rf /tmp/restore-test
sudo restic-offsite restore "latest:/mnt/data/share/Arzt" --target /tmp/restore-test
sudo ls -la /tmp/restore-test
# Copy back a specific file preserving original uid/gid/mode:
# sudo cp -a "/tmp/restore-test/my-file.pdf" "/mnt/data/share/Arzt/"
sudo rm -rf /tmp/restore-test

# 3B. Or restore directly in place (ALWAYS use `--target /` with `--include` — never `--target /mnt/data/...`)
# sudo restic-offsite restore latest --target / --include "/mnt/data/share/Arzt/my-file.pdf"
```

---

### 12.2 Standalone Restore from Another Machine

Use this if `younix` is gone or unreachable. Requires `restic` (`brew install restic` on macOS, or `nix shell nixpkgs#restic` on Linux) and the 4 `restic` values saved in your password manager.

```bash
# 1. Load credentials without writing secrets to shell history (works in zsh & bash)
printf 'RESTIC_REPOSITORY: '; read -r RESTIC_REPOSITORY
printf 'RESTIC_PASSWORD: '; read -rs RESTIC_PASSWORD; echo
printf 'AWS_ACCESS_KEY_ID: '; read -r AWS_ACCESS_KEY_ID
printf 'AWS_SECRET_ACCESS_KEY: '; read -rs AWS_SECRET_ACCESS_KEY; echo
export RESTIC_REPOSITORY RESTIC_PASSWORD AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY

# 2. List snapshots and restore what you need (snapshot:subpath extracts flat into --target)
restic snapshots
rm -rf /tmp/restic-standalone
restic restore "latest:/mnt/data/backups/postgres" --target /tmp/restic-standalone

# 3. Inspect and clean up credentials + temp dir when done
ls -la /tmp/restic-standalone
rm -rf /tmp/restic-standalone
unset RESTIC_REPOSITORY RESTIC_PASSWORD AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
```

---

### 12.3 Restore PostgreSQL Databases

> **Warning:** Replaying `all.sql.zstd` replaces **all** PostgreSQL databases (`immich`, `paperless`, `pocket-id`).

```bash
# 1. Stop every service connected to PostgreSQL
sudo systemctl stop immich-server immich-machine-learning \
  paperless-web paperless-task-queue paperless-consumer paperless-scheduler \
  pocket-id

# 2. Pick dump source:
#    Option A — Local HDD mirror (fastest, from last 03:00):
DUMP=/mnt/data/backups/postgres/all.sql.zstd
#    Option B — Pull from Backblaze B2 instead (replace `latest` with snapshot ID if needed):
#    sudo rm -rf /tmp/pg-restore
#    sudo restic-offsite restore latest --target /tmp/pg-restore --include /mnt/data/backups/postgres
#    DUMP=/tmp/pg-restore/mnt/data/backups/postgres/all.sql.zstd

# 3. Verify archive integrity before touching PostgreSQL
zstd -t "$DUMP"

# 4. Drop existing app databases so pg_dumpall replays cleanly, then restore
for db in immich paperless pocket-id; do
  sudo -u postgres psql -c "DROP DATABASE IF EXISTS \"$db\" WITH (FORCE);"
done
zstdcat "$DUMP" | sudo -u postgres psql -v ON_ERROR_STOP=0 postgres

# 5. Start services back up and clean up
sudo systemctl start immich-machine-learning immich-server \
  paperless-web paperless-task-queue paperless-consumer paperless-scheduler \
  pocket-id
sudo rm -rf /tmp/pg-restore

# 6. Verify services are active
systemctl is-active postgresql immich-server paperless-web pocket-id
```

---

### 12.4 Restore Jellyfin and Arr SQLite Services

```bash
# 1. Stop Jellyfin
sudo systemctl stop jellyfin

# 2. Restore /var/lib/jellyfin and atomic SQLite snapshots (/var/backup/jellyfin)
sudo restic-offsite restore latest \
  --target / \
  --include /var/lib/jellyfin \
  --include /var/backup/jellyfin

# 3. Remove stale WAL/SHM files and install the consistent SQLite DBs
sudo rm -f /var/lib/jellyfin/data/*.db-wal /var/lib/jellyfin/data/*.db-shm
sudo install -m 0644 -o jellyfin -g jellyfin /var/backup/jellyfin/*.db /var/lib/jellyfin/data/

# 4. Start Jellyfin and verify
sudo systemctl start jellyfin
systemctl is-active jellyfin
```

**Same pattern for `*arr` & Seerr** (stop unit → restore state dir + backup dir → remove `*-wal`/`*-shm` → `install -m 0644` DBs → start unit):

| Service    | State Dir                   | Atomic SQLite Backup Dir        | Live DB Dir & Owner                                  |
| :--------- | :-------------------------- | :------------------------------ | :--------------------------------------------------- |
| `radarr`   | `/var/lib/radarr`           | `/var/backup/arr/radarr/*.db`   | `/var/lib/radarr/.config/Radarr/` (`radarr:media`)   |
| `sonarr`   | `/var/lib/sonarr`           | `/var/backup/arr/sonarr/*.db`   | `/var/lib/sonarr/.config/NzbDrone/` (`sonarr:media`) |
| `prowlarr` | `/var/lib/private/prowlarr` | `/var/backup/arr/prowlarr/*.db` | `/var/lib/private/prowlarr/` (`root:root`)           |
| `seerr`    | `/var/lib/private/seerr`    | `/var/backup/seerr/*.sqlite3`   | `/var/lib/private/seerr/db/` (`root:root`)           |

---

### 12.5 Full Bare-Metal Disaster Recovery

1. **Install NixOS & restore keys:** Follow [Bootstrap Guide](bootstrap.md) to install `github:stravag/younix#younix`, restore `/etc/keys/hdd.key` and `/etc/keys/sops.key` ([Section 4](#4-keyfile-recovery-if-the-1-tb-nvme-is-reinstalled)), and mount `/mnt/data`.
2. **Stop all stateful services:**
   ```bash
   sudo systemctl stop immich-server immich-machine-learning \
     paperless-web paperless-task-queue paperless-consumer paperless-scheduler \
     pocket-id jellyfin radarr sonarr prowlarr sabnzbd seerr caddy tailscaled
   ```
3. **Restore full snapshot into `/` (run inside `tmux`):**
   ```bash
   sudo restic-offsite restore latest --target /
   ```
4. **Install atomic SQLite snapshots & replay PostgreSQL:**
   ```bash
   # Jellyfin SQLite
   sudo rm -f /var/lib/jellyfin/data/*.db-wal /var/lib/jellyfin/data/*.db-shm
   sudo install -m 0644 -o jellyfin -g jellyfin /var/backup/jellyfin/*.db /var/lib/jellyfin/data/

   # *arr & Seerr SQLite
   sudo rm -f /var/lib/radarr/.config/Radarr/*.db-{wal,shm} /var/lib/sonarr/.config/NzbDrone/*.db-{wal,shm} \
     /var/lib/private/prowlarr/*.db-{wal,shm} /var/lib/private/seerr/db/*.sqlite3-{wal,shm}
   sudo install -m 0644 -o radarr -g media /var/backup/arr/radarr/*.db /var/lib/radarr/.config/Radarr/
   sudo install -m 0644 -o sonarr -g media /var/backup/arr/sonarr/*.db /var/lib/sonarr/.config/NzbDrone/
   sudo install -m 0644 -o root -g root /var/backup/arr/prowlarr/*.db /var/lib/private/prowlarr/
   sudo install -m 0644 -o root -g root /var/backup/seerr/*.sqlite3 /var/lib/private/seerr/db/

   # PostgreSQL (Immich, Paperless-ngx, Pocket ID)
   for db in immich paperless pocket-id; do
     sudo -u postgres psql -c "DROP DATABASE IF EXISTS \"$db\" WITH (FORCE);"
   done
   zstdcat /mnt/data/backups/postgres/all.sql.zstd | sudo -u postgres psql -v ON_ERROR_STOP=0 postgres
   ```
5. **Reboot & verify:**
   ```bash
   sudo reboot
   # After reboot:
   systemctl --failed
   tailscale status
   sudo snapraid sync
   ```

---

### 12.6 Non-Destructive Restore Drill

Verifies Backblaze B2 backups, PostgreSQL dump integrity, Jellyfin SQLite integrity, and standalone password-manager credentials without touching live data.

```bash
# Run on younix:
DRILL=/tmp/restore-drill
sudo rm -rf "$DRILL"

# 1. File + PostgreSQL + Jellyfin restore from B2 via restic-offsite
sudo restic-offsite snapshots --latest 3
sudo restic-offsite restore latest --target "$DRILL" \
  --include /mnt/data/backups/postgres \
  --include /var/backup/jellyfin \
  --include /var/lib/jellyfin/config

# 2. Verify PostgreSQL dump integrity & confirm all 3 databases are present
zstd -t "$DRILL/mnt/data/backups/postgres/all.sql.zstd"
zstdcat "$DRILL/mnt/data/backups/postgres/all.sql.zstd" | grep -E '^CREATE DATABASE '

# 3. Verify Jellyfin SQLite databases & config files
ls -la "$DRILL/var/lib/jellyfin/config"
for db in "$DRILL"/var/backup/jellyfin/*.db; do
  echo "=== $(basename "$db") ==="
  sqlite3 "$db" "PRAGMA integrity_check;"
done

# 4. Clean up
sudo rm -rf "$DRILL"
```

Then run **[12.2 Standalone Restore](#122-standalone-restore-from-another-machine)** from your Mac (or a separate shell on `younix`) using the credentials from your password manager to verify you can still decrypt B2 backups without `younix`.

---

### 12.7 Routine Checks and Backup Reference

```bash
# Timers & manual runs
systemctl list-timers 'postgresqlBackup*' 'restic-backups-*'
sudo systemctl start postgresqlBackup
sudo systemctl start restic-backups-offsite && journalctl -u restic-backups-offsite -f

# Remote repo status & full pack verification (downloads all packs)
sudo restic-offsite snapshots
sudo restic-offsite stats
sudo restic-offsite check --read-data
```

- **Retention & checks (`modules/backups.nix`):** `7` daily / `4` weekly / `12` monthly / `3` yearly; nightly `check --with-cache --read-data-subset=500M`; aborts if `/mnt/data` is unmounted.
- **Rotating Backblaze B2 credentials:** Edit `restic.{repository,password,aws_access_key_id,aws_secret_access_key}` via `sops secrets/secrets.yaml` (bucket must use **Lifecycle: Keep only the last version of the file** and a bucket-scoped Read/Write Application Key), commit/push, and update your password manager copy.

| Backed Up                                                                                                                                  | Excluded (Declarative, Bulk, or Regenerable)                                           |
| :----------------------------------------------------------------------------------------------------------------------------------------- | :------------------------------------------------------------------------------------- |
| `/mnt/data/{photos,immich,documents,share}` (+ `/mnt/data/users` if enabled)                                                               | `/mnt/data/media` (bulk movies/TV/music)                                               |
| `/mnt/data/backups/postgres` (`all.sql.zstd` for Immich, Paperless, Pocket ID)                                                             | `/var/lib/immich/{thumbs,encoded-video}` & live `/var/lib/postgresql`                  |
| `/var/backup/{jellyfin,arr,seerr}` + `/var/lib/{jellyfin,radarr,sonarr,sabnzbd,paperless,pocket-id}` + `/var/lib/private/{prowlarr,seerr}` | Logs, transcodes, artwork caches (`MediaCover`, `metadata`), live `*.db*`/`*.sqlite3*` |
| `/var/lib/tailscale`, `/var/lib/caddy`                                                                                                     | NixOS config/packages (rebuilt from GitHub), macOS `.DS_Store` / `._*`                 |

---

## 13. System Metrics & Logs Dashboard (Beszel)

`modules/services/beszel.nix` runs a local **Beszel Hub** (`127.0.0.1:8090`) and **Beszel Agent** (`127.0.0.1:45876`)
behind Caddy at **`https://status.<domain>`** (Tailscale-only).

- **Metrics**: CPU, RAM/zram, load, network, temperatures, Intel QuickSync GPU (`intel_gpu_top`), NVMe root +
  `/mnt/data` / `/mnt/disk1..3` / `/mnt/parity1` capacity, and systemd service CPU/RAM/status.
- **Logs**: Click any systemd service inside the `younix` host view to inspect its `journald` logs directly in the UI.
- **HDD spindown safety**: Beszel polls S.M.A.R.T. every `1h` using `smartctl -n standby` and serves cached attributes
  while drives are spun down, so sleeping HDDs are not woken; `smartd -n standby,q` continues running scheduled
  Short/Long self-tests.

### One-Time First-Run Setup (in Browser)

1. Open `https://status.<domain>` over Tailscale and create the initial admin account using email
   **`admin@younix.local`** (matching `AUTO_LOGIN` in `modules/services/beszel.nix`) and any throwaway 10+ character
   password.
2. That's it — the `younix` system is provisioned declaratively via `/var/lib/beszel-hub/beszel_data/config.yml`
   (`SHARE_ALL_SYSTEMS=true`) and automatically paired with the local agent via `younix-beszel-agent-key.service`.
3. Reload or open a new tab: `AUTO_LOGIN` signs you in automatically with no login prompt.

### Quick Verification Commands

```bash
systemctl status beszel-hub younix-beszel-agent-key beszel-agent
journalctl -u beszel-hub -u younix-beszel-agent-key -u beszel-agent -n 40
sudo hdparm -C /dev/sd?   # confirm sleeping HDDs remain in standby
```

---

## 14. Front-Panel LED Legend (`younix-leds`)

`modules/leds.nix` controls the UGREEN DXP4800 Plus front-panel RGB LEDs (`led-ugreen` @ I2C `0x3a`) with standby-safe
drive polling (`hdparm -C` every 15 s, `smartctl -n standby -H` every 5 min, and `/proc/mounts` inspection every 10 s —
never waking sleeping HDDs):

| LED          | Color & Brightness | Pattern                | Meaning                                                                                              |
| :----------- | :----------------- | :--------------------- | :--------------------------------------------------------------------------------------------------- |
| **Power**    | White              | Steady                 | System healthy; all configured array mountpoints (`/mnt/data`, `/mnt/disk*`, `/mnt/parity*`) mounted |
| **Power**    | Amber              | Steady                 | Degraded/unmounted array — one or more configured array mountpoints are missing                      |
| **LAN**      | White              | Solid + blink on RX/TX | Active Ethernet link (`netdev` kernel trigger); off if no NIC has carrier                            |
| **Disk 1–4** | Off                | Off                    | Empty SATA bay                                                                                       |
| **Disk 1–4** | White              | Solid + blink on I/O   | Drive healthy and spun up (`active/idle`)                                                            |
| **Disk 1–4** | Dim Blue           | Steady                 | Drive healthy and spun down (`standby`/`sleeping`)                                                   |
| **Disk 1–4** | Red                | Solid (+ blink on I/O) | Drive offline or S.M.A.R.T. health failure (overrides standby)                                       |

### Quick Verification Commands

```bash
systemctl status younix-leds
journalctl -u younix-leds -n 30
sudo hdparm -C /dev/sd?   # verify sleeping drives stay in standby while bay LEDs show dim blue
```

---

## 15. System Health & Failure Notifications (`ntfy.sh`)

`modules/alerts.nix` sends push alerts via **`ntfy.sh`** whenever a critical background job, disk health check, or GitOps deployment fails:

- **`younix-notify`** — CLI helper reading `/run/secrets/rendered/ntfy.env` (`ntfy/url` and optional `ntfy/token` from `secrets/secrets.yaml`).
- **`younix-notify@.service`** — Reusable systemd `OnFailure=younix-notify@%n.service` template unit attaching the failed unit's exit status and last 25 journal lines. Wired to `snapraid-precheck`, `snapraid-sync`, `snapraid-scrub`, `postgresqlBackup`, `younix-postgres-hdd-sync`, `restic-backups-offsite`, `comin`, and `smartd`.
- **`smartd`** — Executes `younix-smartd-notify` via `-m root -M exec` on S.M.A.R.T. warnings/errors (`urgent` priority).
- **`comin`** — Runs `younix-comin-notify` via `postBuildCommand` and `postDeploymentCommand`: sends a `high` alert on build/deploy failures (`COMIN_STATUS=failed`), a `default` alert when a successful deployment requires a reboot (`/run/booted-system` vs `/run/current-system` kernel/initrd/modules/params mismatch), and a `low` info notification on normal successful deployments (`COMIN_PHASE=deploy`, `COMIN_STATUS=done`).

### Secrets Setup (in `secrets/secrets.yaml` on macOS)

```yaml
ntfy:
  url: https://ntfy.sh/<your-private-topic>
  token: ""   # Optional ntfy.sh access token (tk_...) if using an authenticated topic
```

### Verification & Manual Test Commands

```bash
# 1. Send a direct test notification
sudo younix-notify --title "younix test" --tags "white_check_mark" "Direct ntfy.sh test from younix"

# 2. Test the systemd OnFailure template unit
sudo systemctl start 'younix-notify@restic-backups-offsite.service'
journalctl -u 'younix-notify@*' -n 20

# 3. Verify smartd picked up the -M exec hook without errors
systemctl status smartd
journalctl -u smartd -n 20
```

---

## 16. Pocket ID OIDC Identity Provider (`auth.<domain>`)

`modules/services/pocket-id.nix` runs native **`services.pocket-id`** (`127.0.0.1:1411`) behind Caddy HTTPS at `https://auth.<domain>` (LAN + Tailscale) backed by the shared NVMe PostgreSQL instance (`pocket-id` database via `/run/postgresql` peer auth, signing keys encrypted in DB). `APP_URL` and `ENCRYPTION_KEY` are injected via `sops-nix` (`/run/secrets/rendered/pocket-id.env`).

### One-Time First-Run Bootstrap

1. Open `https://auth.<domain>/setup` from a device on LAN or Tailscale.
2. Create the initial admin account and register your primary passkey (e.g. iCloud Keychain on Mac/iPhone).
3. **Immediately register a second passkey** (e.g. password manager, secondary device, or hardware security key) under **My Account → Passkeys** so you cannot lock yourself out.
4. To onboard family members (before SMTP is configured in `T-032`), create their user under **Users** and generate a **one-time access link** for them to enroll their own passkeys.

### Verification Commands (on `younix`)

```bash
# Confirm service & PostgreSQL connectivity
systemctl status pocket-id
journalctl -u pocket-id -n 40

# Confirm server-to-server OIDC discovery works from younix itself
DOMAIN="$(sudo cat /run/secrets/caddy/domain)"
curl -fsS "https://auth.${DOMAIN}/.well-known/openid-configuration" | head -c 300; echo
```

---

## 17. External Uptime Monitoring (Healthchecks.io → `ntfy.sh`)

`modules/uptime.nix` runs a standby-safe local health check (`younix-healthcheck`) every 5 minutes via `younix-uptime.timer` and pings **Healthchecks.io**. Because Healthchecks.io lives outside `younix`, it alerts via `ntfy.sh` both when a local check fails (active `/fail` ping with diagnostic details) and when `younix` loses power, freezes, or loses internet (missed heartbeat).

What `younix-healthcheck` verifies (without waking sleeping HDDs):
- **Array mounts**: checks `/mnt/data` and all configured parity/data mounts via `/proc/self/mountinfo` (kernel memory only).
- **Core systemd services**: checks all enabled infrastructure and app units (`caddy`, `tailscaled`, `comin`, `postgresql`, `smartd`, `crowdsec`, `samba-smbd`, `pocket-id`, `jellyfin`, `immich-server`, `paperless-web`, `beszel-hub`, `beszel-agent`, `filebrowser-quantum`).
- **Caddy HTTPS + TLS**: probes `https://health.<domain>` via `127.0.0.1` to confirm Caddy is serving valid TLS.
- **Root NVMe usage**: fails if `/` reaches `90%` (never queries `/mnt/*` HDDs).

### One-Time Setup (Healthchecks.io + `sops-nix`)

1. Create a check in [Healthchecks.io](https://healthchecks.io/) named `younix` with **Period = 5 minutes** and **Grace Time = 5 minutes**.
2. Under **Integrations**, add **ntfy** pointing at your `ntfy.sh` topic (and optional access token) and attach it to the `younix` check.
3. Add the check's ping URL to `secrets/secrets.yaml` on macOS (`sops secrets/secrets.yaml`):

```yaml
healthchecks:
  ping_url: https://hc-ping.com/<your-check-uuid>
```

### Verification Commands (on `younix`)

```bash
# Run local health checks without pinging Healthchecks.io
sudo younix-healthcheck --dry-run

# Trigger a live check + heartbeat ping immediately
sudo systemctl start younix-uptime.service
journalctl -u younix-uptime -n 20

# Confirm timer schedule
systemctl list-timers younix-uptime.timer
```
