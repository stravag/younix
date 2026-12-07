# younix

GitOps-managed NixOS configuration for a **UGREEN NASync DXP4800 Plus**.

![younix](https://healthchecks.io/b/3/916247a4-633c-4b9d-898b-a4a9c5bdbd82.svg)

## Guides

- **[Bootstrap Guide](docs/bootstrap.md)** — One-time setup from scratch: installing NixOS onto the 1 TB NVMe SSD (leaving the factory 128 GB UGOS SSD untouched) and initializing the LUKS2 + MergerFS + SnapRAID HDD array.
- **[Operations & Recovery Runbook](docs/runbook.md)** — Day-to-day GitOps workflow, storage administration, LUKS keyfile recovery, and step-by-step drive failure & replacement procedures.
- **[Roadmap & Tasklist](TASKS.md)** — Implementation roadmap and task tracking.

## Quick Reference

```bash
# Connect from macOS
ssh ranil@younix.local

# Edit encrypted secrets (from macOS)
sops secrets/secrets.yaml

# Check or trigger GitOps deployment immediately
comin status
sudo comin fetch

# Quick storage check
findmnt -R /mnt
df -h /mnt/parity1 /mnt/disk1 /mnt/disk2 /mnt/disk3 /mnt/data
sudo snapraid status

# Remote access status (Tailscale)
tailscale status
tailscale ip -4

# Backups (PostgreSQL dumps & offsite restic)
systemctl list-timers 'postgresqlBackup*' 'restic-backups-*'
sudo restic-offsite snapshots
```

For risky changes, push to the `testing-younix` branch first (`comin` activates temporarily via `test`, so a reboot reverts to `main`). See the [Operations & Recovery Runbook](docs/runbook.md) for full details.
