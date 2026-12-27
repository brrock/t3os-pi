#!/usr/bin/env bash
# Stages t3os directly ON a running 64-bit Raspberry Pi so it installs cleanly
# on the next reboot. Supports all 64-bit Raspberry Pi models (Pi 3B, 3B+, 3A+,
# Zero 2 W, Pi 2B v1.2, Pi 4B, Pi 400, CM4/CM4S, Pi 5, Pi 500, Pi 500+, CM5)
# running Ubuntu 26.04/24.04 arm64 or Raspberry Pi OS 64-bit / Debian arm64.
#
#   sudo stick/pi-install.sh                        stage for install on next reboot
#   sudo stick/pi-install.sh --reboot               stage and reboot immediately
#   sudo T3OS_CONFIG=~/.config/t3os/build.env stick/pi-install.sh
#   stick/pi-install.sh --dry-run                   check hardware and show plan
#
# Options:
#   --reboot              Reboot immediately after staging completes.
#   --keep-host-key       Keep the Pi's existing SSH host keys instead of installing
#                         the t3os ed25519 host key.
#   --keep-network        Leave existing netplan / NetworkManager configs untouched.
#   --allow-password-ssh  Keep SSH password authentication enabled alongside SSH keys.
#   --dry-run             Validate hardware and settings and print the plan; change nothing.
#   --force               Allow running on non-Pi arm64 Linux or re-staging an already
#                         installed box.
#   -h, --help            Show this help.
#
# Settings come from environment variables or T3OS_CONFIG (same keys as build.sh).
# When run directly on a Pi without extra config, it reuses the current login user,
# their existing ~/.ssh/authorized_keys, current hostname, and current time zone.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
fail() { echo "pi-install: $*" >&2; exit 1; }

reboot_now=0
keep_host_key=0
keep_network=0
allow_password_ssh=0
dry_run=0
force=0
while (($#)); do
  case $1 in
    --reboot) reboot_now=1 ;;
    --keep-host-key) keep_host_key=1 ;;
    --keep-network) keep_network=1 ;;
    --allow-password-ssh) allow_password_ssh=1 ;;
    --dry-run) dry_run=1 ;;
    --force) force=1 ;;
    -h | --help)
      sed -n '2,23s/^# \{0,1\}//p' "$0"
      exit 0
      ;;
    *) fail "unknown option '$1'. Use --help for usage." ;;
  esac
  shift
done

# T3OS_ROOT_PREFIX lets tests exercise the full staging flow in a temp directory.
prefix_dir=${T3OS_ROOT_PREFIX:-}
dt_model_file=${T3OS_DT_MODEL:-/proc/device-tree/model}
meminfo_file=${T3OS_MEMINFO:-/proc/meminfo}
os_release_file=${T3OS_OS_RELEASE:-/etc/os-release}

sys_os=$(uname -s)
sys_arch=${T3OS_ARCH_OVERRIDE:-$(uname -m)}
[[ $sys_os == Linux || -n $prefix_dir ]] ||
  fail "pi-install.sh runs on the Raspberry Pi itself. To prepare an SD card on macOS/Linux, run: stick/build-pi.sh"
case "$sys_arch" in
  aarch64 | arm64) ;;
  armv7l | armv6l)
    fail "32-bit OS ($sys_arch) is not supported. Flash a 64-bit Ubuntu 26.04 t3os image with stick/build-pi.sh instead." ;;
  *)
    fail "expected 64-bit ARM (aarch64), got $sys_arch. To prepare an SD card from this machine, run: stick/build-pi.sh" ;;
esac

pi_model=$(tr -d '\0' <"$dt_model_file" 2>/dev/null || true)
if [[ -z $pi_model ]] || ! grep -qi 'raspberry pi' <<<"$pi_model"; then
  if ((force)); then
    pi_model=${pi_model:-"ARM64 Linux (--force)"}
  else
    fail "this does not look like a Raspberry Pi ($dt_model_file). Pass --force for generic arm64 Linux, or use stick/build-pi.sh to prepare an SD card."
  fi
fi

if ((dry_run == 0)) && [[ -z $prefix_dir && $(id -u) -ne 0 ]]; then
  fail "run as root (for example: sudo $0 $*)"
fi

if [[ -z $prefix_dir ]] && ! command -v apt-get >/dev/null 2>&1; then
  fail "pi-install.sh requires a Debian/Ubuntu-based 64-bit OS with apt-get (Ubuntu 26.04/24.04 arm64 or Raspberry Pi OS 64-bit)"
