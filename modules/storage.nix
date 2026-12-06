{ config, lib, pkgs, ... }:

let
  cfg = config.younix.storage;
  hddKeyFile = cfg.keyFile;
  dataDisks = cfg.dataDisks;
  parityDisks = cfg.parityDisks;
  maxDeletedFiles = cfg.maxDeletedFiles;
  hddSpindownSeconds = cfg.spindownSeconds;

  allDisks = parityDisks ++ dataDisks;
  allMountPoints = map (d: d.mountPoint) allDisks;
  dataMountPoints = map (d: d.mountPoint) dataDisks;

  younixPerms = pkgs.writeScriptBin "younix-perms" ''
    #!${pkgs.python3}/bin/python3
    import json
    import os
    import stat
    import subprocess
    import sys

    DATA_MOUNTS = ${builtins.toJSON dataMountPoints}
    VALID_ROOTS = ["/mnt/data"] + DATA_MOUNTS
    MANIFEST = "/var/lib/snapraid/permissions.jsonl.zst"
    ZSTD = "${pkgs.zstd}/bin/zstd"
    SKIP_TOP = {"lost+found"}
    SKIP_REL = {"media/downloads"}


    def should_skip(rel: str) -> bool:
        base = os.path.basename(rel)
        if base.startswith(".snapraid.content"):
            return True
        if rel in SKIP_TOP or rel in SKIP_REL:
            return True
        return False


    def cmd_save() -> None:
        missing = [mp for mp in DATA_MOUNTS if not os.path.ismount(mp)]
        if missing:
            print(f"ERROR: data disk(s) not mounted: {', '.join(missing)}", file=sys.stderr)
            sys.exit(1)

        os.makedirs(os.path.dirname(MANIFEST), exist_ok=True)
        tmp = MANIFEST + ".tmp"
        seen: dict[str, tuple[int, int, int]] = {}

        for mp in DATA_MOUNTS:
            for dirpath, dirnames, filenames in os.walk(mp, followlinks=False):
                rel_dir = os.path.relpath(dirpath, mp)
                if rel_dir != ".":
                    if should_skip(rel_dir):
                        dirnames[:] = []
                        continue
                    try:
                        st = os.lstat(dirpath)
                        if not stat.S_ISLNK(st.st_mode):
                            seen[rel_dir] = (st.st_uid, st.st_gid, stat.S_IMODE(st.st_mode))
                    except OSError:
                        pass

                dirnames[:] = [
                    d for d in dirnames
                    if not should_skip(d if rel_dir == "." else f"{rel_dir}/{d}")
                ]

                for name in filenames:
                    rel = name if rel_dir == "." else f"{rel_dir}/{name}"
                    if should_skip(rel):
                        continue
                    full = os.path.join(dirpath, name)
                    try:
                        st = os.lstat(full)
                        if not stat.S_ISLNK(st.st_mode):
                            seen[rel] = (st.st_uid, st.st_gid, stat.S_IMODE(st.st_mode))
                    except OSError:
                        pass

        proc = subprocess.Popen(
            [ZSTD, "-q", "-f", "-T1", "-o", tmp],
            stdin=subprocess.PIPE,
            text=True,
        )
        assert proc.stdin is not None
        for rel in sorted(seen):
            uid, gid, mode = seen[rel]
            proc.stdin.write(json.dumps([rel, uid, gid, mode]) + "\n")
        proc.stdin.close()
        if proc.wait() != 0:
            if os.path.exists(tmp):
                os.unlink(tmp)
            print("ERROR: zstd compression failed.", file=sys.stderr)
            sys.exit(1)

        os.chmod(tmp, 0o600)
        os.replace(tmp, MANIFEST)
        size_kib = os.path.getsize(MANIFEST) // 1024
        print(f"Saved permissions for {len(seen)} items to {MANIFEST} ({size_kib} KiB).")


    def resolve_target(target: str) -> tuple[str, str]:
        norm = os.path.normpath(target)
        for root in VALID_ROOTS:
            if norm == root:
                return root, "."
            if norm.startswith(root + "/"):
                return root, os.path.relpath(norm, root)
        print(
            f"ERROR: target must be under one of: {', '.join(VALID_ROOTS)}",
            file=sys.stderr,
        )
        sys.exit(1)


    def cmd_restore(target: str) -> None:
        if not os.path.isfile(MANIFEST):
            print(f"ERROR: manifest not found at {MANIFEST}. Run 'sudo younix-perms save' first.", file=sys.stderr)
            sys.exit(1)

        root, rel_target = resolve_target(target)
        prefix = "" if rel_target == "." else rel_target + "/"

        proc = subprocess.Popen(
            [ZSTD, "-dcq", MANIFEST],
            stdout=subprocess.PIPE,
            text=True,
        )
        assert proc.stdout is not None

        fixed = 0
        matched = 0
        for line in proc.stdout:
            rel, uid, gid, mode = json.loads(line)
            if rel_target != "." and rel != rel_target and not rel.startswith(prefix):
                continue

            full = os.path.join(root, rel)
            try:
                st = os.lstat(full)
            except FileNotFoundError:
                continue
            if stat.S_ISLNK(st.st_mode):
                continue

            cur_mode = stat.S_IMODE(st.st_mode)
            changed = False
            if st.st_uid != uid or st.st_gid != gid:
                os.chown(full, uid, gid)
                changed = True
                # chown clears setuid/setgid bits on Linux; re-read mode before comparing
                cur_mode = stat.S_IMODE(os.lstat(full).st_mode)
            if cur_mode != mode:
                os.chmod(full, mode)
                changed = True

            if changed:
                fixed += 1
            else:
                matched += 1

        if proc.wait() != 0:
            print("ERROR: failed reading permissions manifest.", file=sys.stderr)
            sys.exit(1)

        print(f"Restored uid/gid/mode on {fixed} item(s) under {target} ({matched} already matched).")


    if len(sys.argv) < 2 or sys.argv[1] not in ("save", "restore"):
        print("Usage: younix-perms save | restore [PATH]", file=sys.stderr)
        sys.exit(2)

    if sys.argv[1] == "save":
        cmd_save()
    else:
        cmd_restore(sys.argv[2] if len(sys.argv) > 2 else "/mnt/data")
  '';

  # Resolve each array disk's stable PARTLABEL to its parent whole-disk name (e.g. sda)
  # and exec hd-idle targeting only those HDDs (`-i 0` leaves NVMe SSDs and USB drives untouched).
  hdIdleStartScript = pkgs.writeShellScript "younix-hd-idle" ''
    set -euo pipefail

    args=(-i 0)
    seen=" "
    found=0

    for partlabel in ${lib.concatMapStringsSep " " (d: lib.escapeShellArg d.partLabel) allDisks}; do
      part="/dev/disk/by-partlabel/$partlabel"
      if [ ! -e "$part" ]; then
        echo "Warning: $part not present; skipping."
        continue
      fi

      disk="$(${pkgs.util-linux}/bin/lsblk -ndo pkname "$part")"
      if [ -z "$disk" ]; then
        echo "Warning: could not resolve parent disk for $part; skipping."
        continue
      fi

      case "$seen" in
        *" $disk "*) continue ;;
      esac
      seen="$seen$disk "

      echo "Managing spindown for /dev/$disk ($partlabel): ${toString hddSpindownSeconds}s (ATA)"
      args+=(-a "$disk" -i ${toString hddSpindownSeconds} -c ata)
      found=1
    done

    if [ "$found" -eq 0 ]; then
      echo "No array HDDs detected; exiting."
      exit 0
    fi

    exec ${pkgs.hd-idle}/bin/hd-idle "''${args[@]}"
  '';

  mkCrypttabLine = disk:
    "${disk.mapper} /dev/disk/by-partlabel/${disk.partLabel} ${hddKeyFile} luks,nofail";

  mkExt4Mount = disk: {
    device = "/dev/mapper/${disk.mapper}";
    fsType = "ext4";
    options = [
      "defaults"
      "noatime"
      "nofail"
      "x-systemd.device-timeout=30s"
    ];
  };

  snapraidPrecheckScript = pkgs.writeScript "younix-snapraid-precheck" ''
    #!${pkgs.python3}/bin/python3
    import os
    import re
    import subprocess
    import sys

    MOUNTPOINTS = ${builtins.toJSON allMountPoints}
    CONTENT_FILE = "/var/lib/snapraid/snapraid.content"
    MAX_DELETED = ${toString maxDeletedFiles}
    SNAPRAID = "${pkgs.snapraid}/bin/snapraid"

    missing = [mp for mp in MOUNTPOINTS if not os.path.ismount(mp)]
    if missing:
        print(f"ERROR: SnapRAID disk mountpoint(s) not mounted: {', '.join(missing)}", flush=True)
        print("Aborting automated sync to protect parity.", flush=True)
        sys.exit(1)

    if not os.path.isfile(CONTENT_FILE):
        print(
            f"No existing SnapRAID content file at {CONTENT_FILE}; "
            "skipping delete-threshold check (initial sync).",
            flush=True,
        )
        sys.exit(0)

    proc = subprocess.run(
        [SNAPRAID, "diff"],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        check=False,
    )

    # snapraid diff exit codes: 0 = no differences, 2 = differences found, 1 = error
    if proc.returncode not in (0, 2):
        print(proc.stdout, flush=True)
        print(f"ERROR: snapraid diff failed with exit code {proc.returncode}.", flush=True)
        sys.exit(1)

    summary_lines = [
        line
        for line in proc.stdout.splitlines()
        if re.match(r"^\s*\d+\s+(equal|added|removed|updated|moved|copied|restored)\s*$", line)
    ]
    for line in summary_lines:
        print(line, flush=True)

    match = re.search(r"^\s*(\d+)\s+removed\s*$", proc.stdout, re.MULTILINE)
    removed = int(match.group(1)) if match else 0

    if removed > MAX_DELETED:
        print(
            f"ERROR: {removed} files removed since last sync (threshold: {MAX_DELETED}). "
            "Aborting automated sync to protect parity.",
            flush=True,
        )
        print(
            "Inspect changes with 'sudo snapraid diff'; if intentional, run 'sudo snapraid sync' manually.",
            flush=True,
        )
        sys.exit(1)

    print(f"Pre-sync check passed (removed={removed} <= {MAX_DELETED}).", flush=True)
  '';
