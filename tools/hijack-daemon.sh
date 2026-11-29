#!/bin/bash
# Point a stock RunAtLoad LaunchDaemon at one of our tools.
#
# Why: this port's launchd never starts newly added daemons. It does not scan
# /System/Library/LaunchDaemons at boot; it loads the pre-built dictionary in
# /System/Library/xpc/launchd.plist, which maps every job plist path to its
# parsed contents. A job that is not in that dictionary is invisible, and
# editing a job's plist on disk alone has no effect. So this script rewrites
# both: the plist file, and that job's entry in the cache (adding the entry if
# the job is not cached yet). It is enough to have one of the two picked up.
#
# com.apple.DumpPanic is a good target: RunAtLoad, no Mach service, and losing
# the stock crash reporter costs nothing during bring-up. com.apple.BlueTool
# does not work -- it is an on-demand Mach service without RunAtLoad.
#
#   sudo tools/hijack-daemon.sh IMAGE com.apple.DumpPanic /usr/local/bin/gl_test
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
img=${1:?usage: hijack-daemon.sh IMAGE LABEL PROGRAM}
label=${2:?label}
prog=${3:?program}

[[ -f $img ]] || { echo "no such image: $img" >&2; exit 1; }
[[ $(id -u) -eq 0 ]] || { echo "needs root (sudo)" >&2; exit 1; }

vol_bytes=$("$HERE/redwood/image-volume.sh" "$img") || { echo "$img is not an HFS+ image" >&2; exit 1; }

work=$(mktemp -d)
trap 'umount "$work/m" 2>/dev/null || true; rm -rf "$work"' EXIT
mkdir -p "$work/m"
# See tools/redwood/install-into-image.sh: the loop device must end at the end of
# the HFS+ volume, not at the end of the 48 GiB userdata partition.
mount -t hfsplus -o rw,force,loop,sizelimit="$vol_bytes" "$img" "$work/m"

d=$work/m/System/Library/LaunchDaemons
plist=$d/$label.plist
[[ -f $plist ]] || { echo "no $label.plist" >&2; exit 1; }
[[ -f $plist.orig ]] || cp -p "$plist" "$plist.orig"

cat > "$work/hijack.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$label</string>
	<key>ProgramArguments</key>
	<array>
		<string>$prog</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>ProcessType</key>
	<string>Interactive</string>
	<key>EnablePressuredExit</key>
	<false/>
	<key>StandardOutPath</key>
	<string>/dev/console</string>
	<key>StandardErrorPath</key>
	<string>/dev/console</string>
</dict>
</plist>
PLIST

install -m 0644 -o 0 -g 0 "$work/hijack.plist" "$plist"

# The authoritative copy: launchd loads this dictionary, not the directory.
cache=$work/m/System/Library/xpc/launchd.plist
if [[ -f $cache ]]; then
	[[ -f $cache.orig ]] || cp -p "$cache" "$cache.orig"
	python3 "$HERE/redwood/launchd-cache.py" "$cache" "/System/Library/LaunchDaemons/$label.plist" "$prog"
else
	echo "hijack-daemon.sh: no $cache; launchd will have to read the plist" >&2
fi

ls -l "$plist"
sync
umount "$work/m"
echo "image updated: $img ($label -> $prog, originals kept as .orig)"
