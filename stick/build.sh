#!/usr/bin/env bash
# Builds the t3os installer ISO (PC, amd64) or flashable Raspberry Pi disk image (arm64).
#
#   T3OS_CONFIG=~/.config/t3os/build.env stick/build.sh       build the PC ISO (or Pi image if T3OS_TARGET=pi)
#   T3OS_CONFIG=~/.config/t3os/build.env stick/build-pi.sh    build the Raspberry Pi image
#   stick/build.sh fetch                                      only download the base Ubuntu image (and layer)
#
# The settings are environment variables. T3OS_CONFIG names a file of them
# (KEY=value lines, quotes and comments allowed). No shell expansion.
# Environment variables already set win over the file.
#   T3OS_TARGET                   pc (default, amd64 ISO) or pi (arm64 Raspberry Pi .img
#                                 for Pi 3B/3B+/3A+, Zero 2 W, Pi 2B v1.2, Pi 4/400/CM4,
#                                 Pi 5/500/500+/CM5)
#   GITHUB_USER or SSH_KEYS_FILE  who may SSH in: the keys on github.com/<user>,
#                                 or an authorized_keys file. One is required.
#   T3OS_USER                     login name on the box (default: this user)
#   T3OS_NAME                     full name (default: T3OS_USER)
#   T3OS_HOSTNAME                 one fixed name, or
#   T3OS_HOSTNAME_PREFIX          <prefix>-<last 4 of the MAC> (default: t3os)
#   T3OS_TIMEZONE                 default: this machine's
#   T3OS_PASSWORD_HASH            console password, as crypt(3) SHA-512. With
#                                 none, the console login is locked; SSH and
#                                 passwordless sudo still work.
#   T3CODE_CHANNEL                stable (default), nightly, or preview
#   T3OS_DESKTOP                  auto (default: enabled on PC and >= 2 GB Pi; headless on
#                                 512 MB / 1 GB Pis), 1 (force desktop), or 0 (headless)
#   T3OS_INSTALL_PING             0: the box does not count itself after the install
#                                 (docs/security.md). DO_NOT_TRACK=1 does the same.
#   WIFI_SSID, WIFI_PASS_FILE     Wi-Fi. WIFI_PASS also works, but keep
#                                 secrets out of command lines.
#   WIFI_COUNTRY                  2-letter Wi-Fi country code (e.g. US, GB, DE), recommended
#                                 for 5 GHz Wi-Fi on Raspberry Pi
#   PI_PCIE_GEN3                  1 to enable PCIe Gen 3 on Pi 5/CM5 NVMe HATs (default: 0)
#   PI_ENABLE_UART                1 to enable serial UART on Raspberry Pi (default: 0)
#   TS_AUTHKEY_FILE, TS_TAGS      Tailscale: an auth key (tskey-auth-...) or an
#                                 OAuth client secret (tskey-client-..., needs
#                                 TS_TAGS, default tag:box). TS_AUTHKEY works too.
#   T3OS_HOME                     where the box SSH host key lives (default
#                                 ~/.config/t3os). Every box from this machine
#                                 gets that one key, so `find.sh` can tell a
#                                 t3os box from other hosts and a reinstall
#                                 never changes it.
#   T3OS_LAYER                    The package layer (layer.sh, PC only): the packages of t3os,
#                                 already installed, so first boot downloads much less. A
#                                 release downloads its own. A file name uses that file instead,
#                                 and `none` builds without one.
#
# Output:
#   PC: stick/.cache/t3os-<version>-<commit>.iso
#   Pi: stick/.cache/t3os-pi-<version>-<commit>.img
# Both hold the Wi-Fi password, the Tailscale key, and the SSH host key, so keep
# the media private. .cache/ stays out of git.
# EXTRA_CMDLINE adds kernel flags, for example console=ttyS0 for a VM test.
# Needs curl, ssh-keygen, python3, plus xorriso (PC) or mtools (Pi). Works on macOS and Linux.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
cache=$here/.cache
iso_name=ubuntu-26.04-live-server-amd64.iso
iso_sha256=dec49008a71f6098d0bcfc822021f4d042d5f2db279e4d75bdd981304f1ca5d9
base=${BASE_ISO:-$cache/$iso_name}
pi_img_name=ubuntu-26.04.1-preinstalled-server-arm64+raspi.img.xz
pi_img_sha256=d59ef9c6e85b906995501f166d00726ab80b59be7b65cdeac0fa31b996053e13
pi_base=${BASE_PI_IMG:-$cache/$pi_img_name}
stage=$cache/stage
fail() { echo "build: $*" >&2; exit 1; }

# Which t3os this is. Git puts the commit into VERSION when it makes a tarball.
# In a clone, ask Git. A box without a commit could never say where it came from,
# so stop when there is none.
root=$(cd "$here/.." && pwd)
field_of() { sed -n "s/^$1=//p" "$root/VERSION" 2>/dev/null || true; }
version=$(field_of version) release_stage=$(field_of stage) commit=$(field_of commit)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && $release_stage =~ ^[a-z]*$ ]] || fail "no version in $root/VERSION"
if [[ $commit =~ ^[0-9a-f]{40}$ ]]; then
  # All files of a tarball have the same date, so an edited file is newer.
  changes=$(find "$here" "$root"/{bin,docs,README.md,UPDATING.md} -name .cache -prune -o -type f ! -name .DS_Store -newer "$root/VERSION" -print)
elif prefix=$(git -C "$root" rev-parse --show-prefix 2>/dev/null) && [[ -z $prefix ]]; then
  commit=$(git -C "$root" rev-parse HEAD)
  changes=$(git -C "$root" status --porcelain -- stick bin docs README.md UPDATING.md VERSION)