fi

if [[ -n ${T3OS_CONFIG:-} ]]; then
  config=$(python3 - "$T3OS_CONFIG" <<'PY'
import os, shlex, sys
allowed = {
    "T3OS_TARGET", "GITHUB_USER", "SSH_KEYS_FILE", "T3OS_USER", "T3OS_NAME", "T3OS_HOSTNAME",
    "T3OS_HOSTNAME_PREFIX", "T3OS_TIMEZONE", "T3OS_PASSWORD_HASH", "T3CODE_CHANNEL", "T3OS_DESKTOP",
    "WIFI_SSID", "WIFI_PASS_FILE", "WIFI_PASS", "WIFI_COUNTRY", "PI_PCIE_GEN3", "PI_ENABLE_UART",
    "TS_AUTHKEY_FILE", "TS_AUTHKEY", "TS_TAGS", "T3OS_HOME", "EXTRA_CMDLINE",
    "T3OS_INSTALL_PING", "DO_NOT_TRACK", "T3OS_LAYER", "BASE_PI_IMG", "T3OS_LOCK_PASSWORD",
}
with open(sys.argv[1]) as f:
    for line_no, line in enumerate(f, 1):
        try:
            parts = shlex.split(line, comments=True)
        except ValueError:
            sys.exit(f"pi-install: invalid quoting on config line {line_no}")
        if not parts:
            continue
        key, sep, value = parts[0].partition("=")
        if len(parts) != 1 or not sep or key not in allowed or "\0" in value or "\n" in value:
            sys.exit(f"pi-install: expected a supported KEY=value on config line {line_no}")
        if key in os.environ:
            continue
        if value and (key.endswith("_FILE") or key in ("T3OS_HOME", "BASE_PI_IMG") or key == "T3OS_LAYER" and value != "none"):
            if value.startswith(("~/", "$HOME/", "${HOME}/")):
                value = os.environ["HOME"] + "/" + value.split("/", 1)[1]
            if not os.path.isabs(value):
                sys.exit(f"pi-install: use an absolute path for {key} on config line {line_no}")
        print(f"{key}={value}")
PY
  )
  while IFS= read -r setting; do
    [[ -z $setting ]] || declare "$setting"
  done <<<"$config"
fi

# Resolve version and commit (same contract as build.sh).
field_of() { sed -n "s/^$1=//p" "$root/VERSION" 2>/dev/null || true; }
version=$(field_of version) release_stage=$(field_of stage) commit=$(field_of commit)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && $release_stage =~ ^[a-z]*$ ]] || fail "no version in $root/VERSION"
if [[ $commit =~ ^[0-9a-f]{40}$ ]]; then
  changes=$(find "$here" "$root"/{bin,docs,README.md,UPDATING.md} -name .cache -prune -o -type f ! -name .DS_Store -newer "$root/VERSION" -print)
elif prefix_git=$(git -C "$root" rev-parse --show-prefix 2>/dev/null) && [[ -z $prefix_git ]]; then
  commit=$(git -C "$root" rev-parse HEAD)
  changes=$(git -C "$root" status --porcelain -- stick bin docs README.md UPDATING.md VERSION)
else
  fail "cannot tell which commit $root is. Use a release tarball or a Git clone"
fi
modified=$([[ -z $changes ]] && echo false || echo true)

# Determine target login user.
user=${T3OS_USER:-}
if [[ -z $user ]]; then
  if [[ -n ${SUDO_USER:-} && $SUDO_USER != root ]]; then
    user=$SUDO_USER
  elif [[ $(id -u) -ne 0 ]]; then
    user=$(id -un)
  else
    user=$(awk -F: '$3 >= 1000 && $3 < 65000 { print $1; exit }' "${prefix_dir}/etc/passwd" 2>/dev/null || true)
  fi
