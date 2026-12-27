# Raspberry Pi support

t3os-pi supports every **64-bit Raspberry Pi** using one unified `arm64` setup.

## Choose your install method

You (or your agent) can install t3os-pi in **two completely separate ways** — pick the one that fits where you are running commands:

| | **Method 1: Flash an SD card / SSD from a host computer** | **Method 2: Install directly on the Raspberry Pi at reboot** |
|---|---|---|
| **Where you run commands** | On your **Mac or Linux computer** (with the Pi's SD card, USB SSD, NVMe adapter, or CM4/CM5 eMMC plugged in) | Directly **on the Raspberry Pi itself** (over SSH or local keyboard/screen) |
| **Does it erase the SD card?** | **Yes** — writes a fresh Ubuntu 26.04.1 arm64 image to the entire card/SSD | **No** — stages onto your existing 64-bit OS (Ubuntu 26.04/24.04 arm64 or Raspberry Pi OS 64-bit) |
| **When it installs** | Plug the flashed card/SSD into the Pi and power on → installs on first boot | Staged safely without breaking SSH → installs automatically on `sudo reboot` |
| **Scripts used** | `stick/build-pi.sh` then `stick/flash.sh <disk>` | `sudo stick/pi-install.sh` (add `--reboot` to reboot right away) |
| **Needs `mtools`?** | Yes (`brew install mtools` / `apt install mtools`) | No |

*(Tip: you can also run Method 1 **from a Raspberry Pi** to build and flash a second SD card or USB SSD for another Pi.)*

## Supported models

| Family | Models | RAM | Agent screen (`T3OS_DESKTOP=auto`) | Recommended boot media |
|---|---|---|---|---|
| **Pi 5** | Pi 5, Pi 500, Pi 500+, Compute Module 5 (CM5) | 2–16 GB | Enabled (full Chrome + Xvnc) | NVMe HAT, USB SSD, CM5 eMMC, or A2 microSD |
| **Pi 4** | Pi 4 Model B (2/4/8 GB), Pi 400, CM4, CM4S | 2–8 GB | Enabled (full Chrome + Xvnc) | USB SSD, CM4 eMMC, or A2 microSD |
| **Pi 4 (1 GB)** | Pi 4 Model B (1 GB) | 1 GB | Headless CLI by default (`T3OS_DESKTOP=1` to enable) | A2 microSD or USB SSD |
| **Pi 3** | Pi 3B, Pi 3B+, Pi 3A+ | 512 MB–1 GB | Headless CLI by default (`T3OS_DESKTOP=1` to enable) | A2 microSD or USB drive |
| **Zero 2** | Pi Zero 2 W | 512 MB | Headless CLI by default (`T3OS_DESKTOP=1` to enable) | A2 microSD |
| **Pi 2 (64-bit)** | Pi 2 Model B v1.2 (BCM2837) | 1 GB | Headless CLI by default | A2 microSD |

**Not supported:** 32-bit-only legacy boards (Raspberry Pi 1, Pi Zero / Zero W, Pi 2B v1.1).
Modern agent runtimes (Claude Code, Codex, Antigravity, Bun, T3 Code) require 64-bit `arm64`.

## Method 1: Prepare & flash an SD card / SSD on a host computer

> **Run these commands on your host Mac or Linux computer** (not on the Pi, unless you are flashing a separate card/SSD for another Pi).
> **This erases the target SD card / USB SSD / NVMe / eMMC** and writes a fresh Ubuntu 26.04.1 `arm64+raspi` image.

No root privileges are needed to build the image (only `stick/flash.sh` asks for `sudo` to write the disk).

### 1. Install `mtools` (on your host computer)

- **macOS:** `brew install mtools`
- **Ubuntu / Debian:** `sudo apt install curl mtools`
- **Fedora:** `sudo dnf install mtools`
- **Arch:** `sudo pacman -S mtools`

### 2. Write settings (`~/.config/t3os/build.env` on your host computer)

```sh
# Run on your host Mac/Linux computer:
mkdir -p ~/.config/t3os/secrets && chmod -R go= ~/.config/t3os
cat > ~/.config/t3os/build.env <<'EOF'
T3OS_TARGET=pi
SSH_KEYS_FILE=~/.ssh/id_ed25519.pub
T3OS_HOSTNAME=pi-1
WIFI_SSID="Home Network"
WIFI_PASS_FILE=~/.config/t3os/secrets/wifi
WIFI_COUNTRY=US
EOF
```

- `WIFI_COUNTRY` (2-letter ISO code such as `US`, `GB`, `DE`) unlocks 5 GHz Wi-Fi channels
  on Raspberry Pi.
- `T3OS_DESKTOP`: `auto` (default: enabled on >= 2 GB RAM, headless on 512 MB / 1 GB Pis),
  `1` (always install Xvnc + Chrome), or `0` (headless CLI agents only).
- `PI_PCIE_GEN3=1`: enable PCIe Gen 3 on Pi 5 / CM5 NVMe HATs (Gen 2 is enabled by default).
- `PI_ENABLE_UART=1`: enable hardware serial UART in `config.txt`.

### 3. Build and flash the SD card / SSD (on your host computer)

```sh
# Run on your host Mac/Linux computer:
T3OS_CONFIG=~/.config/t3os/build.env stick/build-pi.sh
```

This downloads `ubuntu-26.04.1-preinstalled-server-arm64+raspi.img.xz` (about 1.4 GB,
SHA-256 verified), injects cloud-init (`user-data`, `meta-data`, `network-config`) and the
t3os payload directly into the FAT32 `system-boot` partition, enables the hardware watchdog
(`dtparam=watchdog=on`) and Pi 5 PCIe (`dtparam=pciex1`), and writes
`stick/.cache/t3os-pi-<version>-<commit>.img`.

Plug in your microSD card (16 GB+ recommended, 8 GB minimum), USB SSD, NVMe adapter, or
CM4/CM5 eMMC (mounted over USB via `rpiboot`), then flash it from your host computer:

```sh
# Run on your host Mac/Linux computer (erases the target disk):
stick/flash.sh disk4       # macOS (USB drive or built-in SD card slot)
stick/flash.sh sdb         # Linux USB drive / USB SD reader / USB SSD
stick/flash.sh mmcblk0     # Linux built-in SD card slot
```

### 4. Boot the Raspberry Pi

Insert the flashed card or SSD into the Raspberry Pi and power it on. On first boot:
1. Cloud-init expands the root filesystem to fill the entire card/SSD and runs `pi-late.sh`.
2. `pi-late.sh` installs t3os, moves secrets from the FAT32 boot partition into `0600` files
   on the Linux root filesystem (scrubbing the FAT32 copy), and starts `t3os-firstboot`.
3. `t3os-firstboot` configures compressed **zram** + an adaptive swapfile, installs packages,
   arm64 dev tools, agents (Claude Code, Codex, Antigravity, OpenCode, T3 Code), and (on >= 2 GB RAM) the
   agent screen + native arm64 Google Chrome, then reboots once into ready state.

Follow progress from your host computer:

```sh
# Run on your host Mac/Linux computer:
stick/wait.sh <user> <build-id> pi-1
```

## Method 2: Install directly on the Raspberry Pi itself (installs at reboot)

> **Run these commands directly on the Raspberry Pi** (over SSH or local terminal).
> **No SD card removal and no flashing required.** Your Pi must already be running a **64-bit OS**
> (Ubuntu 26.04/24.04 arm64 or Raspberry Pi OS 64-bit / Debian arm64).

```sh
# Run directly on the Raspberry Pi:

# 1. Preview detected Pi model, RAM, user, SSH keys, and plan (changes nothing):
stick/pi-install.sh --dry-run

# 2. Stage t3os onto this Pi (active SSH session stays up; installs on next reboot):
sudo stick/pi-install.sh

# 3. Reboot when ready to run the automated first-boot install:
sudo reboot

# Or combine steps 2 & 3 with custom settings:
sudo T3OS_CONFIG=~/.config/t3os/build.env stick/pi-install.sh --reboot
```

Useful flags:

| Flag | Effect |
|---|---|
| `--reboot` | Reboot immediately after staging so `t3os-firstboot` runs right away |
| `--keep-host-key` | Keep the Pi's existing `/etc/ssh/ssh_host_*` keys |
| `--keep-network` | Keep existing netplan / NetworkManager configuration untouched |
| `--dry-run` | Validate hardware and settings and print the plan without changing anything |
| `--force` | Allow re-staging an already installed Pi or running on generic arm64 Linux |

When run without extra settings, `pi-install.sh` reuses the current login user, their
existing `~/.ssh/authorized_keys`, current hostname, and time zone. It does not interrupt
your active SSH session or network before reboot; everything takes effect on reboot.

You can also run `stick/build-pi.sh` and `stick/flash.sh` directly on a Raspberry Pi to
prepare an SD card or USB SSD for another Pi.

## Hardware notes

- **Power supply:** Under-voltage is the #1 cause of crashes and SD corruption on Raspberry
  Pi. Use a 5V/5A (27W USB-C PD) supply for Pi 5 / Pi 500 / Pi 500+, 5V/3A (15W) for Pi 4 /
  Pi 400, and 5V/2.5A for Pi 3+. `t3os doctor` checks `limits.pi-health` for both live and
  past under-voltage / thermal throttling events.
- **Bootloader EEPROM (Pi 4 / Pi 5):** Ubuntu 26.04 requires a recent bootloader EEPROM. If
  an older Pi 4 or Pi 5 fails to boot the flashed image, flash Raspberry Pi Imager's
  **Misc utility images -> Bootloader** SD card once to update the EEPROM, or run
  `sudo rpi-eeprom-update -a && sudo reboot` from an existing OS.
- **Memory and zram:** `storage.sh` automatically configures compressed `zram` (priority 100)
  plus an adaptive `/swap.img` (priority 10, capped at 1/8 of disk) and enables `noatime` on
  `/` to reduce microSD wear. Per-agent screen memory limits (`t3os-space-.slice`) scale
  automatically to the Pi's RAM.
- **Power loss recovery:** Raspberry Pis automatically power back on when 5V power returns.
- **Hardware watchdog:** `dtparam=watchdog=on` and `bcm2835_wdt` reboot the Pi automatically
  if the kernel hangs.