else
  fail "cannot tell which commit $root is. Use a release (https://github.com/brrock/t3os-pi/releases) or a Git clone"
fi
modified=$([[ -z $changes ]] && echo false || echo true)
name=t3os-$version${release_stage:+-$release_stage}-${commit:0:7}
[[ $modified == false ]] || name+=-modified
out=${OUT_ISO:-$cache/$name.iso}

# check_sha 256|512 reads "<hash>  <file>". The coreutils tools are about 4 times faster than
# shasum, and Fedora has no shasum. The sha256sum of macOS does not know --quiet.
check_sha() {
  if [[ $("sha$1sum" --version 2>/dev/null) == *coreutils* ]]; then "sha$1sum" -c --quiet; else shasum -a "$1" -c --quiet; fi
}

# download <url> <file> <sha256>: goes on where it stopped, also after a dropped or stuck
# connection. curl's own --retry does not do that. A wrong file stops the build. Fails
# after 10 tries, or at once when the file is not there.
download() {
  local url=$1 file=$2 hash=$3 try code status
  local part=$file.${hash:0:8}.part # never continue the file of another version
  for try in 1 2 3 4 5 6 7 8 9 10; do
    [[ $try == 1 ]] || { echo "build: the download stopped, try $try of 10" >&2; sleep 5; }
    status=0
    code=$(curl -fL -C - --connect-timeout 30 --speed-limit 1000 --speed-time 60 -w '%{http_code}' -o "$part" "$url") || status=$?
    # 416: the server has nothing after the end of our file, so it is complete.
    if [[ $status == 0 || $code == 416 ]]; then
      echo "$hash  $part" | check_sha 256 || { rm -f "$part"; fail "$(basename "$file") has the wrong checksum; run again"; }
      mv "$part" "$file" || return 1
      rm -f "$file".*part
      return 0
    fi
    [[ $status != 33 ]] || rm -f "$part" # this server can only send it from the start
    [[ $code != 404 && $status != 23 ]] || return 1 # not there, or the disk is full
  done
  return 1
}

# The Ubuntu Raspberry Pi preinstalled image (arm64+raspi), resumable and checked against SHA256SUMS.
fetch_pi_img() {
  local tool missing=
  for tool in curl python3 ssh-keygen mcopy mmd; do
    command -v "$tool" >/dev/null || missing+=" $tool"
  done
  [[ -z $missing ]] || fail "install these first:$missing
  macOS: brew install mtools         Debian, Ubuntu, WSL: sudo apt install curl mtools
  Fedora: sudo dnf install mtools    Arch: sudo pacman -S mtools"
  [[ -n ${BASE_PI_IMG:-} ]] && {
    [[ -f $pi_base && -s $pi_base ]] || fail "BASE_PI_IMG: there is no file $pi_base"
    return
  }
  mkdir -p "$cache"
  if [[ -s $pi_base ]] && echo "$pi_img_sha256  $pi_base" | check_sha 256 2>/dev/null; then return; fi
  local url=https://cdimage.ubuntu.com/releases/26.04/release
  curl -fsSI -o /dev/null "$url/$pi_img_name" 2>/dev/null || url=https://old-releases.ubuntu.com/releases/26.04
  echo "build: downloading $pi_img_name (about 1.4 GB)"
  download "$url/$pi_img_name" "$pi_base" "$pi_img_sha256" || fail "could not download $pi_img_name; run again to continue"
}

# The Ubuntu ISO, resumable, checked against the hash above, from Ubuntu's signed
# SHA256SUMS. Ubuntu moves each point release to old-releases after the next ones.
fetch_iso() {
  if [[ ${target:-pc} == pi ]]; then
    fetch_pi_img
    return
  fi
  [[ -n ${BASE_ISO:-} ]] && return
  # Name every missing tool now, not after a 3 GB download.
  local tool missing=
  for tool in curl python3 ssh-keygen xorriso; do
    command -v "$tool" >/dev/null || missing+=" $tool"
  done
  [[ -z $missing ]] || fail "install these first:$missing
  macOS: brew install xorriso        Debian, Ubuntu, WSL: sudo apt install curl xorriso
  Fedora: sudo dnf install xorriso   Arch: sudo pacman -S libisoburn"
  mkdir -p "$cache"
  if [[ -s $base ]] && echo "$iso_sha256  $base" | check_sha 256 2>/dev/null; then return; fi
  local url=https://releases.ubuntu.com/26.04
  curl -fsSI -o /dev/null "$url/$iso_name" 2>/dev/null || url=https://old-releases.ubuntu.com/releases/26.04
  echo "build: downloading $iso_name (about 3 GB)"
  download "$url/$iso_name" "$base" "$iso_sha256" || fail "could not download $iso_name; run again to continue"
}

