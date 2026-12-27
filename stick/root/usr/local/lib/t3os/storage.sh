#!/bin/bash
# Sourced by t3os-firstboot. Only allocate from the volume group that holds /.
# Leave other disks alone, even when the user chose ERASE. Another disk can have an
# ubuntu-vg of its own, from an older Ubuntu or t3os. The installer then calls the
# new group ubuntu-vg-1.
vg_gib() {
  vgs --noheadings --nosuffix --units b -o "$1" "$vg" | awk '{print int($1 / 1073741824)}'
}

make_swap() {
  local ram disk size
  ram=$(awk '/^MemTotal/ { print int($2 / 1048576 + 0.99) }' /proc/meminfo)
  disk=$(vg_gib vg_size)
  size=$((ram > 32 ? ram : 32))
  # On a small disk, /home needs the space more. The doctor has the same rule.
  ((size <= disk / 8)) || size=$((disk / 8))
  lvs "$vg/swap" &>/dev/null || lvcreate -y -n swap -L "${size}g" "$vg"
  [[ $(blkid -s TYPE -o value "/dev/$vg/swap") == swap ]] || mkswap -L swap "/dev/$vg/swap"
}

# On a retry the LV can already exist, even if the next mkfs or mount failed.
make_data_volumes() {
  local size free
  lvs "$vg/home" &>/dev/null && return 0
  free=$(vg_gib vg_free)
  # T3 Code's data gets a quarter of the space, 32 to 128 GiB, so a full /home
  # cannot stop its database. A small disk has one volume.
  if ((free >= 64)) && ! lvs "$vg/t3" &>/dev/null; then
    size=$((free / 4))
    ((size >= 32)) || size=32
    ((size <= 128)) || size=128
    lvcreate -y -n t3 -L "${size}g" "$vg"
  fi
  lvcreate -y -n home -l 100%FREE "$vg"
}

# nofail keeps SSH available for repairs. Order the mounts before the
# lingering user manager, which starts T3 Code without waiting for a login.
mount_storage() {
  local source=$1 target=$2 type=$3 opts=$4
  # An unmounted directory belongs to root. A missing mount must not
  # silently start a second database.
  [[ -d $target ]] || mkdir -m 700 "$target"
  grep -Fq " $target " /etc/fstab ||
    echo "$source $target $type $opts,nofail,x-systemd.before=user@$uid.service 0 0" >>/etc/fstab
  mountpoint -q "$target" || mount "$target"
}

# Non-LVM storage for Raspberry Pi (SD card, USB SSD, NVMe, eMMC): expand the
# root partition if unallocated space remains, enable compressed zram swap
# (critical on 512 MB - 4 GB Pis and reduces SD card wear), and create an
# adaptive disk swapfile at lower priority than zram.
pi_swap_gib() {
  local ram_mib=$1 disk_gib=$2 target cap
  if ((ram_mib <= 2048)); then
    target=$((disk_gib >= 32 ? 4 : 2))
  else
    local ram_gib=$(((ram_mib + 1023) / 1024))
    target=$((ram_gib > 4 ? ram_gib : 4))
    ((target <= 16)) || target=16
  fi
  cap=$((disk_gib / 8))
  ((cap >= 1)) || cap=$((disk_gib >= 8 ? 1 : 0))
  ((target <= cap)) || target=$cap
  echo "$target"
}

pi_setup_zram() {
  local ram_mib=$1 zram_mib
  # On <= 2 GB RAM boards (Pi 3+, Zero 2 W, Pi 4 1/2GB), allow up to 100% RAM
  # in compressed zram (~3:1 ratio). On >= 4 GB boards, 50% capped at 4 GiB.
  if ((ram_mib <= 2048)); then
    zram_mib=$ram_mib
  else
    zram_mib=$((ram_mib / 2))
    ((zram_mib <= 4096)) || zram_mib=4096
  fi
  mkdir -p /etc/systemd
  cat >/etc/systemd/zram-generator.conf <<EOF
[zram0]
zram-size = ${zram_mib}
compression-algorithm = zstd
swap-priority = 100
EOF
  # Activate immediately during first boot before heavy package/tool installs.
  if [[ ! -e /dev/zram0 ]] && modprobe zram 2>/dev/null; then
    local dev
    dev=$(zramctl --find --size "${zram_mib}M" --algorithm zstd 2>/dev/null ||
      zramctl --find --size "${zram_mib}M" 2>/dev/null || true)
    if [[ -n $dev ]]; then
      mkswap -L zram "$dev" >/dev/null 2>&1 && swapon -p 100 "$dev" 2>/dev/null || true
    fi
  fi
}

