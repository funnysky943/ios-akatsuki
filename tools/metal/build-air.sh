#!/bin/bash
# Build libredwood-air.dylib: the Metal compiler/command library the HakiosMetal driver
# dlopens at /redwood/lib/libredwood-air.dylib.
#
#   tools/metal/build-air.sh            -> tools/metal/out/libredwood-air.dylib
#
# It is HakiOS's AIR front end (Mesa's NIR and the freedreno driver underneath it) on the
# current Mesa release, with the XZ3's own libdrm stand-in (tools/redwood/mesa/redwood-drm,
# service SweetAdreno630, IOSurface request 0x71). Nothing of HakiOS's kernel is built here;
# only its userspace library, and components/metal/tools/mesa26/darwin.patch is the whole of
# how Mesa is made to build without DRM.
#
# Cross-compiles from Linux with clang + ld64.lld and the iPhoneOS 16.5 SDK.
set -e
VERSION=26.2.5
SHA256=794b3d1729075dae7ebd47c7283b7ca0cdb5dec668f7f11cc0a5d82f6138a0a5
HAKIOS_REPO=https://github.com/oosexgang/hakios-xnu-kernel.git
HAKIOS_SHA=62e09f850f1f713192228cb9031da256033ede93

HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
SDK=${IOS_SDK:-$HOME/ios-sdk/iPhoneOS16.5.sdk}
CC=${CC:-clang}
CXX=${CXX:-clang++}
TARGET=${IOS_TARGET:-arm64-apple-ios16.0}
B=${METAL_AIR_BUILD:-$HERE/build/air}
OUT=$HERE/out
[ -f "$SDK/usr/lib/libSystem.tbd" ] || { echo "build-air.sh: no SDK at $SDK (set IOS_SDK)" >&2; exit 1; }
command -v meson >/dev/null && command -v ninja >/dev/null || {
	echo "build-air.sh: meson and ninja are needed" >&2; exit 1; }
IDTOOL=$(command -v install_name_tool || command -v llvm-install-name-tool) || {
	echo "build-air.sh: no install_name_tool or llvm-install-name-tool" >&2; exit 1; }

mkdir -p "$B" "$OUT"
cd "$B"

# HakiOS's userspace, at the one commit this port was tested against. Fetched, never vendored.
if [ ! -d hakios/.git ] || [ "$(git -C hakios rev-parse HEAD 2>/dev/null)" != "$HAKIOS_SHA" ]; then
	rm -rf hakios
	git init -q hakios
	git -C hakios remote add origin "$HAKIOS_REPO"
	git -C hakios fetch -q --depth 1 origin "$HAKIOS_SHA"
	git -C hakios checkout -q FETCH_HEAD
fi
[ "$(git -C hakios rev-parse HEAD)" = "$HAKIOS_SHA" ] || {
	echo "build-air.sh: HakiOS is not at $HAKIOS_SHA" >&2; exit 1; }
# Re-checkout so a previous run's patch cannot be applied twice.
git -C hakios checkout -q -- .
patch -s --no-backup-if-mismatch -p1 -d hakios < "$HERE/patches/hakios-xz3.patch"