in
{
  options.younix.storage = {
    keyFile = lib.mkOption {
      type = lib.types.str;
      default = "/etc/keys/hdd.key";
      description = "Path to the LUKS2 keyfile on the NVMe for unattended Stage 2 HDD unlock.";
    };

    maxDeletedFiles = lib.mkOption {
      type = lib.types.int;
      default = 100;
      description = "Abort automated nightly SnapRAID sync if more than this many files were deleted.";
    };

    spindownSeconds = lib.mkOption {
      type = lib.types.int;
      default = 1800;
      description = "Idle seconds before hd-idle puts array HDDs into ATA standby.";
    };

    dataDisks = lib.mkOption {
      type = lib.types.listOf (lib.types.submodule {
        options = {
          name = lib.mkOption { type = lib.types.str; description = "SnapRAID data disk name (e.g. d1)."; };
          mapper = lib.mkOption { type = lib.types.str; description = "LUKS dm-crypt mapper name (e.g. crypt_data1)."; };
          partLabel = lib.mkOption { type = lib.types.str; description = "GPT PARTLABEL (e.g. LUKS-DATA1)."; };
          mountPoint = lib.mkOption { type = lib.types.str; description = "Mount point (e.g. /mnt/disk1)."; };
        };
      });
      default = [ ];
      description = "Data drives pooled under /mnt/data via MergerFS and protected by SnapRAID.";
    };

    parityDisks = lib.mkOption {
      type = lib.types.listOf (lib.types.submodule {
        options = {
          mapper = lib.mkOption { type = lib.types.str; description = "LUKS dm-crypt mapper name (e.g. crypt_parity1)."; };
          partLabel = lib.mkOption { type = lib.types.str; description = "GPT PARTLABEL (e.g. LUKS-PARITY1)."; };
          mountPoint = lib.mkOption { type = lib.types.str; description = "Mount point (e.g. /mnt/parity1)."; };
          parityFile = lib.mkOption { type = lib.types.str; description = "SnapRAID parity file path."; };
        };
      });
      default = [ ];
      description = "Parity drive(s) for SnapRAID (excluded from MergerFS pool).";
    };
  };

  config = {
  # LUKS2, MergerFS & SnapRAID packages + FUSE support
  programs.fuse.userAllowOther = true;
  system.fsPackages = [ pkgs.mergerfs ];

  environment.systemPackages = with pkgs; [
    cryptsetup
    hd-idle
    hdparm
    mergerfs
    mergerfs-tools
    snapraid
    parted
    younixPerms
  ];

  # Unlock LUKS2 HDDs in Stage 2 via systemd-cryptsetup-generator.
  # `nofail` ensures a missing or failed HDD never blocks boot or SSH access.
  environment.etc.crypttab = {
    mode = "0600";
    text = lib.concatMapStringsSep "\n" mkCrypttabLine allDisks + "\n";
  };

  # Underlying ext4 mounts (/mnt/parity1, /mnt/disk1, ...) + MergerFS pool (/mnt/data)
  fileSystems =
    lib.listToAttrs (
      map (d: lib.nameValuePair d.mountPoint (mkExt4Mount d)) allDisks
    )
    // {
      "/mnt/data" = {
        device = lib.concatMapStringsSep ":" (d: d.mountPoint) dataDisks;
        fsType = "fuse.mergerfs";
        depends = map (d: d.mountPoint) dataDisks;
        options = [
          "defaults"
          "allow_other"
          "nofail"
          "cache.files=partial"
          "dropcacheonclose=true"
          "category.create=mfs"
          "minfreespace=50G"
          "moveonenospc=true"
          "func.getattr=newest"
          "ignorepponrename=true"
          "fsname=younix-data"
        ];
      };
    };

  # Ensure NVMe directory for primary SnapRAID content file exists
  systemd.tmpfiles.rules = [
    "d /var/lib/snapraid 0750 root root -"
  ];

  # Scheduled SnapRAID parity sync (nightly) and bit-rot scrub (weekly)
  services.snapraid = {
    enable = true;

    dataDisks = lib.listToAttrs (
      map (d: lib.nameValuePair d.name d.mountPoint) dataDisks
    );

    parityFiles = map (p: p.parityFile) parityDisks;

    # Keep >= (parity count + 1) copies across separate physical drives:
    # 1 TB NVMe + each data HDD.
    contentFiles =
      [ "/var/lib/snapraid/snapraid.content" ]
      ++ map (d: "${d.mountPoint}/.snapraid.content") dataDisks;

    exclude = [
      "*.unrecoverable"
      "/tmp/"
      "/lost+found/"
      "/.snapraid.content*"
      "*.!sync"
      ".DS_Store"
      "._*"
      ".AppleDouble"
      ".Spotlight-V100"
      ".TemporaryItems"
      ".Trashes"
      "/timemachine/"
      "/media/downloads/"
    ];

    touchBeforeSync = true;

    # Save progress every 500 GB during large syncs (e.g. initial NAS migration)
    extraConfig = ''
      autosave 500
    '';

    sync.interval = "04:00";

    scrub = {
      interval = "Sun *-*-* 05:30:00";
      plan = 8;
      olderThan = 10;
    };
  };

  # Guard automated SnapRAID syncs against unmounted drives or accidental mass deletion
  systemd.services.snapraid-precheck = {
    description = "SnapRAID pre-sync mount and deletion-threshold check";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${snapraidPrecheckScript}";
    };
  };

  systemd.services.snapraid-sync = {
    requires = [ "snapraid-precheck.service" ];
    after = [ "snapraid-precheck.service" ];
  };

  # Snapshot exact per-file uid/gid/mode across all data disks right after nightly
  # snapraid-sync (while HDDs are already awake) so `sudo younix-perms restore <path>`
  # can restore original ownership & permissions after any `snapraid fix`.
  systemd.services.younix-perms-save = {
    description = "Snapshot array file ownership and permissions for SnapRAID recovery";
    after = [ "snapraid-sync.service" ];
    wantedBy = [ "snapraid-sync.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${younixPerms}/bin/younix-perms save";
    };
  };

  systemd.services.snapraid-scrub = {
    after = [ "snapraid-sync.service" ];
  };

  # Proactive S.M.A.R.T. monitoring for SATA HDDs and NVMe SSDs.
  # - `-a`: monitor default SMART health, error logs, and attributes
  # - `-o on -S on`: enable automatic offline testing & attribute autosave (ATA/SATA; ignored on NVMe)
  # - `-n standby,q`: skip routine 30-min checks while HDDs are spun down (quietly, no log spam)
  # - `-s (...)`: weekly Short self-test (Sat 04:xx) & monthly Long self-test (1st of month 04:xx),
  #   aligned with the nightly 04:00 SnapRAID sync window while HDDs are already awake.
  services.smartd = {
    enable = true;
    autodetect = true;
    defaults.autodetected =
      "-a -o on -S on -n standby,q -s (S/../../6/04|L/../01/./04)"
      + lib.optionalString (config.younix.alerts.enable or false) " ${config.younix.alerts.smartdFlags}";
  };

  # Spin down idle array HDDs after inactivity for quieter acoustics & lower idle power.
  systemd.services.hd-idle = {
    description = "Spin down idle array HDDs after ${toString (hddSpindownSeconds / 60)} minutes";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" ];
    serviceConfig = {
      Type = "simple";
      ExecStart = "${hdIdleStartScript}";
      Restart = "on-failure";
      RestartSec = "10s";
    };
  };
  };
}
