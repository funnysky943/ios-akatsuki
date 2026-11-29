#!/bin/bash
# Print the byte size of the HFS+ volume inside a raw image, and repair the
# alternate volume header if the image is missing it.
#
#   tools/redwood/image-volume.sh ROOT.img
#
# Why this exists: an image pulled from the phone is the whole userdata
# partition (48 GiB), but the HFS+ volume inside it is only 16 GiB. Linux's
# hfsplus driver looks for the alternate volume header at the end of the
# *device*, so callers must mount the loop device with sizelimit=$(this).
# A pull can also have the alternate header zeroed (Apple's HFS+ only needs it
# in fsck; Linux's refuses to mount without it), so copy the primary header
# there, which is what fsck_hfs would write.
set -euo pipefail
img=${1:?usage: image-volume.sh ROOT.img}
[[ -f $img ]] || { echo "no such image: $img" >&2; exit 1; }

python3 - "$img" <<'PY'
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
        sys.stderr.write("image-volume.sh: wrote the missing alternate volume header\n")
    if not attrs & 0x100:
        sys.stderr.write("image-volume.sh: warning: volume was not cleanly unmounted; "
                         "the phone will replay its journal on boot. Run\n"
                         "  fsck.hfsplus -f -y IMAGE\n"
                         "first if that matters.\n")
    print(vol)
PY
