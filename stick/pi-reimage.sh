#!/usr/bin/env bash
# Stages a fresh Ubuntu 26.04 t3os-pi disk image (.img.xz) into RAM
# (/run/initramfs) on a running Raspberry Pi so that systemd-shutdown flashes
# the Pi's own boot disk (/dev/mmcblk0, /dev/nvme0n1, or /dev/sda) cleanly at
# reboot — no SD card removal required.
#
#   sudo stick/pi-reimage.sh <t3os-pi.img.xz> [--sha256 <hex>] [--target /dev/mmcblk0] [--reboot]
#
# Requires:
#   - 64-bit Linux on the Raspberry Pi with systemd-shutdown /run/initramfs support
#   - Enough free RAM to hold the compressed .img.xz plus ~512 MiB headroom
#     (works on 4 GB+ Pis: Pi 4 4/8GB, Pi 400, CM4, Pi 5 4/8/16GB, Pi 500, CM5)
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
fail() { echo "pi-reimage: $*" >&2; exit 1; }

img=""
expected_sha=""
target=""
reboot_now=0
while (($#)); do
  case $1 in
    --sha256) shift; expected_sha=${1:?--sha256 needs a hex digest} ;;
    --target) shift; target=${1:?--target needs a block device} ;;
    --reboot) reboot_now=1 ;;
    -h | --help)
      sed -n '2,12s/^# \{0,1\}//p' "$0"
      exit 0
      ;;
    -*) fail "unknown option '$1'" ;;
    *) [[ -z $img ]] || fail "unexpected argument '$1'"; img=$1 ;;
  esac
  shift
done

[[ -n $img && -s $img ]] || fail "give a compressed .img.xz file: pi-reimage.sh <t3os-pi.img.xz>"
[[ $(id -u) -eq 0 ]] || fail "run as root (sudo)"
[[ $(uname -s) == Linux ]] || fail "runs on Linux (the Raspberry Pi itself)"

# Auto-detect the whole boot disk backing / if --target was not specified.
if [[ -z $target ]]; then
  root_src=$(findmnt -no SOURCE /)
  pk=$(lsblk -no PKNAME "$root_src" | head -n 1)
  [[ -n $pk && -b /dev/$pk ]] || fail "could not detect root disk from $root_src; pass --target /dev/..."
  target="/dev/$pk"
fi
[[ -b $target ]] || fail "target $target is not a block device"

# Verify systemd-shutdown supports pivoting to /run/initramfs/shutdown.
sd_shutdown=$(command -v /lib/systemd/systemd-shutdown || command -v /usr/lib/systemd/systemd-shutdown || true)
[[ -x $sd_shutdown ]] || fail "systemd-shutdown not found"
grep -qa '/run/initramfs/shutdown' "$sd_shutdown" || fail "systemd-shutdown lacks /run/initramfs/shutdown support"

# Verify tools needed in the RAM shutdown rootfs.
for tool in sh xz dd sync umount mount swapoff sleep awk sort reboot; do
  command -v "$tool" >/dev/null 2>&1 || fail "missing required tool: $tool"
done

# Verify SHA-256 of source image before touching RAM.
img_bytes=$(stat -c %s "$img")
img_mib=$(((img_bytes + 1048575) / 1048576))
if [[ -n $expected_sha ]]; then
  echo "pi-reimage: verifying source SHA-256 ($img_mib MiB)..."
  echo "$expected_sha  $img" | sha256sum -c --quiet || fail "source image SHA-256 mismatch"
else
  expected_sha=$(sha256sum "$img" | awk '{ print $1 }')
fi

# Check available RAM (need image size + 512 MiB headroom).
avail_mib=$(awk '/^MemAvailable:/ { print int($2 / 1024) }' /proc/meminfo)
need_mib=$((img_mib + 512))
((avail_mib >= need_mib)) ||
  fail "not enough free RAM: have ${avail_mib} MiB available, need ${need_mib} MiB (stop heavy services first)"

# Mount a dedicated tmpfs at /run/initramfs large enough for the image + tools.
tmpfs_mib=$((img_mib + 256))
umount /run/initramfs 2>/dev/null || true
mkdir -p /run/initramfs
mount -t tmpfs -o "size=${tmpfs_mib}M,mode=0755" tmpfs /run/initramfs
cleanup() {
  echo "pi-reimage: staging failed; cleaning up /run/initramfs (disk untouched)" >&2
  umount -l /run/initramfs 2>/dev/null || true
}
trap cleanup ERR

