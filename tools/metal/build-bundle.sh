#!/bin/bash
# Build HakiosMetal.bundle: HakiOS's _MTLDevice for this port, adapted to the XZ3
# (patches/hakios-xz3.patch). Metal's discovery opens it after the kernel publishes
# MetalPluginName = HakiosMetal and MetalPluginClassName = HakiosMetalDevice on its
# IOAcceleratorES (xnu/patches/0175 and 0177).
#
#   tools/metal/build-bundle.sh         -> tools/metal/out/HakiosMetal.bundle
#
# The bundle loads /redwood/lib/libredwood-air.dylib (build-air.sh) with dlopen and asks it
# for everything that needs the compiler, so this executable needs no Mesa headers.
set -e
HAKIOS_REPO=https://github.com/oosexgang/hakios-xnu-kernel.git
HAKIOS_SHA=62e09f850f1f713192228cb9031da256033ede93

HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
SDK=${IOS_SDK:-$HOME/ios-sdk/iPhoneOS16.5.sdk}
CC=${CC:-clang}
TARGET=${IOS_TARGET:-arm64-apple-ios16.0}
B=${METAL_BUNDLE_BUILD:-$HERE/build/bundle}
OUT=$HERE/out
[ -f "$SDK/usr/lib/libSystem.tbd" ] || { echo "build-bundle.sh: no SDK at $SDK (set IOS_SDK)" >&2; exit 1; }
LLVM_AS=${LLVM_AS:-$(command -v llvm-as)} || { echo "build-bundle.sh: llvm-as is needed" >&2; exit 1; }
LDID=$(command -v ldid) || { echo "build-bundle.sh: ldid is needed" >&2; exit 1; }

mkdir -p "$B" "$OUT"
cd "$B"

if [ ! -d hakios/.git ] || [ "$(git -C hakios rev-parse HEAD 2>/dev/null)" != "$HAKIOS_SHA" ]; then
	rm -rf hakios
	git init -q hakios
	git -C hakios remote add origin "$HAKIOS_REPO"
	git -C hakios fetch -q --depth 1 origin "$HAKIOS_SHA"
	git -C hakios checkout -q FETCH_HEAD
fi
git -C hakios checkout -q -- .
patch -s --no-backup-if-mismatch -p1 -d hakios < "$HERE/patches/hakios-xz3.patch"

SRC=hakios/components/metal/src
USRC=hakios/userland/userland/src

# rw_null_air.h: the driver's stand-in fragment shader as AIR, assembled from src/rw_null.ll.
# The Mac build compiled rw_null.metal with Apple's Metal compiler, which Linux has not got.
"$LLVM_AS" -o rw_null.bc "$SRC/rw_null.ll"
python3 - rw_null.bc rw_null_air.h <<'PY'
import sys
b = open(sys.argv[1], 'rb').read()
rows = [', '.join('0x%02x' % x for x in b[i:i + 16]) for i in range(0, len(b), 16)]
with open(sys.argv[2], 'w') as f:
    f.write('/* made from src/rw_null.ll by tools/metal/build-bundle.sh: not edited, not committed */\n')
    f.write('static const unsigned char rw_null_air[] = {\n\t' + ',\n\t'.join(rows) + '\n};\n')
    f.write('static const unsigned int rw_null_air_len = %d;\n' % len(b))
PY

rm -rf "$OUT/HakiosMetal.bundle"
mkdir -p "$OUT/HakiosMetal.bundle"
METAL=(-framework Foundation -framework IOKit -framework Metal -framework IOSurface -lobjc)
"$CC" -target "$TARGET" -isysroot "$SDK" -O1 -fuse-ld=lld -Wl,-fixup_chains \
	-bundle "${METAL[@]}" -I "$B" -o "$OUT/HakiosMetal.bundle/HakiosMetal" \
	"$SRC/metal_driver.m" "$USRC/drawable.m"
cp "$SRC/metal_plugin.plist" "$OUT/HakiosMetal.bundle/Info.plist"

# Plain arm64, as this port's userland is: the cpusubtype rewrite to arm64e in HakiOS's
# mk-metal-linux.sh exists for its arm64e processes and would misdescribe this executable.
"$LDID" -S "$OUT/HakiosMetal.bundle/HakiosMetal"
echo "build-bundle.sh: $OUT/HakiosMetal.bundle ($(stat -c %s "$OUT/HakiosMetal.bundle/HakiosMetal") bytes)"
