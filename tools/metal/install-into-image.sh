#!/bin/bash
# Install the Metal userspace into a raw iOS root image: libredwood-air.dylib and
# HakiosMetal.bundle. Nothing here touches a device.
#
#   sudo tools/metal/install-into-image.sh ROOT.img
#
# ROOT.img is the raw HFS+ image (convert an Android sparse image with simg2img first); the
# volume is mounted read-write for the duration and the alternate volume header is repaired
# if a pull zeroed it (tools/redwood/image-volume.sh).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
IMG=${1:?usage: install-into-image.sh ROOT.img}
[[ $(id -u) -eq 0 ]] || { echo "needs root (sudo)" >&2; exit 1; }
[[ -f $IMG ]] || { echo "no such image: $IMG" >&2; exit 1; }
[[ -f $HERE/out/libredwood-air.dylib ]] || {
	echo "missing $HERE/out/libredwood-air.dylib; run tools/metal/build-air.sh" >&2; exit 1; }
[[ -f $HERE/out/HakiosMetal.bundle/HakiosMetal ]] || {
	echo "missing $HERE/out/HakiosMetal.bundle; run tools/metal/build-bundle.sh" >&2; exit 1; }

vol_bytes=$("$HERE/../redwood/image-volume.sh" "$IMG") || { echo "$IMG is not an HFS+ image" >&2; exit 1; }

mnt=$(mktemp -d)
trap 'umount "$mnt" 2>/dev/null || true; rmdir "$mnt" 2>/dev/null || true' EXIT
# force: mount read-write even when the volume carries the software-lock bit (0x8000).
mount -t hfsplus -o rw,force,loop,sizelimit="$vol_bytes" "$IMG" "$mnt"

install -d -o 0 -g 0 "$mnt/redwood/lib"
install -m 0755 -o 0 -g 0 "$HERE/out/libredwood-air.dylib" "$mnt/redwood/lib/libredwood-air.dylib"

rm -rf "$mnt/System/Library/Extensions/HakiosMetal.bundle"
install -d -o 0 -g 0 "$mnt/System/Library/Extensions/HakiosMetal.bundle"
install -m 0755 -o 0 -g 0 "$HERE/out/HakiosMetal.bundle/HakiosMetal" \
	"$mnt/System/Library/Extensions/HakiosMetal.bundle/HakiosMetal"
install -m 0644 -o 0 -g 0 "$HERE/out/HakiosMetal.bundle/Info.plist" \
	"$mnt/System/Library/Extensions/HakiosMetal.bundle/Info.plist"
sync
echo "installed libredwood-air.dylib and HakiosMetal.bundle into $IMG"
