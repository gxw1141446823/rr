#!/usr/bin/env bash
#
# Convert an upstream RR release image into a pure-UEFI GPT image.
#
# - MBR -> GPT (existing partition layout preserved)
# - RR1  -> EFI System Partition (FAT32, ESP GUID)
# - RR2/RR3 -> Linux filesystem GUID
#
# Usage: build-gpt-image.sh [upstream-tag]
#
set -euo pipefail

TAG="${1:-26.9.0}"
WORK="${GITHUB_WORKSPACE:-/tmp/rr-gpt}"
DIST="$WORK/dist"
mkdir -p "$WORK" "$DIST"
cd "$WORK"

ESP_GUID="C12A7328-8F1F-11D2-9A0B-00A0C93EC93B"
LINUX_GUID="0FC63DAF-8483-4772-8E79-3D69D8477DE4"

echo "==> [1/6] Download upstream RR ${TAG} image"
curl -fL --retry 3 -o rr.img.zip \
  "https://github.com/RROrg/rr/releases/download/${TAG}/rr-${TAG}.img.zip"
unzip -o -q rr.img.zip
IMG="$(ls -1 *.img | head -1)"
echo "    image: $IMG ($(du -h "$IMG" | cut -f1))"

echo "==> [2/6] Map partitions by filesystem label"
LOOP="$(sudo losetup -f)"
sudo losetup -P "$LOOP" "$IMG"
sleep 1
declare -A BY_LABEL
for node in "${LOOP}"p*; do
  [ -e "$node" ] || continue
  n="${node##*p}"
  lbl="$(blkid -o value -s LABEL "$node" || true)"
  BY_LABEL["$lbl"]="$n"
  echo "    partition $n = ${lbl:-<none>}"
done
sudo losetup -d "$LOOP"

echo "==> [3/6] Convert MBR -> GPT (layout preserved)"
if sgdisk -p "$IMG" 2>/dev/null | grep -qi "GUID\|GPT"; then
  echo "    already GPT, skip conversion"
else
  sgdisk -g "$IMG"
fi

echo "==> [4/6] Assign GPT type GUIDs"
if [ -n "${BY_LABEL[RR1]:-}" ]; then
  sgdisk -t "${BY_LABEL[RR1]}:${ESP_GUID}" "$IMG"
  echo "    RR1 -> ESP ($ESP_GUID)"
fi
for l in RR2 RR3; do
  if [ -n "${BY_LABEL[$l]:-}" ]; then
    sgdisk -t "${BY_LABEL[$l]}:${LINUX_GUID}" "$IMG"
    echo "    $l -> Linux ($LINUX_GUID)"
  fi
done

echo "==> [5/6] Verify ESP"
sgdisk -p "$IMG"

LOOP="$(sudo losetup -f)"
sudo losetup -P "$LOOP" "$IMG"
sleep 1
P1="${LOOP}p${BY_LABEL[RR1]}"
FSTYPE="$(blkid -o value -s TYPE "$P1")"
echo "    RR1 filesystem: $FSTYPE"
if [ "$FSTYPE" != "vfat" ]; then
  echo "ERROR: RR1 is not a vfat/FAT32 partition"
  sudo losetup -d "$LOOP"
  exit 1
fi

mkdir -p /tmp/esp
sudo mount -o ro "$P1" /tmp/esp
echo "    ESP /EFI/BOOT:"
ls -l /tmp/esp/EFI/BOOT/
if [ ! -f /tmp/esp/EFI/BOOT/BOOTX64.EFI ]; then
  echo "ERROR: /EFI/BOOT/BOOTX64.EFI missing"
  sudo umount /tmp/esp || true
  sudo losetup -d "$LOOP"
  exit 1
fi
sudo umount /tmp/esp
sudo losetup -d "$LOOP"

echo "==> [6/6] Repack"
OUT="$DIST/rr-gpt-${TAG}.img.zip"
rm -f "$OUT"
( cd "$WORK" && zip -q -r "$OUT" "$IMG" )
echo "    package: $OUT ($(du -h "$OUT" | cut -f1))"
