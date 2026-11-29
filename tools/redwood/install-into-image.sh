#!/bin/bash
# Add the ported dipper GPU userspace to an existing raw iOS root image.
#
#   sudo tools/redwood/install-into-image.sh ROOT.img
#
# ROOT.img must be the raw HFS+ image (convert an Android sparse image with simg2img first).
# The image is mounted read-write for the duration; nothing here touches a device.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
IMG=${1:?usage: install-into-image.sh ROOT.img}
[[ $(id -u) -eq 0 ]] || { echo "needs root (sudo)" >&2; exit 1; }
[[ -f $IMG ]] || { echo "no such image: $IMG" >&2; exit 1; }

for f in libOSMesa.8.dylib libredwood-gl.dylib gl_test; do
	[[ -f $HERE/out/$f ]] || { echo "missing $HERE/out/$f; run tools/redwood/build-gl.sh" >&2; exit 1; }
done

# An image pulled from the device is the whole userdata partition (48 GiB) with a
# 16 GiB HFS+ volume inside it, and its alternate volume header can be zeroed;
# image-volume.sh reports the volume size and repairs that header.
vol_bytes=$("$HERE/image-volume.sh" "$IMG") || { echo "$IMG is not an HFS+ image" >&2; exit 1; }

mnt=$(mktemp -d)
trap 'umount "$mnt" 2>/dev/null || true; rmdir "$mnt" 2>/dev/null || true' EXIT
# force: mount read-write even when the volume carries the software-lock bit (0x8000),
# which the pulled iOS root images do.
mount -t hfsplus -o rw,force,loop,sizelimit="$vol_bytes" "$IMG" "$mnt"

install -d -o 0 -g 0 "$mnt/redwood/lib" "$mnt/usr/local/bin" "$mnt/System/Library/LaunchDaemons"
install -m 0644 -o 0 -g 0 "$HERE/out/libOSMesa.8.dylib" "$mnt/redwood/lib/libOSMesa.8.dylib"
install -m 0644 -o 0 -g 0 "$HERE/out/libredwood-gl.dylib" "$mnt/redwood/lib/libredwood-gl.dylib"
install -m 0755 -o 0 -g 0 "$HERE/out/gl_test" "$mnt/usr/local/bin/gl_test"
# Stock launchd on this port scans /System/Library/LaunchDaemons, not /Library/LaunchDaemons
# (tools/install-daemons-systemdir.sh).
install -m 0644 -o 0 -g 0 "$HERE/gltest.plist" "$mnt/System/Library/LaunchDaemons/org.redwood.gltest.plist"

sync
umount "$mnt"
trap - EXIT
rmdir "$mnt"
echo "installed into $IMG:"
echo "  /redwood/lib/libOSMesa.8.dylib"
echo "  /redwood/lib/libredwood-gl.dylib"
echo "  /usr/local/bin/gl_test"
echo "  /System/Library/LaunchDaemons/org.redwood.gltest.plist"
echo "boot with adreno=9 zap=1 gpuhold=1; result is in the persistent log and /tmp/gl_test.ppm"
