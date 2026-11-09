#!/usr/bin/env bash
# Write a raw SD-card image to a whole disk.
# Usage: scripts/flash-sd.sh <image.img[.zst]> <whole-disk>
#
# The pi5 input shipped this as part of its `pi5-image` CLI until v0.2.0; the
# guards that matter (never a partition, never the internal disk, never the
# disk backing /) are kept here so `task flash` stays as safe as it was.
set -euo pipefail

die() {
  echo "flash-sd: $*" >&2
  exit 1
}

log() {
  echo "flash-sd: $*" >&2
}

[ "$#" -eq 2 ] || die "usage: $0 <image.img[.zst]> <whole-disk>"
img="$1"
disk="$2"

[ -f "$img" ] || die "no such image: $img"
[ -e "$disk" ] || die "no such device: $disk"

sudo=""
if [ "$(id -u)" -ne 0 ]; then
  sudo="sudo"
fi

is_compressed() {
  case "$1" in
    *.zst) return 0 ;;
    *) return 1 ;;
  esac
}

image_size_bytes() {
  if is_compressed "$img"; then
    command -v zstd >/dev/null 2>&1 || die "zstd is required for .zst images"
    zstd -lv "$img" 2>/dev/null |
      awk -F'[()]' '/Decompressed Size:/ { split($2, a, " "); if (a[1] ~ /^[0-9]+$/) { print a[1]; exit } }'
  else
    wc -c <"$img" | tr -d '[:space:]'
  fi
}

device_size_bytes() {
  case "$(uname -s)" in
    Darwin) diskutil info -plist "$disk" 2>/dev/null | plutil -extract Size raw -o - - 2>/dev/null ;;
    Linux) lsblk -bdno SIZE "$disk" 2>/dev/null ;;
  esac
}

check_image_fits() {
  local image_bytes device_bytes
  image_bytes=$(image_size_bytes 2>/dev/null || true)
  device_bytes=$(device_size_bytes 2>/dev/null || true)

  case "$image_bytes" in
    '' | *[!0-9]*) image_bytes="" ;;
  esac
  case "$device_bytes" in
    '' | *[!0-9]*) device_bytes="" ;;
  esac

  if [ -z "$image_bytes" ] || [ -z "$device_bytes" ]; then
    log "warning: could not determine image/device size; skipping size preflight"
    return 0
  fi
  if [ "$image_bytes" -gt "$device_bytes" ]; then
    die "image is $image_bytes bytes but $disk is only $device_bytes bytes"
  fi
  log "image $image_bytes bytes, target $device_bytes bytes"
}

write_disk() {
  local -a progress=()
  if [ "$(uname -s)" = "Linux" ] && dd --version >/dev/null 2>&1; then
    progress=(status=progress)
  fi

  if is_compressed "$img"; then
    zstd -dc "$img" | $sudo dd of="$disk" bs=4M conv=fsync "${progress[@]}"
  else
    $sudo dd if="$img" of="$disk" bs=4M conv=fsync "${progress[@]}"
  fi
  sync
}