mkdir -p /run/initramfs/{bin,sbin,usr/bin,usr/sbin,lib,usr/lib,oldroot,proc,sys,dev,tmp}

# Copy a binary and all of its shared libraries into /run/initramfs.
copy_with_libs() {
  local bin=$1 real
  real=$(readlink -f "$bin")
  install -D -m 755 "$real" "/run/initramfs$bin"
  ldd "$real" 2>/dev/null | awk '
    /=> \// { print $3 }
    /^[[:space:]]*\// { print $1 }
  ' | while IFS= read -r lib; do
    [[ -e $lib ]] || continue
    local dir
    dir=$(dirname "$lib")
    mkdir -p "/run/initramfs$dir"
    if [[ ! -e /run/initramfs$lib ]]; then
      cp -L "$lib" "/run/initramfs$lib"
    fi
  done
}

# Prefer dash or busybox for /bin/sh; also provide all required utilities.
sh_bin=$(command -v dash || command -v sh)
copy_with_libs "$sh_bin"
ln -sf "$sh_bin" /run/initramfs/bin/sh
for tool in xz dd sync umount mount swapoff sleep awk sort reboot cat; do
  bin=$(command -v "$tool")
  copy_with_libs "$bin"
done

echo "pi-reimage: copying $img ($img_mib MiB) into RAM (/run/initramfs)..."
cp "$img" /run/initramfs/t3os-pi.img.xz
echo "pi-reimage: verifying RAM copy SHA-256..."
echo "$expected_sha  /run/initramfs/t3os-pi.img.xz" | sha256sum -c --quiet || fail "RAM copy SHA-256 mismatch"

# Verify every required tool runs cleanly inside the isolated RAM chroot BEFORE arming shutdown.
echo "pi-reimage: self-testing RAM shutdown rootfs via chroot..."
chroot /run/initramfs /bin/sh -eu -c '
  export PATH=/usr/sbin:/usr/bin:/sbin:/bin
  xz --version >/dev/null
  dd --version >/dev/null
  umount --version >/dev/null
  awk --version >/dev/null 2>&1 || echo ok | awk "{print}" >/dev/null
  sort --version >/dev/null
  test -s /t3os-pi.img.xz
' || fail "chroot self-test failed"

cat >/run/initramfs/shutdown <<EOF
#!/bin/sh
# Executed by PID 1 systemd-shutdown after pivoting / into /run/initramfs (RAM).
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
mount -t proc proc /proc 2>/dev/null || true
mount -t sysfs sysfs /sys 2>/dev/null || true
mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
exec >/dev/tty1 2>&1 || true

echo ""
echo "================================================================"
echo "  t3os-pi: flashing fresh Ubuntu 26.04 image to ${target}"
echo "  DO NOT UNPLUG POWER!"
echo "================================================================"
swapoff -a 2>/dev/null || true

# Unmount everything under /oldroot (deepest first).
for m in \$(awk '\$2 ~ /^\\/oldroot/ { print \$2 }' /proc/mounts | sort -r); do
  umount "\$m" 2>/dev/null || umount -l "\$m" 2>/dev/null || true
done
sync
sleep 1

echo "t3os-pi: writing image..."
# Bound dirty page cache so streaming a 4+ GB image from RAM never OOMs on 4 GB Pis.
echo 16777216 >/proc/sys/vm/dirty_bytes 2>/dev/null || true
xz -dc /t3os-pi.img.xz | dd of="${target}" bs=4M oflag=direct conv=fsync 2>/dev/null || \
  xz -dc /t3os-pi.img.xz | dd of="${target}" bs=4M conv=fsync
sync
echo 3 >/proc/sys/vm/drop_caches 2>/dev/null || true
sync

echo "================================================================"
echo "  t3os-pi: flash complete! Rebooting into fresh Ubuntu 26.04..."
echo "================================================================"
sleep 2
echo 1 >/proc/sys/kernel/sysrq 2>/dev/null || true
echo b >/proc/sysrq-trigger 2>/dev/null || reboot -f
EOF
chmod 755 /run/initramfs/shutdown
trap - ERR

echo "pi-reimage: ARMED. /run/initramfs/shutdown will flash ${target} (${img_mib} MiB compressed) on reboot."
if ((reboot_now)); then
  echo "pi-reimage: rebooting now..."
  systemctl reboot
else
  echo "Run 'sudo reboot' when ready."
fi
