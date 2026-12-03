{ pkgs, ... }:

let
  # Double-press power button handler for the UGREEN DXP4800 Plus:
  # - The board's ACPI Power Button emits an instantaneous KEY_POWER pulse
  #   (~11 us press+release), so hold duration cannot be measured in Linux.
  # - Instead, require two presses within 3 seconds to trigger a graceful
  #   `systemctl poweroff`, with audible feedback via the onboard PC speaker
  #   (`pcspkr`): short beep on 1st press (armed), long beep on 2nd press.
  powerButtonScript = pkgs.writeScript "younix-power-button" ''
    #!${pkgs.python3}/bin/python3
    import glob
    import os
    import select
    import signal
    import struct
    import subprocess
    import sys
    import time

    # Linux input_event on 64-bit platforms: struct timeval (2x long) + type + code + value
    INPUT_EVENT_FMT = "llHHi"
    INPUT_EVENT_SIZE = struct.calcsize(INPUT_EVENT_FMT)

    EV_KEY = 0x01
    KEY_POWER = 116

    EV_SND = 0x12
    SND_TONE = 0x02

    CONFIRM_WINDOW_S = 3.0
    DEBOUNCE_S = 0.25

    SHORT_BEEP_HZ = 1000
    SHORT_BEEP_S = 0.12
    LONG_BEEP_HZ = 800
    LONG_BEEP_S = 0.75

    SYSTEMCTL = "${pkgs.systemd}/bin/systemctl"

    running = True


    def handle_signal(signum, _frame):
        global running
        print(f"Received signal {signum}, stopping power button handler.", flush=True)
        running = False


    def read_text(path):
        with open(path, "r", encoding="utf-8") as f:
            return f.read().strip()


    def find_input_devices(target_name):
        matches = []
        for name_file in sorted(glob.glob("/sys/class/input/event*/device/name")):
            try:
                if read_text(name_file).lower() == target_name.lower():
                    event_name = os.path.basename(os.path.dirname(os.path.dirname(name_file)))
                    dev_path = f"/dev/input/{event_name}"
                    if os.path.exists(dev_path):
                        matches.append(dev_path)
            except OSError:
                pass
        return matches


    def find_speaker_device():
        by_path = "/dev/input/by-path/platform-pcspkr-event-spkr"
        if os.path.exists(by_path):
            return by_path
        matches = find_input_devices("PC Speaker")
        return matches[0] if matches else None


    def beep(freq_hz, duration_s):
        spkr = find_speaker_device()
        if not spkr:
            print("Warning: PC Speaker device not found; skipping beep.", flush=True)
            return

        fd = None
        try:
            fd = os.open(spkr, os.O_WRONLY)
            os.write(fd, struct.pack(INPUT_EVENT_FMT, 0, 0, EV_SND, SND_TONE, freq_hz))
            time.sleep(duration_s)
        except OSError as exc:
            print(f"Warning: failed to beep on {spkr}: {exc}", flush=True)
        finally:
            if fd is not None:
                try:
                    os.write(fd, struct.pack(INPUT_EVENT_FMT, 0, 0, EV_SND, SND_TONE, 0))
                except OSError:
                    pass
                try:
                    os.close(fd)
                except OSError:
                    pass


    def open_power_buttons():
        # Wait briefly at boot for input devices to settle
        for _ in range(20):
            paths = find_input_devices("Power Button")
            if paths:
                break
            time.sleep(0.5)
        else:
            print("ERROR: No 'Power Button' input devices found under /dev/input/.", flush=True)
            sys.exit(1)

        fds = {}
        for path in paths:
            try:
                fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
                fds[fd] = path
                print(f"Watching {path} (Power Button)", flush=True)
            except OSError as exc:
                print(f"Warning: could not open {path}: {exc}", flush=True)

        if not fds:
            print("ERROR: Failed to open any 'Power Button' input devices.", flush=True)
            sys.exit(1)
        return fds


    def main():
        signal.signal(signal.SIGTERM, handle_signal)
        signal.signal(signal.SIGINT, handle_signal)

        fds = open_power_buttons()
        armed_at = None

        try:
            while running:
                timeout = 0.5 if armed_at is not None else 1.0
                try:
                    ready, _, _ = select.select(list(fds.keys()), [], [], timeout)
                except InterruptedError:
                    continue

                now = time.monotonic()
                if armed_at is not None and (now - armed_at) > CONFIRM_WINDOW_S:
                    print("Power button confirmation window expired — disarmed.", flush=True)
                    armed_at = None

                for fd in ready:
                    while True:
                        try:
                            data = os.read(fd, INPUT_EVENT_SIZE)
                        except BlockingIOError:
                            break
                        except OSError as exc:
                            print(f"Warning: read error on {fds[fd]}: {exc}", flush=True)
                            break

                        if len(data) < INPUT_EVENT_SIZE:
                            break

                        _sec, _usec, ev_type, code, value = struct.unpack(INPUT_EVENT_FMT, data)
                        if ev_type != EV_KEY or code != KEY_POWER or value != 1:
                            continue

                        press_time = time.monotonic()

                        if armed_at is not None:
                            elapsed = press_time - armed_at
                            if elapsed < DEBOUNCE_S:
                                continue
                            if elapsed <= CONFIRM_WINDOW_S:
                                print(
                                    f"Power button confirmed on {fds[fd]} ({elapsed:.2f}s) — initiating graceful poweroff.",
                                    flush=True,
                                )
                                armed_at = None
                                beep(LONG_BEEP_HZ, LONG_BEEP_S)
                                subprocess.run([SYSTEMCTL, "poweroff"], check=False)
                                return

                        armed_at = press_time
                        print(
                            f"Power button pressed on {fds[fd]} — press again within {CONFIRM_WINDOW_S:.0f}s to power off.",
                            flush=True,
                        )
                        beep(SHORT_BEEP_HZ, SHORT_BEEP_S)
        finally:
            for fd in fds:
                try:
                    os.close(fd)
                except OSError:
                    pass


    if __name__ == "__main__":
        main()
  '';