pi_storage() {
  local root_dev disk_dev part_num ram_mib disk_gib swap_gib
  root_dev=$(findmnt -no SOURCE / || true)
  # Ensure the root partition uses the full SD card / SSD / NVMe.
  if [[ -n $root_dev ]] && command -v growpart >/dev/null 2>&1; then
    disk_dev=$(lsblk -no PKNAME "$root_dev" 2>/dev/null | head -n 1 || true)
    part_num=$(cat "/sys/class/block/${root_dev#/dev/}/partition" 2>/dev/null || true)
    if [[ -n $disk_dev && -n $part_num ]]; then
      growpart "/dev/$disk_dev" "$part_num" >/dev/null 2>&1 || true
      resize2fs "$root_dev" >/dev/null 2>&1 || true
    fi
  fi

  ram_mib=$(awk '/^MemTotal/ { print int($2 / 1024) }' /proc/meminfo)
  disk_gib=$(df -BG --output=size / | awk 'NR==2 { gsub(/G/, ""); print int($1) }')

  pi_setup_zram "$ram_mib"

  swap_gib=$(pi_swap_gib "$ram_mib" "$disk_gib")
  if ((swap_gib > 0)) && [[ ! -s /swap.img ]]; then
    fallocate -l "${swap_gib}G" /swap.img 2>/dev/null ||
      dd if=/dev/zero of=/swap.img bs=1M count="$((swap_gib * 1024))" status=none
    chmod 600 /swap.img
    mkswap -L swap /swap.img
  fi
  if [[ -s /swap.img ]]; then
    grep -q '^/swap\.img ' /etc/fstab || echo '/swap.img none swap sw,pri=10 0 0' >>/etc/fstab
  fi

  # Reduce SD card write amplification on root ext4 if noatime is not set yet.
  if [[ -f /etc/fstab ]] && awk '$2 == "/" && $3 == "ext4" && $4 !~ /noatime/ { found=1 } END { exit !found }' /etc/fstab; then
    sed -i -E 's|^([^#[:space:]]+[[:space:]]+/[[:space:]]+ext4[[:space:]]+)([^[:space:]]+)|\1\2,noatime|' /etc/fstab
  fi

  systemctl daemon-reload
  swapon -a || true
}

storage() {
  local vg home=/home/${user:?} d tmp uid
  vg=$(lvs --noheadings -o vg_name "$(findmnt -no SOURCE /)" 2>/dev/null | tr -d ' ' || true)
  if [[ -z $vg ]]; then
    pi_storage
    return 0
  fi
  uid=$(id -u "$user")
  make_swap
  make_data_volumes
  grep -q "^/dev/$vg/swap " /etc/fstab || echo "/dev/$vg/swap none swap sw 0 0" >>/etc/fstab

  # /home is one XFS volume with no mounts between repos, worktrees and package
  # caches, because hard links do not work across mounts. The copy that stays
  # on the root volume keeps SSH working if this mount fails.
  [[ $(blkid -s TYPE -o value "/dev/$vg/home") == xfs ]] || mkfs.xfs -m reflink=1 -L home "/dev/$vg/home"
  if ! mountpoint -q /home; then
    tmp=$(mktemp -d)
    mount "/dev/$vg/home" "$tmp"
    cp -a /home/. "$tmp/"
    umount "$tmp"
    rmdir "$tmp"
  fi
  mount_storage "/dev/$vg/home" /home xfs noatime

  # T3 Code makes its update backups with reflinks, so the database and the
  # backups (runtime/db-backup) share this volume.
  if lvs "$vg/t3" &>/dev/null; then
    [[ $(blkid -s TYPE -o value "/dev/$vg/t3") == xfs ]] || mkfs.xfs -m reflink=1 -L t3 "/dev/$vg/t3"
    mount_storage "/dev/$vg/t3" /var/lib/t3 xfs noatime
    install -d -m 700 -o "$user" -g "$user" "$home/.t3"
    for d in userdata runtime; do
      # Never hide data. Only an empty folder can be from an interrupted setup.
      mountpoint -q "$home/.t3/$d" || [[ ! -e $home/.t3/$d ]] || rmdir "$home/.t3/$d"
      install -d -m 700 -o "$user" -g "$user" "/var/lib/t3/$d"
      mount_storage "/var/lib/t3/$d" "$home/.t3/$d" none bind,x-systemd.requires=/var/lib/t3
    done
  fi
  systemctl daemon-reload
  swapon -a
}
