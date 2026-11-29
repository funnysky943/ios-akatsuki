#!/bin/bash
# Put the GPU test LaunchDaemons where this port's launchd will actually load them.
#
# launchd does not scan /System/Library/LaunchDaemons: it loads the pre-built
# dictionary in /System/Library/xpc/launchd.plist (boot arg
# launchd_unsecure_cache=1 skips its detached .sig). So installing a plist is
# not enough -- each job also has to be added to that dictionary. This script
# writes the plists and then adds them to the cache.
#
#   sudo tools/install-daemons-systemdir.sh /home/sky/ios16-root-test.img
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
img=${1:?usage: install-daemons-systemdir.sh IMAGE}
[[ -f $img ]] || { echo "no such image: $img" >&2; exit 1; }
[[ $(id -u) -eq 0 ]] || { echo "needs root (sudo)" >&2; exit 1; }

vol_bytes=$("$here/tools/redwood/image-volume.sh" "$img") || { echo "$img is not an HFS+ image" >&2; exit 1; }

work=$(mktemp -d)
trap 'umount "$work/m" 2>/dev/null || true; rm -rf "$work"' EXIT
mkdir -p "$work/m"
mount -t hfsplus -o rw,force,loop,sizelimit="$vol_bytes" "$img" "$work/m"

for triple in "gputest.plist:org.sweet.gputest.plist:/usr/local/bin/sweetgputest" \
              "iokittest.plist:org.sweet.iokittest.plist:/usr/local/bin/sweet-iokit-test"; do
	IFS=: read -r src_name dst_name program <<<"$triple"
	src=$here/tools/$src_name
	dst=$work/m/System/Library/LaunchDaemons/$dst_name
	install -m 0644 -o 0 -g 0 "$src" "$dst"
	ls -l "$dst"
	python3 "$here/tools/redwood/launchd-cache.py" \
		"$work/m/System/Library/xpc/launchd.plist" "/System/Library/LaunchDaemons/$dst_name" "$program"
done

sync
umount "$work/m"
echo "image updated: $img"
echo "flash the raw image directly (fastboot accepts it):"
echo "  fastboot flash userdata '$img'"
