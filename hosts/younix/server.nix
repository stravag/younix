# =============================================================================
# younix — Declarative Server Policy ("WHAT" this server exposes & serves)
#
# Implementation mechanics live under `modules/`. This file is the single
# auditable place to change:
#   1. Which subdomains are reachable from the public internet
#   2. Samba users and shared folders
#   3. Encrypted HDD array topology (LUKS2 + MergerFS + SnapRAID)
# =============================================================================
{ ... }:

{
  # ---------------------------------------------------------------------------
  # 1. Public Internet Exposure (Single Source of Truth)
  #
  # Adding or removing a subdomain here automatically updates:
  #   - Caddy public vs. LAN/Tailscale-only routing (`modules/access/proxy.nix`)
  #   - deSEC DDNS A records, including automatic deletion of removed records
  #     so they fall back to `*` Tailscale (`modules/access/ddns.nix`)
  #   - CrowdSec + iptables firewall bouncer (`modules/access/crowdsec.nix`)
  #
  # Safety gate: every entry must exist in `younix.access.routes` AND its
  # service module must explicitly declare `allowPublic = true` (evaluated at
  # build time, catching typos and unaudited services before deployment).
  # ---------------------------------------------------------------------------
  younix.access = {
    publicRoutes = [
      "auth"     # Pocket ID passkey OIDC (`modules/services/pocket-id.nix`)
      "jellyfin" # Jellyfin media server (`modules/services/jellyfin.nix`)
      "status"   # Beszel metrics & logs (`modules/services/beszel.nix` — OIDC-only, Break-Glass /_/ LAN+TS only)
      "photos"   # Immich photos & videos (`modules/services/immich.nix` — OIDC-only + CrowdSec whitelist)
      "docs"     # Paperless-ngx (`modules/services/paperless.nix` — OIDC-only, Break-Glass /admin & /api/token LAN+TS only)
    ];
  };

  # ---------------------------------------------------------------------------
  # 2. Samba Users & Shared Folders (`modules/samba.nix`)
  #
  # - Passwords are read from `secrets/secrets.yaml` (`samba_passwords.<user>`).
  # - Each share name doubles as its Unix group name (`2770` / `0660`).
  # - To add a family member:
  #     1. Add their NixOS account in `hosts/younix/configuration.nix`.
  #     2. Add `samba_passwords.<name>` via `sops secrets/secrets.yaml`.
  #     3. Add their entry under `younix.samba.users` below.
  # ---------------------------------------------------------------------------
  younix.samba = {
    users = {
      ranil = {
        shares = [ "media" "photos" "share" "inbox" ];
        personalShare = false;
      };
      # Example:
      # alice = {
      #   shares = [ "media" "photos" ];
      #   personalShare = true;
      # };
    };

    shares = {
      media = {
        path = "/mnt/data/media";
        comment = "Movies, TV, and music";
      };
      photos = {
        path = "/mnt/data/photos";
        comment = "Photo library";
      };
      share = {
        path = "/mnt/data/share";
        comment = "Arbitrary stuff";
      };
      inbox = {
        path = "/var/lib/paperless-inbox/consume";
        comment = "Paperless-ngx document inbox";
      };
    };
  };

  # ---------------------------------------------------------------------------
  # 3. Encrypted HDD Storage Array (`modules/storage.nix`)
  #
  # - LUKS2 keyfile at `/etc/keys/hdd.key` (keep an offline backup in a password manager).
  # - To expand further, prepare `LUKS-DATA4`/`DATA4` and append to `dataDisks`.
  # ---------------------------------------------------------------------------
  younix.storage = {
    keyFile = "/etc/keys/hdd.key";
    maxDeletedFiles = 100;
    spindownSeconds = 1800;

    parityDisks = [
      {
        mapper = "crypt_parity1";
        partLabel = "LUKS-PARITY1";
        mountPoint = "/mnt/parity1";
        parityFile = "/mnt/parity1/snapraid.parity";
      }
    ];

    dataDisks = [
      {
        name = "d1";
        mapper = "crypt_data1";
        partLabel = "LUKS-DATA1";
        mountPoint = "/mnt/disk1";
      }
      {
        name = "d2";
        mapper = "crypt_data2";
        partLabel = "LUKS-DATA2";
        mountPoint = "/mnt/disk2";
      }
      {
        name = "d3";
        mapper = "crypt_data3";
        partLabel = "LUKS-DATA3";
        mountPoint = "/mnt/disk3";
      }
    ];
  };
}