normalize_darwin_disk() {
  local root_src root_whole root_stores root_store target_disk info
  case "$disk" in
    /dev/disk[0-9]*) disk="/dev/r${disk#/dev/}" ;;
    /dev/rdisk[0-9]*) ;;
    *) die "on macOS DISK must look like /dev/rdisk4 or /dev/disk4 (got: $disk)" ;;
  esac

  [[ "$disk" =~ ^/dev/rdisk[0-9]+$ ]] || die "refusing to write a partition or non-whole disk: $disk"
  [ -e "$disk" ] || die "no such disk: $disk"

  target_disk="disk${disk#/dev/rdisk}"
  info=$(diskutil info "$disk" 2>/dev/null || true)
  [ -n "$info" ] || die "diskutil cannot inspect $disk"
  if printf '%s\n' "$info" | grep -q 'Virtual:.*Yes'; then
    die "refusing to write $disk: it is a synthesized/virtual disk, not a physical device"
  fi

  # /dev/disk0 is the internal boot device on Apple Silicon. df(1) reports the
  # synthesized APFS container, not the physical disk behind it, so the root
  # check alone would miss it.
  if [ "$target_disk" = "disk0" ]; then
    die "refusing to write $disk: it is the internal system disk"
  fi

  # Resolve the physical disk(s) backing /. On Apple Silicon / is a volume on
  # a synthesized APFS container whose physical store is e.g. disk0s2.
  root_src=$(df -P / | awk 'NR==2 {print $1}')
  root_whole=$(printf '%s\n' "$root_src" | sed -E 's#^/dev/r?(disk[0-9]+).*#\1#')
  root_stores=$(diskutil info "/dev/$root_whole" 2>/dev/null | awk -F': *' '/APFS Physical Store/ {print $2}')
  if [ -z "$root_stores" ]; then
    if [ "$root_whole" = "$target_disk" ]; then
      die "refusing to write $disk: it backs the running system"
    fi
  else
    while IFS= read -r root_store; do
      [ -n "$root_store" ] || continue
      root_whole=$(printf '%s\n' "$root_store" | sed -E 's#^(disk[0-9]+).*#\1#')
      if [ "$root_whole" = "$target_disk" ]; then
        die "refusing to write $disk: it backs the running system"
      fi
    done <<<"$root_stores"
  fi
}

normalize_linux_disk() {
  local real target_name target_type root_src root_real src mnt src_real
  [ -b "$disk" ] || die "not a block device: $disk"
  real=$(readlink -f "$disk")
  target_name=$(basename "$real")

  # A partition, LVM LV, RAID member, or loop device is not a flash target.
  target_type=$(lsblk -dno TYPE "$real" 2>/dev/null || true)
  [ "$target_type" = "disk" ] || die "refusing $disk: lsblk type '${target_type:-unknown}' is not a whole disk"

  root_src=$(awk '$2 == "/" { print $1; exit }' /proc/mounts)
  root_real=$(readlink -f "$root_src" 2>/dev/null || printf '%s' "$root_src")
  case "$root_real" in
    "$real" | "$real"[0-9]* | "$real"p[0-9]*) die "refusing to write $disk: it backs /" ;;
  esac

  # lsblk -s walks LVM/RAID/device-mapper parents, so a root filesystem on
  # /dev/mapper/... is caught even though /proc/mounts never names the disk.
  while read -r src mnt _; do
    src_real=$(readlink -f "$src" 2>/dev/null || printf '%s' "$src")
    case "$src_real" in
      "$real" | "$real"[0-9]* | "$real"p[0-9]*) die "refusing to write $disk: $src is mounted at $mnt" ;;
    esac
    if lsblk -s -l -no NAME "$src_real" 2>/dev/null | grep -Fqx "$target_name"; then
      die "refusing to write $disk: it backs $src (mounted at $mnt)"
    fi
  done </proc/mounts

  if [ -r /proc/swaps ]; then
    while read -r src _; do
      [ -n "$src" ] || continue
      [ "$src" = "Filename" ] && continue
      src_real=$(readlink -f "$src" 2>/dev/null || printf '%s' "$src")
      case "$src_real" in
        "$real" | "$real"[0-9]* | "$real"p[0-9]*) die "refusing to write $disk: $src is active swap" ;;
      esac
      if lsblk -s -l -no NAME "$src_real" 2>/dev/null | grep -Fqx "$target_name"; then
        die "refusing to write $disk: it backs active swap ($src)"
      fi
    done </proc/swaps
  fi
}

case "$(uname -s)" in
  Darwin)
    normalize_darwin_disk
    check_image_fits
    log "unmounting $disk"
    diskutil unmountDisk "$disk" >/dev/null
    write_disk
    log "ejecting $disk"
    diskutil eject "$disk" >/dev/null
    ;;
  Linux)
    normalize_linux_disk
    check_image_fits
    write_disk
    ;;
  *)
    die "unsupported platform: $(uname -s)"
    ;;
esac

log "wrote $img to $disk"