fi
[[ -n $user ]] || fail "could not determine login user; set T3OS_USER"
[[ $user =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || fail "T3OS_USER '$user' is not a valid Linux user name"

user_home=${prefix_dir}/home/$user
if [[ -z $prefix_dir ]] && id "$user" >/dev/null 2>&1; then
  user_home=$(getent passwd "$user" | cut -d: -f6)
fi

prefix=${T3OS_HOSTNAME_PREFIX:-t3os}
cur_host=$(hostname 2>/dev/null || true)
if [[ -z ${T3OS_HOSTNAME:-} && -n $cur_host && $cur_host != ubuntu && $cur_host != raspberrypi && $cur_host != localhost ]]; then
  if [[ $cur_host =~ ^[a-z0-9]([a-z0-9-]{0,40}[a-z0-9])?$ ]]; then
    T3OS_HOSTNAME=$cur_host
  fi
fi
for n in "$prefix" "${T3OS_HOSTNAME:-ok}"; do
  [[ $n =~ ^[a-z0-9]([a-z0-9-]{0,40}[a-z0-9])?$ ]] || fail "'$n' is not a valid host name: use a-z, 0-9 and -"
done

channel=${T3CODE_CHANNEL:-stable}
[[ $channel =~ ^(stable|nightly|preview)$ ]] || fail "T3CODE_CHANNEL must be stable, nightly, or preview"
desktop_mode=${T3OS_DESKTOP:-auto}
[[ $desktop_mode =~ ^(auto|0|1)$ ]] || fail "T3OS_DESKTOP must be auto, 0, or 1"
wifi_country=${WIFI_COUNTRY:-}
[[ -z $wifi_country || $wifi_country =~ ^[A-Z]{2}$ ]] || fail "WIFI_COUNTRY must be a 2-letter uppercase country code such as US, GB, or DE"
pi_pcie_gen3=${PI_PCIE_GEN3:-0}
[[ $pi_pcie_gen3 =~ ^(0|1)$ ]] || fail "PI_PCIE_GEN3 must be 0 or 1"
pi_enable_uart=${PI_ENABLE_UART:-0}
[[ $pi_enable_uart =~ ^(0|1)$ ]] || fail "PI_ENABLE_UART must be 0 or 1"
ping=1
[[ ${T3OS_INSTALL_PING:-1} == 1 ]] || ping=0
[[ ${DO_NOT_TRACK:-0} =~ ^(0|false)$ ]] || ping=0
lock_password=${T3OS_LOCK_PASSWORD:-0}

# Validate Wi-Fi password if given.
[[ -z ${WIFI_PASS_FILE:-} ]] || WIFI_PASS=$(cat "$WIFI_PASS_FILE")
if [[ -n ${WIFI_SSID:-} && -n ${WIFI_PASS:-} && ! $WIFI_PASS =~ ^[0-9A-Fa-f]{64}$ ]]; then
  bytes=$(printf %s "$WIFI_PASS" | wc -c)
  ((bytes >= 8 && bytes <= 63)) || fail "the Wi-Fi password must have 8 to 63 characters"
fi
[[ -z ${TS_AUTHKEY_FILE:-} ]] || TS_AUTHKEY=$(tr -d '[:space:]' <"$TS_AUTHKEY_FILE")

# Resolve authorized SSH keys (never lock the user out of SSH).
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
existing_keys="$user_home/.ssh/authorized_keys"
if [[ -n ${SSH_KEYS_FILE:-} ]]; then
  grep -E '^(ssh-|ecdsa-|sk-)' "$SSH_KEYS_FILE" >"$tmp/authorized_keys" || true
elif [[ -n ${GITHUB_USER:-} ]]; then
  curl -fsS "https://github.com/$GITHUB_USER.keys" | awk 'NF { print $1, $2 }' >"$tmp/authorized_keys" || true
elif [[ -s $existing_keys ]]; then
  grep -E '^(ssh-|ecdsa-|sk-)' "$existing_keys" >"$tmp/authorized_keys" || true
fi
[[ -s $tmp/authorized_keys ]] ||
  fail "no SSH public keys found (checked SSH_KEYS_FILE, GITHUB_USER, and $existing_keys). Set SSH_KEYS_FILE or GITHUB_USER so you are not locked out."

ram_mib=$(awk '/^MemTotal/ { print int($2 / 1024) }' "$meminfo_file" 2>/dev/null || echo 4096)
os_pretty=$(sed -n 's/^PRETTY_NAME="\?\([^"]*\)"\?$/\1/p' "$os_release_file" 2>/dev/null | head -n 1)
effective_desktop=$desktop_mode
if [[ $desktop_mode == auto ]]; then
  effective_desktop=$((ram_mib < 1800 ? 0 : 1))
fi

if [[ -e "${prefix_dir}/var/lib/t3os/done" && $force == 0 ]]; then
  fail "t3os is already installed on this Pi (${prefix_dir}/var/lib/t3os/done exists). Use 't3os update' to update, or pass --force to re-stage."
fi

build_id=$(date -u +%Y%m%d-%H%M%S)
printf '{"time":"%s","kind":"install","version":"%s","stage":"%s","commit":"%s","modified":%s,"build":"%s","by":"pi-install"}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$version" "$release_stage" "$commit" "$modified" "$build_id" >"$tmp/history.jsonl"
release=$(python3 "$here/root/usr/local/lib/t3os/release" "$tmp/history.jsonl")

echo "pi-install: t3os $release (build $build_id)"
echo "  Mode:        on-device install on this Raspberry Pi (no SD card flashing; installs at next reboot)"
echo "  Hardware:    $pi_model (${ram_mib} MiB RAM)"
echo "  OS:          ${os_pretty:-unknown}"
echo "  User:        $user"
echo "  Hostname:    ${T3OS_HOSTNAME:-${prefix}-<MAC>}"
echo "  SSH keys:    $(grep -c . "$tmp/authorized_keys") key(s)"
echo "  Agent screen: $([[ $effective_desktop == 1 ]] && echo "enabled" || echo "headless (low RAM; set T3OS_DESKTOP=1 to override)")"
echo "  Network:     $([[ $keep_network == 1 ]] && echo "keep existing" || echo "t3os managed")"
echo "  Host key:    $([[ $keep_host_key == 1 ]] && echo "keep existing" || echo "t3os ed25519")"
echo "  Action:      stage now, install automatically on next reboot"

if ((dry_run)); then
  echo "pi-install: dry run complete (nothing was changed)"
  exit 0
fi

# 1. Copy t3os root overlay and helper files.
t=$prefix_dir
mkdir -p "$t/usr/local/share/t3os" "$t/usr/local/bin" "$t/etc/t3os" "$t/var/lib/t3os"
cp -R "$here/root/." "$t/"
find "$t/etc/t3os" "$t/usr/local" -name .DS_Store -delete 2>/dev/null || true
cp "$here/install-linux-user.sh" "$t/usr/local/share/t3os/"
cp "$root/bin/t3os-doctor" "$t/usr/local/bin/"

guide=$t/usr/local/share/t3os/guide
while read -r _ file _; do
  file=${file%%#*}
  mkdir -p "$guide/$(dirname "$file")"
  cp "$root/$file" "$guide/$file"
done < <(echo "- docs/guide.txt" && grep -v '^#' "$root/docs/guide.txt")
[[ $modified == true ]] || printf 'version=%s\nstage=%s\ncommit=%s\n' "$version" "$release_stage" "$commit" >"$guide/VERSION"

# Remove x86_64-only configs that do not apply on Raspberry Pi.
rm -f "$t/etc/apt/sources.list.d/t3os-kernel.sources" \
  "$t/etc/apt/preferences.d/t3os-kernel" \
  "$t/etc/apt/apt.conf.d/52t3os-kernel" \
  "$t/etc/udev/rules.d/90-t3os-apple-ssd.rules" \
  "$t/etc/tmpfiles.d/90-t3os-battery.conf"

chmod 755 "$t/usr/local/sbin/t3os-firstboot" "$t/usr/local/sbin/net-watchdog" "$t/usr/local/sbin/t3os-wifi" \
  "$t/usr/local/sbin/t3os-tailscale-join" "$t/usr/local/sbin/t3os-kernel-check" "$t/usr/local/sbin/t3os-desktop-setup" \
  "$t/usr/local/bin/t3os-space" "$t/usr/local/bin/t3os" "$t/usr/local/bin/t3os-doctor" "$t/usr/local/bin/t3os-update-agents" \
  "$t/etc/networkd-dispatcher/routable.d/50-t3os-wifi-powersave" "$t/etc/update-motd.d/01-t3os" \
  "$t/usr/local/lib/t3os/release" "$t/usr/local/lib/t3os/console" "$t/usr/local/lib/t3os/panel" "$t/usr/local/bin/google-chrome"

# 2. Write settings, build ID, and install history.
{
  echo "T3OS_TARGET=pi"
  echo "T3OS_USER=$user"
  echo "T3OS_HOSTNAME=${T3OS_HOSTNAME:-}"
  echo "T3OS_HOSTNAME_PREFIX=$prefix"
  echo "T3CODE_CHANNEL=$channel"
  echo "T3OS_DESKTOP=$desktop_mode"
  echo "T3OS_INSTALL_PING=$ping"
  echo "T3OS_LOCK_PASSWORD=$lock_password"
  [[ -z $wifi_country ]] || echo "WIFI_COUNTRY=$wifi_country"
  echo "PI_PCIE_GEN3=$pi_pcie_gen3"
  echo "PI_ENABLE_UART=$pi_enable_uart"
} >"$t/etc/t3os/settings"
chmod 644 "$t/etc/t3os/settings"
echo "$build_id" >"$t/etc/t3os/build-id"
chmod 644 "$t/etc/t3os/build-id"
if [[ -f "$t/var/lib/t3os/history.jsonl" ]]; then
  chattr -a "$t/var/lib/t3os/history.jsonl" 2>/dev/null || true
fi
cp "$tmp/history.jsonl" "$t/var/lib/t3os/history.jsonl"
chmod 644 "$t/var/lib/t3os/history.jsonl"
rm -f "$t/var/lib/t3os/done"

# 3. Passwordless sudo and SSH authorized keys.
install -d -m 750 "$t/etc/sudoers.d"
printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$user" >"$t/etc/sudoers.d/90-t3os"
chmod 440 "$t/etc/sudoers.d/90-t3os"

if [[ -z $prefix_dir ]] && ! id "$user" >/dev/null 2>&1; then
  useradd -m -s /bin/bash -G sudo,adm,dialout,video,render "$user"
  user_home=$(getent passwd "$user" | cut -d: -f6)
fi
install -d -m 700 "$user_home/.ssh"
install -m 600 "$tmp/authorized_keys" "$user_home/.ssh/authorized_keys"
if [[ -z $prefix_dir ]] && id "$user" >/dev/null 2>&1; then
  chown -R "$user:$user" "$user_home/.ssh"
fi

# 4. SSH host key (takes effect at reboot so current SSH session stays up).
if ((keep_host_key == 0)); then
  keys=${T3OS_HOME:-${user_home}/.config/t3os}
  if [[ ! -s $keys/ssh_host_ed25519_key ]]; then
    mkdir -p "$keys" && chmod 700 "$keys"
    ssh-keygen -q -t ed25519 -N "" -C "t3os box" -f "$keys/ssh_host_ed25519_key"
    if [[ -z $prefix_dir ]] && id "$user" >/dev/null 2>&1; then
      chown -R "$user:$user" "$keys"
    fi
  fi
  mkdir -p "$t/etc/ssh"
  rm -f "$t"/etc/ssh/ssh_host_*
  install -m 600 "$keys/ssh_host_ed25519_key" "$t/etc/ssh/ssh_host_ed25519_key"
  install -m 644 "$keys/ssh_host_ed25519_key.pub" "$t/etc/ssh/ssh_host_ed25519_key.pub"
else
  # Keep existing host keys if requested; ensure sshd does not fail if another key type is used.
  if [[ -f "$t/etc/ssh/sshd_config.d/00-t3os.conf" && ! -f "$t/etc/ssh/ssh_host_ed25519_key" ]]; then
    sed -i '/^HostKey /d' "$t/etc/ssh/sshd_config.d/00-t3os.conf" 2>/dev/null || \
      python3 -c 'import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text("\n".join(l for l in p.read_text().splitlines() if not l.startswith("HostKey ")) + "\n")' "$t/etc/ssh/sshd_config.d/00-t3os.conf"
  fi
fi

if ((allow_password_ssh)) && [[ -f "$t/etc/ssh/sshd_config.d/00-t3os.conf" ]]; then
  python3 -c 'import pathlib, sys
p = pathlib.Path(sys.argv[1])
text = p.read_text().replace("PasswordAuthentication no", "PasswordAuthentication yes").replace("KbdInteractiveAuthentication no", "KbdInteractiveAuthentication yes")
p.write_text(text)' "$t/etc/ssh/sshd_config.d/00-t3os.conf"
fi

# 5. Optional Wi-Fi and Tailscale credentials.
if [[ -n ${WIFI_SSID:-} ]]; then
  python3 - "$WIFI_SSID" 3<<<"${WIFI_PASS:?WIFI_PASS_FILE is required with WIFI_SSID}" \
    >"$t/etc/t3os/wifi.yaml" <<'PY'
import json, sys
ssid, password = sys.argv[1], open(3).read().rstrip("\n")
names = dict.fromkeys([ssid, ssid.replace("'", "’"), ssid.replace("’", "'")])
names = [name for name in names if len(name.encode()) <= 32] or sys.exit("pi-install: WIFI_SSID is longer than 32 bytes")
escapes = {n: f"\\u{n:04x}" for n in (*range(0x7f, 0xa0), 0xfffe, 0xffff)}
quote = lambda value: json.dumps(value, ensure_ascii=False).translate(escapes)
print("      access-points:")
for name in names:
    print(f"        {quote(name)}:")
    print(f"          password: {quote(password)}")
PY
  chmod 600 "$t/etc/t3os/wifi.yaml"
fi

if [[ -n ${TS_AUTHKEY:-} ]]; then
  key=$TS_AUTHKEY
  tags=${TS_TAGS:-}
  if [[ $key == tskey-client-* ]]; then
    key="$key?ephemeral=false&preauthorized=true"
    tags=${tags:-tag:box}
  fi
  printf '%s\n' "$key" >"$t/etc/t3os/tailscale-authkey"
  chmod 600 "$t/etc/t3os/tailscale-authkey"
  printf '%s\n' "$tags" >"$t/etc/t3os/tailscale-tags"
  chmod 644 "$t/etc/t3os/tailscale-tags"
fi

# 6. Network config (applied at reboot; never drops an active SSH/Wi-Fi session).
if ((keep_network == 0)) && [[ -d "$t/etc/netplan" ]]; then
  printf 'network:\n  version: 2\n  ethernets:\n    lan:\n      match: {name: "en*"}\n      dhcp4: true\n      dhcp-identifier: mac\n      optional: true\n    lan-eth:\n      match: {name: "eth*"}\n      dhcp4: true\n      dhcp-identifier: mac\n      optional: true\n' \
    >"$t/etc/netplan/60-t3os.yaml"
  chmod 600 "$t/etc/netplan/60-t3os.yaml"
fi

# 7. Raspberry Pi firmware config.txt (watchdog on all Pis, PCIe on Pi 5/CM5).
cfg=""
for candidate in "$t/boot/firmware/config.txt" "$t/boot/config.txt"; do
  if [[ -f $candidate ]]; then cfg=$candidate; break; fi
done
if [[ -n $cfg ]]; then
  if ! grep -Eq '^[[:space:]]*dtparam=watchdog=on' "$cfg"; then
    printf '\n[all]\ndtparam=watchdog=on\n' >>"$cfg"
  fi
  if [[ $pi_enable_uart == 1 ]] && ! grep -Eq '^[[:space:]]*enable_uart=1' "$cfg"; then
    printf '\n[all]\nenable_uart=1\n' >>"$cfg"
  fi
  if ! grep -Eq '^[[:space:]]*dtparam=pciex1' "$cfg"; then
    if [[ $pi_pcie_gen3 == 1 ]]; then
      printf '\n[pi5]\ndtparam=pciex1\ndtparam=pciex1_gen=3\n' >>"$cfg"
    else
      printf '\n[pi5]\ndtparam=pciex1\n' >>"$cfg"
    fi
  fi
fi

# 8. Optional time zone update.
if [[ -z $prefix_dir && -n ${T3OS_TIMEZONE:-} ]] && command -v timedatectl >/dev/null 2>&1; then
  timedatectl set-timezone "$T3OS_TIMEZONE" || true
fi

# 9. Enable t3os services to run automatically on next reboot.
if [[ -z $prefix_dir ]] && command -v systemctl >/dev/null 2>&1; then
  systemctl daemon-reload
  systemctl enable t3os-firstboot.service t3os-wifi.service hw-watchdog-load.service \
    net-watchdog.timer cpu-performance.service t3os-kernel-check.service t3os-firewall.service
  systemctl enable chrony-wait.service 2>/dev/null || true
  systemctl mask sleep.target suspend.target hibernate.target \
    hybrid-sleep.target suspend-then-hibernate.target tmp.mount
  /usr/local/lib/t3os/console "first boot pending (reboot to install)"
fi

sync
echo
echo "pi-install: staged t3os $release (build $build_id) for installation at reboot."
if ((reboot_now)); then
  echo "pi-install: rebooting now..."
  [[ -n $prefix_dir ]] || systemctl reboot
else
  echo "Run 'sudo reboot' when ready. After reboot, t3os-firstboot will complete setup automatically."
  echo "From another computer, follow progress with:"
  echo "  stick/wait.sh $user $build_id ${T3OS_HOSTNAME:-}"
fi