# Sets $layer to the package layer, or to nothing. Only a release has layer.sha256. A layer fits
# one Ubuntu ISO, so it is not for another BASE_ISO. The layer only saves time, so the build
# goes on when the download fails. A wrong file stops it.
layer=
resolve() { python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1"; }
fetch_layer() {
  [[ ${target:-pc} != pi ]] || return 0
  local hash file=$cache/t3os-packages.squashfs
  if [[ -n ${T3OS_LAYER:-} ]]; then
    [[ $T3OS_LAYER != none ]] || return 0
    [[ -f $T3OS_LAYER && -s $T3OS_LAYER ]] || fail "T3OS_LAYER: there is no file $T3OS_LAYER"
    layer=$(resolve "$T3OS_LAYER")
    return
  fi
  [[ -s $here/layer.sha256 && -z ${BASE_ISO:-} ]] || return 0
  read -r hash _ <"$here/layer.sha256" || true # it fails on a file without a final newline
  [[ $hash =~ ^[0-9a-f]{64}$ ]] || fail "no SHA-256 in $here/layer.sha256"
  if [[ ! -s $file ]] || ! echo "$hash  $file" | check_sha 256 >/dev/null 2>&1; then
    echo "build: downloading the package layer (about 1.2 GB)"
    download "https://github.com/brrock/t3os-pi/releases/download/v$version/t3os-packages.squashfs" "$file" "$hash" || {
      echo "build: WARNING: could not download the package layer. The installer works without it, but the PC then downloads all packages at its first start. Run this again to try again" >&2
      return 0
    }
  fi
  layer=$(resolve "$file")
}
if [[ -n ${T3OS_CONFIG:-} ]]; then
  # Parse quotes without running shell commands or expanding $ in SSIDs and hashes.
  config=$(python3 - "$T3OS_CONFIG" <<'PY'
import os, shlex, sys
allowed = {
    "T3OS_TARGET", "GITHUB_USER", "SSH_KEYS_FILE", "T3OS_USER", "T3OS_NAME", "T3OS_HOSTNAME",
    "T3OS_HOSTNAME_PREFIX", "T3OS_TIMEZONE", "T3OS_PASSWORD_HASH", "T3CODE_CHANNEL", "T3OS_DESKTOP",
    "T3OS_ALLOW_PASSWORD_SSH", "T3OS_EXTRA_ROOT",
    "WIFI_SSID", "WIFI_PASS_FILE", "WIFI_PASS", "WIFI_COUNTRY", "PI_PCIE_GEN3", "PI_ENABLE_UART",
    "TS_AUTHKEY_FILE", "TS_AUTHKEY", "TS_TAGS", "T3OS_HOME", "EXTRA_CMDLINE",
    "T3OS_INSTALL_PING", "DO_NOT_TRACK", "T3OS_LAYER", "BASE_PI_IMG",
}
with open(sys.argv[1]) as f:
    for line_no, line in enumerate(f, 1):
        try:
            parts = shlex.split(line, comments=True)
        except ValueError:
            sys.exit(f"build: invalid quoting on config line {line_no}")
        if not parts:
            continue
        key, sep, value = parts[0].partition("=")
        if len(parts) != 1 or not sep or key not in allowed or "\0" in value or "\n" in value:
            sys.exit(f"build: expected a supported KEY=value on config line {line_no}")
        if key in os.environ:
            continue
        if value and (key.endswith("_FILE") or key in ("T3OS_HOME", "BASE_PI_IMG", "T3OS_EXTRA_ROOT") or key == "T3OS_LAYER" and value != "none"):
            if value.startswith(("~/", "$HOME/", "${HOME}/")):
                value = os.environ["HOME"] + "/" + value.split("/", 1)[1]
            if not os.path.isabs(value):
                sys.exit(f"build: use an absolute path for {key} on config line {line_no}")
        print(f"{key}={value}")
PY
  )
  while IFS= read -r setting; do
    [[ -z $setting ]] || declare "$setting"
  done <<<"$config"
fi
target=${T3OS_TARGET:-pc}
[[ $target =~ ^(pc|pi)$ ]] || fail "T3OS_TARGET must be pc or pi"
pi_base=${BASE_PI_IMG:-$cache/$pi_img_name}
# After the settings, because T3OS_LAYER and T3OS_TARGET can be in them.
if [[ ${1:-} == fetch ]]; then
  fetch_iso
  fetch_layer
  if [[ $target == pi ]]; then
    echo "build: $pi_base is ready"
  else
    echo "build: $base is ready"
    [[ -z $layer ]] || echo "build: $layer is ready"
  fi
  exit 0
fi

# Old settings sometimes escaped dollar signs for Bash. Never install a
# broken console login silently.
hash_pattern='^\$6\$(rounds=[0-9]+\$)?[./A-Za-z0-9]{1,16}\$[./A-Za-z0-9]{86}$'
[[ -z ${T3OS_PASSWORD_HASH:-} || $T3OS_PASSWORD_HASH =~ $hash_pattern ]] ||
  fail 'use a SHA-512 crypt hash for T3OS_PASSWORD_HASH with literal $ signs'
user=${T3OS_USER:-$(id -un)}
[[ $user =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || fail "T3OS_USER '$user' is not a valid Linux user name: use a-z, 0-9, _ and -"
# The installer stops on these names (its reserved-usernames file).
case $user in root | admin | backup | games | news | mail | man | list | staff | users | operator | sync | sys | bin | daemon | \
  audio | video | voice | input | proxy | ftp | ssh | sudo | adm | kvm | maas | render | scanner | fuse | bind | nobody)
  fail "Ubuntu reserves the user name '$user'; set T3OS_USER to another name" ;;
esac
# useradd refuses these, and the installer runs useradd after it has erased the disk.
# In the C locale, because useradd accepts U+0080 to U+009F.
if (LC_ALL=C; [[ ${T3OS_NAME:-} == *[:[:cntrl:]]* ]]); then
  fail "T3OS_NAME '$T3OS_NAME' cannot have a colon or a control character, such as a tab or line break"
fi
prefix=${T3OS_HOSTNAME_PREFIX:-t3os}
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
allow_password_ssh=${T3OS_ALLOW_PASSWORD_SSH:-0}
[[ $allow_password_ssh =~ ^(0|1)$ ]] || fail "T3OS_ALLOW_PASSWORD_SSH must be 0 or 1"
# Either variable turns the ping off. An unclear value does too.
ping=1
[[ ${T3OS_INSTALL_PING:-1} == 1 ]] || ping=0
[[ ${DO_NOT_TRACK:-0} =~ ^(0|false)$ ]] || ping=0
zone=${T3OS_TIMEZONE:-$(readlink /etc/localtime 2>/dev/null | sed -n 's|.*zoneinfo/||p' || true)}
zone=${zone:-UTC}
[[ $zone =~ ^[A-Za-z0-9_+/-]+$ ]] || fail "T3OS_TIMEZONE '$zone' is not a time zone name"
# Ubuntu's installer stops at a zone that it does not know. That includes old names, and a Mac
# still uses some, such as Asia/Calcutta. So use today's name for the zone.
tz=/usr/share/zoneinfo
if [[ -r $tz/zone.tab && -r $tz/tzdata.zi ]]; then
  known=$(awk -v z="$zone" 'FILENAME ~ /zone.tab$/ { if ($3 == z) { print z; exit } next }
    $1 == "Z" && $2 == z { print z; exit }
    $1 == "L" && $3 == z { print $2; exit }' $tz/zone.tab $tz/tzdata.zi)
  [[ -n $known ]] || fail "there is no time zone '$zone'. Set T3OS_TIMEZONE to a name such as America/New_York"
  zone=$known
fi
[[ -z ${WIFI_PASS_FILE:-} ]] || WIFI_PASS=$(cat "$WIFI_PASS_FILE")
# The rule of netplan. With any other password, it refuses all network settings on the PC,
# also those for Ethernet.
if [[ -n ${WIFI_SSID:-} && -n ${WIFI_PASS:-} && ! $WIFI_PASS =~ ^[0-9A-Fa-f]{64}$ ]]; then
  bytes=$(printf %s "$WIFI_PASS" | wc -c)
  ((bytes >= 8 && bytes <= 63)) || fail "the Wi-Fi password must have 8 to 63 characters"
fi
[[ -z ${TS_AUTHKEY_FILE:-} ]] || TS_AUTHKEY=$(tr -d '[:space:]' <"$TS_AUTHKEY_FILE")

fetch_iso
fetch_layer
# The staging area contains the same credentials as the finished stick.
mkdir -p "$cache"
chmod 700 "$cache"
rm -rf "$stage"
mkdir -p "$stage/t3os/root/usr/local/share/t3os"
cp -R "$here/root/." "$stage/t3os/root/"
if [[ -n ${T3OS_EXTRA_ROOT:-} ]]; then
  [[ -d $T3OS_EXTRA_ROOT ]] || fail "T3OS_EXTRA_ROOT: there is no directory $T3OS_EXTRA_ROOT"
  cp -R "$T3OS_EXTRA_ROOT/." "$stage/t3os/root/"
fi
find "$stage/t3os/root" -name .DS_Store -exec rm -f {} +
cp "$here/early.sh" "$here/late.sh" "$here/screen.sh" "$stage/t3os/"
# First boot runs this for the dev tools.
cp "$here/install-linux-user.sh" "$stage/t3os/root/usr/local/share/t3os/"
# For the `t3os` command: the doctor, and the guide for a PC that is offline.
guide=$stage/t3os/root/usr/local/share/t3os/guide
cp "$root/bin/t3os-doctor" "$stage/t3os/root/usr/local/bin/"
while read -r _ file _; do
  file=${file%%#*}
  mkdir -p "$guide/$(dirname "$file")"
  cp "$root/$file" "$guide/$file"
done < <(echo "- docs/guide.txt" && grep -v '^#' "$root/docs/guide.txt")
# With VERSION, `t3os guide` knows that this copy is the release and needs no download.
[[ $modified == true ]] || printf 'version=%s\nstage=%s\ncommit=%s\n' "$version" "$release_stage" "$commit" >"$guide/VERSION"
# These are public system files. cp obeys the umask, and a private mode here
# hides user units and tools from the login user on the installed box.
chmod -R u=rwX,go=rX "$stage/t3os/root"

# The setup machine checks this ID over SSH before it sends credentials.
build_id=$(date -u +%Y%m%d-%H%M%S)
echo "$build_id" >"$stage/t3os/build-id"
# The first line of the box's history, see README.md. First boot corrects the time.
printf '{"time":"%s","kind":"install","version":"%s","stage":"%s","commit":"%s","modified":%s,"build":"%s","by":"installer"}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$version" "$release_stage" "$commit" "$modified" "$build_id" >"$stage/t3os/history.jsonl"
release=$(python3 "$here/root/usr/local/lib/t3os/release" "$stage/t3os/history.jsonl")
echo "build: t3os $release"
[[ -z $changes ]] || sed 's/^/build: changed: /' <<<"$changes"

# Who may log in over SSH.
if [[ -n ${SSH_KEYS_FILE:-} ]]; then
  grep -E '^(ssh-|ecdsa-|sk-)' "$SSH_KEYS_FILE" >"$stage/t3os/authorized_keys" || true
  skipped=$(grep -cvE '^(ssh-|ecdsa-|sk-|[[:space:]]*(#|$))' "$SSH_KEYS_FILE" || true)
  [[ ${skipped:-0} == 0 ]] || echo "build: WARNING: skipped $skipped lines of $SSH_KEYS_FILE. Each line must start with the type of the key, without options such as from=" >&2
elif [[ -n ${GITHUB_USER:-} ]]; then
  curl -fsS "https://github.com/$GITHUB_USER.keys" | awk 'NF { print $1, $2 }' >"$stage/t3os/authorized_keys" || true
else
  fail "set GITHUB_USER or SSH_KEYS_FILE, or no one can log in"
fi
grep -q . "$stage/t3os/authorized_keys" ||
  fail "no SSH public keys in ${SSH_KEYS_FILE:-github.com/$GITHUB_USER.keys}. To make a key: ssh-keygen -t ed25519"

# The SSH host key every box from this machine uses (see T3OS_HOME above).
keys=${T3OS_HOME:-$HOME/.config/t3os}
if [[ ! -s $keys/ssh_host_ed25519_key ]]; then
  mkdir -p "$keys" && chmod 700 "$keys"
  ssh-keygen -q -t ed25519 -N "" -C "t3os box" -f "$keys/ssh_host_ed25519_key"
fi
cp "$keys/ssh_host_ed25519_key" "$keys/ssh_host_ed25519_key.pub" "$stage/t3os/"

# Settings the installed box reads from /etc/t3os/settings.
{
  echo "T3OS_TARGET=$target"
  echo "T3OS_USER=$user"
  echo "T3OS_HOSTNAME=${T3OS_HOSTNAME:-}"
  echo "T3OS_HOSTNAME_PREFIX=$prefix"
  echo "T3CODE_CHANNEL=$channel"
  echo "T3OS_DESKTOP=$desktop_mode"
  echo "T3OS_INSTALL_PING=$ping"
  echo "T3OS_LOCK_PASSWORD=$([[ -n ${T3OS_PASSWORD_HASH:-} ]] && echo 0 || echo 1)"
  echo "T3OS_ALLOW_PASSWORD_SSH=$allow_password_ssh"
  [[ -z $wifi_country ]] || echo "WIFI_COUNTRY=$wifi_country"
  [[ $target != pi ]] || echo "PI_PCIE_GEN3=$pi_pcie_gen3"
  [[ $target != pi ]] || echo "PI_ENABLE_UART=$pi_enable_uart"
} >"$stage/t3os/settings"
# Any valid hash when there is none: late.sh locks the password then.
hash=${T3OS_PASSWORD_HASH:-'$6$t3oslocked$U93gyTsCzTbERqNO60rU5PnMWUpYILx2cUWJBeZ0wnRII1qW6Hu/beGK8UmDz0ox0xBFgf8hijKHsNDRkk5y9/'}
python3 - "$here/autoinstall.yaml" "$user" "${T3OS_NAME:-$user}" "$zone" "$hash" \
  >"$stage/autoinstall.yaml" <<'PY'
import json, sys
path, user, name, zone, hash = sys.argv[1:]
text = open(path).read()
# The installer's YAML parser breaks an emoji that is written as two JSON escapes, so
# escape only what YAML rejects or reads as a space, as for the Wi-Fi names below.
escapes = {n: f"\\u{n:04x}" for n in (*range(0x7f, 0xa0), 0xfffe, 0xffff)}
realname = json.dumps(name, ensure_ascii=False).translate(escapes)
for k, v in {"@USER@": json.dumps(user), "@NAME@": realname, "@TIMEZONE@": zone, "@PASSWORD_HASH@": json.dumps(hash)}.items():
    text = text.replace(k, v)
sys.stdout.reconfigure(encoding="utf-8")
print(text, end="")
PY

if [[ -n ${WIFI_SSID:-} ]]; then
  # Apple devices type ’ for ', and routers keep it, so list both spellings.
  python3 - "$WIFI_SSID" 3<<<"${WIFI_PASS:?WIFI_PASS_FILE is required with WIFI_SSID}" \
    >"$stage/t3os/wifi.yaml" <<'PY'
import json, sys
ssid, password = sys.argv[1], open(3).read().rstrip("\n")
names = dict.fromkeys([ssid, ssid.replace("'", "’"), ssid.replace("’", "'")])
# A name has at most 32 bytes, and ’ takes three. One name that is too long would
# make the PC refuse all of its Wi-Fi settings.
names = [name for name in names if len(name.encode()) <= 32] or sys.exit("build: WIFI_SSID is longer than 32 bytes")

# Netplan rejects JSON surrogate pairs. Keep UTF-8 except where YAML rejects a
# character or reads it as a space. t3os feedback also reads these strings as JSON.
escapes = {n: f"\\u{n:04x}" for n in (*range(0x7f, 0xa0), 0xfffe, 0xffff)}

def quote(value):
    return json.dumps(value, ensure_ascii=False).translate(escapes)

def quote_pass(value):
    # Netplan / wpa_supplicant expects a 64-hex raw PSK unquoted when it is not all digits.
    if len(value) == 64 and all(c in "0123456789abcdefABCDEF" for c in value) and not value.isdigit():
        return value
    return quote(value)

print("      access-points:")
for name in names:
    print(f"        {quote(name)}:")
    print(f"          password: {quote_pass(password)}")
PY
fi
# An OAuth secret needs tags and the flags that make its node permanent and
# preapproved. A plain auth key joins as the key's owner, with tags only if set.
if [[ -n ${TS_AUTHKEY:-} ]]; then
  key=$TS_AUTHKEY
  tags=${TS_TAGS:-}
  if [[ $key == tskey-client-* ]]; then
    key="$key?ephemeral=false&preauthorized=true"
    tags=${tags:-tag:box}
  fi
  printf '%s\n' "$key" >"$stage/t3os/tailscale-authkey"
  printf '%s\n' "$tags" >"$stage/t3os/tailscale-tags"
fi

if [[ $target == pi ]]; then
  pi_name=t3os-pi-$version${release_stage:+-$release_stage}-${commit:0:7}
  [[ $modified == false ]] || pi_name+=-modified
  out=${OUT_IMG:-$cache/$pi_name.img}

  mkdir -p "$stage/pi-payload" "$stage/pi-boot"
  # Pack root/ into a tarball so POSIX modes and symlinks survive FAT32 system-boot.
  COPYFILE_DISABLE=1 tar -C "$stage/t3os/root" -czf "$stage/pi-payload/t3os-root.tar.gz" .
  cp "$here/pi-late.sh" "$stage/t3os/settings" "$stage/t3os/build-id" "$stage/t3os/history.jsonl" \
    "$stage/t3os/authorized_keys" "$stage/t3os/ssh_host_ed25519_key" "$stage/t3os/ssh_host_ed25519_key.pub" \
    "$stage/pi-payload/"
  [[ ! -s $stage/t3os/wifi.yaml ]] || cp "$stage/t3os/wifi.yaml" "$stage/pi-payload/"
  [[ ! -s $stage/t3os/tailscale-authkey ]] || cp "$stage/t3os/tailscale-authkey" "$stage/t3os/tailscale-tags" "$stage/pi-payload/"

  printf 'instance-id: t3os-%s\n' "$build_id" >"$stage/pi-boot/meta-data"

  python3 - "$user" "${T3OS_NAME:-$user}" "$zone" "${T3OS_PASSWORD_HASH:-}" "$stage/t3os/authorized_keys" "$allow_password_ssh" \
    >"$stage/pi-boot/user-data" <<'PY'
import json, sys
user, name, zone, pw_hash, keys_path, allow_pw_ssh = sys.argv[1:]
escapes = {n: f"\\u{n:04x}" for n in (*range(0x7f, 0xa0), 0xfffe, 0xffff)}
q = lambda s: json.dumps(s, ensure_ascii=False).translate(escapes)
keys = [line.strip() for line in open(keys_path) if line.strip()]
lines = [
    "#cloud-config",
    "hostname: t3os",
    "manage_etc_hosts: true",
    f"timezone: {q(zone)}",
    f"ssh_pwauth: {'true' if pw_hash and allow_pw_ssh == '1' else 'false'}",
    "disable_root: true",
    "growpart:",
    "  mode: auto",
    "  devices: ['/']",
    "  ignore_growroot_disabled: false",
    "resize_rootfs: true",
    "users:",
    f"  - name: {q(user)}",
    f"    gecos: {q(name)}",
    "    shell: /bin/bash",
    "    groups: [adm, dialout, cdrom, floppy, sudo, audio, dip, video, plugdev, render]",
    '    sudo: "ALL=(ALL) NOPASSWD:ALL"',
    f"    lock_passwd: {'false' if pw_hash else 'true'}",
]
if pw_hash:
    lines.append(f"    passwd: {q(pw_hash)}")
lines.append("    ssh_authorized_keys:")
for key in keys:
    lines.append(f"      - {q(key)}")
lines += [
    "runcmd:",
    "  - [sh, /boot/firmware/t3os/pi-late.sh]",
]
sys.stdout.reconfigure(encoding="utf-8")
print("\n".join(lines))
PY

  python3 - "$stage/t3os/wifi.yaml" "$wifi_country" >"$stage/pi-boot/network-config" <<'PY'
import os, sys
wifi_path, country = sys.argv[1:]
lines = [
    "version: 2",
    "ethernets:",
    "  lan:",
    '    match: {name: "en*"}',
    "    dhcp4: true",
    "    dhcp-identifier: mac",
    "    optional: true",
    "  lan-eth:",
    '    match: {name: "eth*"}',
    "    dhcp4: true",
    "    dhcp-identifier: mac",
    "    optional: true",
]
if os.path.isfile(wifi_path) and os.path.getsize(wifi_path) > 0:
    lines += [
        "wifis:",
        "  wlan0:",
        "    dhcp4: true",
        "    optional: true",
    ]
    if country:
        lines.append(f'    regulatory-domain: "{country}"')
    for raw in open(wifi_path).read().splitlines():
        # Strip the 2-space indent used under `network:` in t3os-wifi.
        lines.append(raw[2:] if raw.startswith("  ") else raw)
print("\n".join(lines))
PY

  [[ -n ${OUT_IMG:-} ]] || rm -f "$cache"/t3os-pi*.img "$cache"/t3os-pi*.img.part
  rm -f "$out" "$out.part"
  umask 077
  echo "build: preparing Raspberry Pi disk image from $(basename "$pi_base")"
  if [[ $pi_base == *.xz ]]; then
    if command -v xz >/dev/null 2>&1; then
      xz -dc "$pi_base" >"$out.part" || { rm -f "$out.part"; fail "could not decompress $pi_base"; }
    else
      python3 -c 'import lzma, shutil, sys
with lzma.open(sys.argv[1], "rb") as src, open(sys.argv[2], "wb") as dst:
    shutil.copyfileobj(src, dst, 4 * 1024 * 1024)' "$pi_base" "$out.part" || { rm -f "$out.part"; fail "could not decompress $pi_base"; }
    fi
  else
    cp "$pi_base" "$out.part" || { rm -f "$out.part"; fail "could not copy $pi_base"; }
  fi

  # Locate partition 1 (system-boot FAT32) byte offset from MBR or GPT without sudo/loop mounts.
  boot_offset=$(python3 - "$out.part" <<'PY'
import struct, sys
with open(sys.argv[1], "rb") as f:
    mbr = f.read(512)
    if len(mbr) < 512 or mbr[510:512] != b"\x55\xaa":
        sys.exit("build: base image has no valid MBR/GPT partition table")
    gpt = False
    for i in range(4):
        off = 446 + i * 16
        ptype = mbr[off + 4]
        lba_start = struct.unpack_from("<I", mbr, off + 8)[0]
        if ptype == 0xEE:
            gpt = True
            break
        if ptype in (0x0B, 0x0C, 0x0E, 0x06, 0xEF) and lba_start > 0:
            print(lba_start * 512)
            sys.exit(0)
    if gpt:
        f.seek(512)
        hdr = f.read(92)
        if hdr[:8] != b"EFI PART":
            sys.exit("build: invalid GPT header in base image")
        part_lba, num_parts, entry_size = struct.unpack_from("<QII", hdr, 72)
        f.seek(part_lba * 512)
        for _ in range(min(num_parts, 128)):
            entry = f.read(entry_size)
            if len(entry) < 56:
                break
            if any(entry[:16]):
                first_lba = struct.unpack_from("<Q", entry, 32)[0]
                if first_lba > 0:
                    print(first_lba * 512)
                    sys.exit(0)
sys.exit("build: could not find FAT boot partition in Raspberry Pi base image")
PY
  ) || { rm -f "$out.part"; exit 1; }

  # Inject cloud-init seed files and /t3os payload into the FAT32 system-boot partition.
  export MTOOLS_SKIP_CHECK=1
  img_spec="$out.part@@$boot_offset"
  mcopy -o -i "$img_spec" "$stage/pi-boot/user-data" "$stage/pi-boot/meta-data" "$stage/pi-boot/network-config" ::/ ||
    { rm -f "$out.part"; fail "could not write cloud-init files to system-boot partition"; }
  mmd -D s -i "$img_spec" ::/t3os 2>/dev/null || true
  mcopy -o -i "$img_spec" "$stage/pi-payload"/* ::/t3os/ ||
    { rm -f "$out.part"; fail "could not write t3os payload to system-boot partition"; }

  # Enable Raspberry Pi hardware watchdog (all Pis) and PCIe (Pi 5/CM5) right from boot 1.
  if mcopy -i "$img_spec" ::/config.txt "$stage/pi-boot/config.txt" 2>/dev/null; then
    if ! grep -Eq '^[[:space:]]*dtparam=watchdog=on' "$stage/pi-boot/config.txt"; then
      printf '\n[all]\ndtparam=watchdog=on\n' >>"$stage/pi-boot/config.txt"
    fi
    if [[ $pi_enable_uart == 1 ]] && ! grep -Eq '^[[:space:]]*enable_uart=1' "$stage/pi-boot/config.txt"; then
      printf '\n[all]\nenable_uart=1\n' >>"$stage/pi-boot/config.txt"
    fi
    if ! grep -Eq '^[[:space:]]*dtparam=pciex1' "$stage/pi-boot/config.txt"; then
      if [[ $pi_pcie_gen3 == 1 ]]; then
        printf '\n[pi5]\ndtparam=pciex1\ndtparam=pciex1_gen=3\n' >>"$stage/pi-boot/config.txt"
      else
        printf '\n[pi5]\ndtparam=pciex1\n' >>"$stage/pi-boot/config.txt"
      fi
    fi
    mcopy -o -i "$img_spec" "$stage/pi-boot/config.txt" ::/config.txt ||
      { rm -f "$out.part"; fail "could not update config.txt on system-boot partition"; }
  fi
  if [[ -n $wifi_country ]]; then
    for cmdline_src in ::/current/cmdline.txt ::/cmdline.txt; do
      if mcopy -i "$img_spec" "$cmdline_src" "$stage/pi-boot/cmdline.txt" 2>/dev/null; then
        if ! grep -q 'cfg80211\.ieee80211_regdom=' "$stage/pi-boot/cmdline.txt"; then
          sed -i.bak "s|$| cfg80211.ieee80211_regdom=$wifi_country|" "$stage/pi-boot/cmdline.txt"
          rm -f "$stage/pi-boot/cmdline.txt.bak"
          mcopy -o -i "$img_spec" "$stage/pi-boot/cmdline.txt" "$cmdline_src" ||
            { rm -f "$out.part"; fail "could not update cmdline.txt on system-boot partition"; }
        fi
        break
      fi
    done
  fi

  mv "$out.part" "$out"

  row() { case $2 in "$HOME"/*) set -- "$1" "~${2#"$HOME"}" ;; esac; printf '  %-16s %s\n' "$1" "$2"; }
  echo
  echo "Copied from this computer to the Raspberry Pi image:"
  row WHAT FROM
  row "Target" "Raspberry Pi (arm64: Pi 3/3+/Zero 2 W, Pi 4/400/CM4, Pi 5/500/CM5)"
  row "Login name" "$user"
  row "SSH public keys" "${SSH_KEYS_FILE:-https://github.com/${GITHUB_USER:-}.keys}"
  echo "  SSH keys that can log in: $(grep -c . "$stage/t3os/authorized_keys")"
  row "SSH host key" "$keys/ssh_host_ed25519_key"
  if [[ -n ${WIFI_SSID:-} ]]; then row "Wi-Fi password" "${WIFI_PASS_FILE:-WIFI_PASS}"; fi
  if [[ -n ${TS_AUTHKEY:-} ]]; then row "Tailscale key" "${TS_AUTHKEY_FILE:-TS_AUTHKEY}"; fi
  if [[ -n ${T3OS_PASSWORD_HASH:-} ]]; then row "Password hash" T3OS_PASSWORD_HASH; fi
  echo
  if ((ping)); then
    echo "After the install, the Pi sends one anonymous \"install completed\" ping. T3OS_INSTALL_PING=0 turns it off."
  else
    echo "The Pi does not send the \"install completed\" ping."
  fi
  echo "built $out: t3os $release (build $build_id)"
  echo "Next: flash this image to your Raspberry Pi's SD card / USB SSD / NVMe from this computer:"
  echo "  stick/flash.sh <disk>    (e.g. disk4 on macOS, sdb or mmcblk0 on Linux)"
  exit 0
fi

# The newest kernel from Ubuntu 26.10 (Linux 7.3), for new drivers such as the
# MT7902 Wi-Fi. Canonical signs it, so Secure Boot works. late.sh installs it,
# so a box whose only network is such a card still gets online at first boot.
# The package layer has this kernel too, so then the stick needs no copy.
# Keep this until 26.04's HWE-edge kernel reaches 7.3.
archive=https://archive.ubuntu.com/ubuntu
# Package index for one suite and component, cached as $cache/<suite>-<component>-Packages.
packages() {
  index=$cache/$1-$2-Packages
  curl -fsS "$archive/dists/$1/$2/binary-amd64/Packages.gz" | gzip -dc >"$index"
}
field() { awk -v RS= -v p="$1" '$0 ~ "(^|\n)Package: " p "\n"' "$index" | sed -n "s/^$2: //p" | head -n 1; }
# Downloads a package from the current index into the stick's debs/, checked against the index.
fetch() {
  local path file
  path=$(field "$1" Filename)
  file=$cache/debs/$(basename "$path")
  [[ -s $file ]] || { curl -fsS -o "$file.part" "$archive/$path" && mv "$file.part" "$file"; }
  echo "$(field "$1" SHA512)  $file" | check_sha 512
  cp "$file" "$stage/t3os/debs/"
}
if [[ -z $layer ]]; then
  mkdir -p "$cache/debs" "$stage/t3os/debs"
  # From -updates: the release-day 7.3.0-9 panics when an MT7925 Wi-Fi card resets.
  packages stonking-updates main
  # The image, its modules, and every linux-main-modules-* package (zfs,
  # v4l2loopback, ...), which the modules package depends on.
  kernel=$(field linux-image-generic Depends | tr ',' '\n' |
    grep -oE 'linux-(image|modules|main-modules-[a-z0-9]+)-[0-9][^ ]*')
  for pkg in $kernel; do fetch "$pkg"; done
  [[ $kernel == *linux-image-* && $kernel == *linux-modules-* ]] ||
    fail "no kernel image or modules in linux-image-generic"
fi

# The menu starts the install by itself only when the internal disks are empty.
title=${release/ (/, }
python3 - "$here/grub.cfg" "${EXTRA_CMDLINE:-}" "${title%)}" >"$stage/grub.cfg" <<'PY'
import sys
print(open(sys.argv[1]).read().replace("@EXTRA_CMDLINE@", sys.argv[2]).replace("@RELEASE@", sys.argv[3]), end="")
PY

maps=(-map "$stage/autoinstall.yaml" /autoinstall.yaml
  -map "$stage/t3os" /t3os
  -map "$stage/grub.cfg" /boot/grub/grub.cfg)
# Ubuntu's installer copies the layers in the name of this file, one on top of the other:
# ubuntu-server-minimal, ubuntu-server, and then ours.
if [[ -n $layer ]]; then
  echo "build: package layer: $layer"
  xorriso -osirrox on -indev "$base" -extract /casper/install-sources.yaml "$stage/ubuntu-sources.yaml"
  python3 - "$stage/ubuntu-sources.yaml" >"$stage/install-sources.yaml" <<'PY'
import sys
text = open(sys.argv[1]).read()
old, new = "path: ubuntu-server-minimal.ubuntu-server.squashfs\n", "path: ubuntu-server-minimal.ubuntu-server.t3os.squashfs\n"
if text.count(old) != 1:
    sys.exit("build: this Ubuntu ISO does not have the layers that the package layer needs")
print(text.replace(old, new), end="")
PY
  maps+=(-map "$layer" /casper/ubuntu-server-minimal.ubuntu-server.t3os.squashfs
    -map "$stage/install-sources.yaml" /casper/install-sources.yaml)
else
  echo "build: no package layer: the PC downloads all packages at its first start"
fi

# Keep one ISO, so flash.sh cannot write an old one. Each is 3 to 4 GB and has secrets.
[[ -n ${OUT_ISO:-} ]] || rm -f "$cache"/t3os*.iso "$cache"/t3os*.iso.part
rm -f "$out" "$out.part"
umask 077
# It gets its name when it is complete, so flash.sh never writes half an ISO.
xorriso -indev "$base" -outdev "$out.part" \
  "${maps[@]}" \
  -boot_image any replay || { rm -f "$out.part"; fail "could not write the ISO. See the error above"; }
mv "$out.part" "$out"

# What leaves this computer. The rest, such as the Codex login, is in the plan of
# setup/PLAYBOOK.md.
row() { case $2 in "$HOME"/*) set -- "$1" "~${2#"$HOME"}" ;; esac; printf '  %-16s %s\n' "$1" "$2"; }
echo
echo "Copied from this computer to the USB drive, and from there to the PC:"
row WHAT FROM
row "Login name" "$user"
row "SSH public keys" "${SSH_KEYS_FILE:-https://github.com/${GITHUB_USER:-}.keys}"
echo "  SSH keys that can log in: $(grep -c . "$stage/t3os/authorized_keys")"
row "SSH host key" "$keys/ssh_host_ed25519_key"
if [[ -n ${WIFI_SSID:-} ]]; then row "Wi-Fi password" "${WIFI_PASS_FILE:-WIFI_PASS}"; fi
if [[ -n ${TS_AUTHKEY:-} ]]; then row "Tailscale key" "${TS_AUTHKEY_FILE:-TS_AUTHKEY}"; fi
if [[ -n ${T3OS_PASSWORD_HASH:-} ]]; then row "Password hash" T3OS_PASSWORD_HASH; fi
echo
if ((ping)); then
  echo "After the install, the PC sends one anonymous \"install completed\" ping. T3OS_INSTALL_PING=0 turns it off."
else
  echo "The PC does not send the \"install completed\" ping."
fi
echo "built $out: t3os $release (build $build_id)"
