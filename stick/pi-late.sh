#!/bin/sh
# Runs on a Raspberry Pi during first boot via cloud-init runcmd (from the
# system-boot FAT32 partition at /boot/firmware/t3os). Installs the t3os root
# overlay, SSH host keys, sudoers, networking, Raspberry Pi firmware config
# (hardware watchdog, PCIe on Pi 5), removes secrets from the FAT32 boot
# partition, enables t3os services, and starts t3os-firstboot.
set -eux
umask 022

src=${1:-/boot/firmware/t3os}
[ -d "$src" ] || src=/boot/t3os
boot_dir=$(dirname "$src")

# Load build settings (T3OS_USER, T3OS_HOSTNAME, T3OS_DESKTOP, WIFI_COUNTRY, etc.).
. "$src/settings"
user=$T3OS_USER

# Extract the t3os system files with exact POSIX permissions and symlinks.
tar --no-same-owner -xzf "$src/t3os-root.tar.gz" -C /

# Remove x86_64-only configs that do not apply on Raspberry Pi.
rm -f /etc/apt/sources.list.d/t3os-kernel.sources \
  /etc/apt/preferences.d/t3os-kernel \
  /etc/apt/apt.conf.d/52t3os-kernel \
  /etc/udev/rules.d/90-t3os-apple-ssd.rules \
  /etc/tmpfiles.d/90-t3os-battery.conf

install -D -m 644 "$src/settings" /etc/t3os/settings
install -D -m 644 "$src/build-id" /etc/t3os/build-id
install -D -m 644 "$src/history.jsonl" /var/lib/t3os/history.jsonl

# Agents are root on their own box.
install -d -m 750 /etc/sudoers.d
printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$user" >/etc/sudoers.d/90-t3os
chmod 440 /etc/sudoers.d/90-t3os

chmod 755 /usr/local/sbin/t3os-firstboot /usr/local/sbin/net-watchdog /usr/local/sbin/t3os-wifi \
  /usr/local/sbin/t3os-tailscale-join /usr/local/sbin/t3os-kernel-check /usr/local/sbin/t3os-desktop-setup \
  /usr/local/bin/t3os-space /usr/local/bin/t3os /usr/local/bin/t3os-doctor /usr/local/bin/t3os-update-agents \
  /etc/networkd-dispatcher/routable.d/50-t3os-wifi-powersave /etc/update-motd.d/01-t3os \
  /usr/local/lib/t3os/release /usr/local/lib/t3os/console /usr/local/lib/t3os/panel /usr/local/bin/google-chrome

if [ -s "$src/tailscale-authkey" ]; then
  install -D -m 600 "$src/tailscale-authkey" /etc/t3os/tailscale-authkey
  install -D -m 644 "$src/tailscale-tags" /etc/t3os/tailscale-tags
fi

# Ensure user SSH authorized_keys is installed with strict permissions.
if id "$user" >/dev/null 2>&1; then
  home=$(getent passwd "$user" | cut -d: -f6)
  install -d -m 700 -o "$user" -g "$user" "$home/.ssh"
  install -m 600 -o "$user" -g "$user" "$src/authorized_keys" "$home/.ssh/authorized_keys"
fi

# Replace stock SSH host keys with the build's t3os ed25519 host key so find.sh
# and wait.sh recognize this Raspberry Pi immediately.
rm -f /etc/ssh/ssh_host_*
install -m 600 "$src/ssh_host_ed25519_key" /etc/ssh/ssh_host_ed25519_key
install -m 644 "$src/ssh_host_ed25519_key.pub" /etc/ssh/ssh_host_ed25519_key.pub
if [ "${T3OS_ALLOW_PASSWORD_SSH:-0}" = 1 ] && [ -f /etc/ssh/sshd_config.d/00-t3os.conf ]; then
  sed -i 's/^PasswordAuthentication no$/PasswordAuthentication yes/; s/^KbdInteractiveAuthentication no$/KbdInteractiveAuthentication yes/' /etc/ssh/sshd_config.d/00-t3os.conf
fi
systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true

# Configure Ethernet and Wi-Fi via netplan (Ubuntu arm64+raspi).
if command -v netplan >/dev/null 2>&1; then
  printf 'network:\n  version: 2\n  ethernets:\n    lan:\n      match: {name: "en*"}\n      dhcp4: true\n      dhcp-identifier: mac\n      optional: true\n    lan-eth:\n      match: {name: "eth*"}\n      dhcp4: true\n      dhcp-identifier: mac\n      optional: true\n' \
    >/etc/netplan/60-t3os.yaml
  chmod 600 /etc/netplan/60-t3os.yaml
  if [ -s "$src/wifi.yaml" ]; then
    install -D -m 600 "$src/wifi.yaml" /etc/t3os/wifi.yaml
    if /usr/local/sbin/t3os-wifi; then
      rm -f /etc/netplan/50-cloud-init.yaml
      netplan apply || true
    else
      netplan apply || true
    fi
  else
    rm -f /etc/netplan/50-cloud-init.yaml
    netplan apply || true
  fi
elif [ -s "$src/wifi.yaml" ]; then
  install -D -m 600 "$src/wifi.yaml" /etc/t3os/wifi.yaml
fi

# Configure Raspberry Pi firmware config.txt: hardware watchdog on all Pis,
# PCIe enabled on Pi 5/CM5 for NVMe HATs, optional Gen3 and UART.
cfg="$boot_dir/config.txt"
if [ -f "$cfg" ]; then
  if ! grep -Eq '^[[:space:]]*dtparam=watchdog=on' "$cfg"; then
    printf '\n[all]\ndtparam=watchdog=on\n' >>"$cfg"
  fi
  if [ "${PI_ENABLE_UART:-0}" = 1 ] && ! grep -Eq '^[[:space:]]*enable_uart=1' "$cfg"; then
    printf '\n[all]\nenable_uart=1\n' >>"$cfg"
  fi
  if ! grep -Eq '^[[:space:]]*dtparam=pciex1' "$cfg"; then
    if [ "${PI_PCIE_GEN3:-0}" = 1 ]; then
      printf '\n[pi5]\ndtparam=pciex1\ndtparam=pciex1_gen=3\n' >>"$cfg"
    else
      printf '\n[pi5]\ndtparam=pciex1\n' >>"$cfg"
    fi
  fi
fi

# Scrub secrets from the world-readable FAT32 boot partition now that they are
# safely stored with 0600 permissions on the Linux root filesystem.
rm -rf "$src"
if [ -f "$boot_dir/network-config" ]; then
  printf '# Network configuration moved to /etc/netplan by t3os.\nversion: 2\n' >"$boot_dir/network-config"
fi
if [ -f "$boot_dir/user-data" ]; then
  printf '#cloud-config\n# Provisioned by t3os.\n' >"$boot_dir/user-data"
fi

systemctl daemon-reload
systemctl enable t3os-firstboot.service t3os-wifi.service hw-watchdog-load.service \
  net-watchdog.timer chrony-wait.service cpu-performance.service t3os-kernel-check.service t3os-firewall.service
if [ -f /etc/systemd/system/pi-status.service ]; then
  systemctl enable --now pi-status.service || true
fi
systemctl mask sleep.target suspend.target hibernate.target \
  hybrid-sleep.target suspend-then-hibernate.target tmp.mount
systemctl start t3os-firewall.service || true
/usr/local/lib/t3os/console "first boot pending"
systemctl start --no-block t3os-firstboot.service