in
{
  # Idle power optimization for the UGREEN DXP4800 Plus (Intel Pentium Gold 8505).
  # Complements modules/thermals.nix (`powersave` governor + `thermald`) and
  # modules/storage.nix (`hd-idle` 30-min HDD spindown).

  # Request the conservative `powersave` PCIe ASPM policy (L0s/L1) so capable
  # links enter low-power states and unlock Package C2-C8+ once Native/PCIe ASPM
  # is enabled in the UGREEN BIOS.
  boot.kernelParams = [
    "pcie_aspm.policy=powersave"
  ];

  # Prevent accidental single-press shutdowns; handled by younix-power-button below
  services.logind.settings.Login = {
    HandlePowerKey = "ignore";
    HandlePowerKeyLongPress = "ignore";
  };

  systemd.services.younix-power-button = {
    description = "UGREEN DXP4800 Plus double-press power button handler with buzzer feedback";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-modules-load.service" ];
    serviceConfig = {
      # NixOS bundles `kmod-blacklist-ubuntu` (`blacklist pcspkr`), which causes
      # `systemd-modules-load` to skip `pcspkr` at boot. Calling `modprobe pcspkr`
      # explicitly bypasses the blacklist and also works on live `comin` switches.
      ExecStartPre = "-${pkgs.kmod}/bin/modprobe pcspkr";
      ExecStart = "${powerButtonScript}";
      Restart = "on-failure";
      RestartSec = "5s";
    };
  };

  # Enable PCI and USB runtime power management for idle controllers, while:
  # - Keeping SATA/AHCI controllers (PCI class 0x0106*) at `on`, since resuming
  #   the ASM1164 controller from PCI D3 resets SATA links and spins up sleeping
  #   HDDs without block I/O (leaving hd-idle thinking they are still in standby).
  # - Excluding USB HID devices so a recovery keyboard never sleeps.
  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="pci", ATTR{class}!="0x0106*", TEST=="power/control", ATTR{power/control}="auto"
    ACTION=="add|change", SUBSYSTEM=="pci", ATTR{class}=="0x0106*", TEST=="power/control", ATTR{power/control}="on"
    ACTION=="add", SUBSYSTEM=="usb", TEST=="power/control", ATTR{bDeviceClass}!="03", ATTR{power/control}="auto"
  '';

  # Bias Intel HWP (intel_pstate) from `balance_performance` to `balance_power`
  # so background tasks stay at lower voltages/clocks while still scaling under load.
  systemd.tmpfiles.rules = [
    "w /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference - - - - balance_power"
  ];

  # Useful for inspecting NIC link speeds, EEE, and Wake-on-LAN state
  environment.systemPackages = [
    pkgs.ethtool
  ];
}
