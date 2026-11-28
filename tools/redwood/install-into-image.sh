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

# An image pulled from the device is the whole userdata partition (48 GiB), but the
# HFS+ volume inside it is only the first 16 GiB. The Linux hfsplus driver looks for
# the alternate volume header at the end of the *device*, so limit the loop device to
# the volume size from the primary header. A pull can also have that alternate header
# zeroed (Apple's HFS+ only needs it in fsck; Linux's refuses to mount without it):
# copy the primary header there, which is what fsck_hfs would write.
vol_bytes=$(python3 - "$IMG" <<'PY'
import struct, sys
p = sys.argv[1]
with open(p, 'r+b') as f:
    f.seek(1024)
    vh = f.read(512)
    if vh[:2] not in (b'H+', b'HX'):
        sys.exit(1)
    attrs = struct.unpack('>I', vh[4:8])[0]
    bs, tb = struct.unpack('>II', vh[40:48])
    vol = bs * tb
    f.seek(vol - 1024)
    if f.read(2) not in (b'H+', b'HX'):
        f.seek(vol - 1024)
        f.write(vh)
        sys.stderr.write("install-into-image.sh: wrote the missing alternate volume header\n")
    if not attrs & 0x100:
        sys.stderr.write("install-into-image.sh: warning: volume was not cleanly unmounted; "
                         "the phone will replay its journal on boot. Run\n"
                         "  fsck.hfsplus -f -y IMAGE\n"
                         "first if that matters.\n")
    print(vol)
PY
) || { echo "$IMG is not an HFS+ image" >&2; exit 1; }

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