# Mesa: release archive + HakiOS's darwin.patch. When either changes the tree is thrown away.
PATCHES=$(cat "$HERE/patches/hakios-xz3.patch" "$ROOT"/tools/redwood/mesa/redwood-drm/* \
	hakios/components/metal/tools/mesa26/darwin.patch 2>/dev/null | sha256sum | cut -d' ' -f1)
if [ ! -d mesa-$VERSION ] || [ "$(cat mesa-$VERSION/.metal-patches 2>/dev/null)" != "$PATCHES" ]; then
	[ -f mesa-$VERSION.tar.xz ] || curl -sL --fail -o mesa-$VERSION.tar.xz \
		https://archive.mesa3d.org/mesa-$VERSION.tar.xz
	echo "$SHA256  mesa-$VERSION.tar.xz" | sha256sum -c --quiet
	rm -rf mesa-$VERSION build-*
	tar xJf mesa-$VERSION.tar.xz
	patch -s --no-backup-if-mismatch -d mesa-$VERSION -p1 \
		< "$B/hakios/components/metal/tools/mesa26/darwin.patch"
	echo "$PATCHES" > mesa-$VERSION/.metal-patches
fi

# Ours, kept in this repository: the AIR front end and the libdrm stand-in. HakiOS's
# darwin.patch calls hakios_drm_*, so the XZ3 shim is staged under those names.
rm -rf mesa-$VERSION/src/compiler/air mesa-$VERSION/src/darwin-drm
cp -r hakios/components/metal/tools/mesa/air mesa-$VERSION/src/compiler/air
cp -r "$ROOT/tools/redwood/mesa/redwood-drm" mesa-$VERSION/src/darwin-drm
mv mesa-$VERSION/src/darwin-drm/redwood_drm.c mesa-$VERSION/src/darwin-drm/darwin_drm.c
sed -i 's/redwood_drm_/hakios_drm_/g; s/REDWOOD_GPU_/HAKIOS_GPU_/g; s/struct redwood_drm_surface/struct hakios_drm_surface/g' \
	mesa-$VERSION/src/darwin-drm/darwin_drm.c mesa-$VERSION/src/darwin-drm/xf86drm.h

if [ ! -x venv/bin/python3 ]; then
	python3 -m venv venv
	venv/bin/pip -q install meson mako pyyaml packaging
fi
# Mesa's custom commands run python3 from PATH; the venv one has mako.
export PATH=$B/venv/bin:$PATH

cat > cross.ini <<INI
[binaries]
c = ['$CC', '-target', '$TARGET', '-isysroot', '$SDK', '-fuse-ld=lld', '-Qunused-arguments']
cpp = ['$CXX', '-target', '$TARGET', '-isysroot', '$SDK', '-fuse-ld=lld', '-fuse-cxa-atexit', '-Qunused-arguments']
objc = ['$CC', '-target', '$TARGET', '-isysroot', '$SDK', '-fuse-ld=lld', '-Qunused-arguments']
ar = 'llvm-ar'
ranlib = 'llvm-ranlib'
strip = 'llvm-strip'
pkg-config = 'false'

[host_machine]
system = 'darwin'
subsystem = 'ios'
cpu_family = 'aarch64'
cpu = 'arm64'
endian = 'little'

[properties]
needs_exe_wrapper = true

[built-in options]
# Meson's cc.has_header_symbol('time.h', 'struct timespec') answers NO when cross-compiling,
# so Mesa defines its own struct timespec and collides with the SDK's. The SDK has it.
c_args = ['-DHAVE_STRUCT_TIMESPEC']
cpp_args = ['-DHAVE_STRUCT_TIMESPEC']
INI

BUILD=build-air
if [ ! -f "$BUILD/build.ninja" ]; then
	meson setup "$BUILD" mesa-$VERSION --cross-file cross.ini --wrap-mode=nofallback \
		--prefix=/redwood --libdir=lib --buildtype=release -Db_ndebug=true \
		-Dplatforms= -Dgallium-drivers=softpipe,freedreno -Dfreedreno-kmds=msm \
		-Dvulkan-drivers= -Dglx=disabled -Degl=disabled -Dgbm=disabled -Dllvm=disabled \
		-Dgles1=disabled -Dgles2=disabled -Dopengl=false -Dzstd=disabled \
		-Dxmlconfig=disabled -Dexpat=disabled -Dshader-cache=disabled \
		-Dvalgrind=disabled -Dlibunwind=disabled -Dglvnd=disabled -Dvideo-codecs= \
		-Dtools= -Dgallium-va=disabled -Dlmsensors=disabled -Dbuild-tests=false \
		> meson-setup.log
fi

ninja -C "$BUILD" src/gallium/drivers/freedreno/libhakios-air.dylib > ninja.log

llvm-strip -x -o "$OUT/libredwood-air.dylib" \
	"$BUILD/src/gallium/drivers/freedreno/libhakios-air.dylib"
"$IDTOOL" -id /redwood/lib/libredwood-air.dylib "$OUT/libredwood-air.dylib"
if command -v ldid >/dev/null; then
	ldid -S "$OUT/libredwood-air.dylib"
elif command -v codesign >/dev/null; then
	codesign -s - "$OUT/libredwood-air.dylib"
fi
echo "build-air.sh: $OUT/libredwood-air.dylib ($(stat -c %s "$OUT/libredwood-air.dylib") bytes)"
