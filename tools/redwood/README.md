# Redwood userspace GPU stack (ported to the XZ3)

This directory is the graphics subset of [youzjuzi/dipper-xnu](https://github.com/youzjuzi/dipper-xnu)
(`5fcd752`), adapted to the Sony Xperia XZ3 (`akatsuki`) and to this tree's
`SweetAdreno630` IOKit user client.

It is **userspace only**. The XZ3 kernel already has the Adreno 630 driver
(`xnu/patches/0099`–`0164`); this directory supplies the missing OpenGL ES
implementation behind `EAGLContext` so CoreAnimation can use the GPU instead of
its software renderer.

## What is here

| Path | Origin | Purpose |
| --- | --- | --- |
| `src/eagl.c` | dipper-xnu `userland/src/eagl.c` | OpenGL ES implementation behind `EAGLContext` |
| `src/gl_osmesa.c`, `src/redwood_gl.h` | same | adapter from `eagl.c` to Mesa's OSMesa |
| `src/mkeagl.py`, `src/eagl_slots.txt` | dipper-xnu `userland/` | builds the OpenGLES dispatch table from `getMacroContextPrivate` |
| `src/gl_test.c` | dipper-xnu `userland/src/gl_test.c` | standalone renderer/readback probe; writes `/tmp/gl_test.ppm` |
| `mesa/*.patch` | dipper-xnu `tools/mesa/` | Mesa 25.0.7 patches: freedreno without DRM/KMS, OSMesa ES profile, ir3 fixes |
| `mesa/redwood-drm/` | dipper-xnu `tools/mesa/redwood-drm/` | libdrm stand-in; forwards DRM ioctls to `SweetAdreno630` |
| `mesa/air/` | dipper-xnu `tools/mesa/air/` | optional AIR → NIR → ir3 frontend (Metal path) |
| `mk-mesa.sh` | dipper-xnu `tools/mk-mesa.sh` | Linux cross-build of Mesa |
| `build-gl.sh` | new | links `libredwood-gl.dylib` and `gl_test` |
| `install-into-image.sh` | new | installs the three outputs into a raw HFS+ root image |
| `gltest.plist` | new | LaunchDaemon that runs `gl_test` once at boot |

## XZ3 deltas from dipper

- Service `RedwoodGPU` → `SweetAdreno630`.
- IOSurface request `0x7e` + `struct redwood_surface` → `0x71` +
  `struct sweet_gpu_surface_bo` (`iokit/Kernel/arm/SweetAdrenoABI.h`).
- BO mapping uses `kIOMapWriteCombineCache`, matching the XZ3 client.
- `gl_test` does not try to put a buffer on the panel; it leaves a PPM in
  `/tmp` because the XZ3 window server owns the only scanout path.
- The `eagl_slots.txt` table is from **iOS 16.5 (20F66)**. It was cross-checked
  against the **iOS 16.7.16 (20H392)** dispatch layout of
  `~/ios-sailfish/tools/sweetgl/ios-dispatch.txt` (a 20H392 port with working
  GPU acceleration): all 409 entries sit at the same index; 395 differ only in
  an `ARB`/`EXT`/`APPLE` alias, 13 are alias pairs of the same implementation
  (`glDeleteProgram`/`glDeleteObjectARB`, `gliNoop`, …), and one 20F66 slot
  (`glGetTexLevelParameterfv`) is a gap in the 20H392 scan. The table is
  therefore valid for 20H392 as it is; see "20H392 status" below.

## Build status (verified 2026-11-28, Linux x86_64)

`mk-mesa.sh` + `build-gl.sh` complete with clang 23.1.3, `ld64.lld`, Mesa
25.0.7, `DRIVERS=softpipe,freedreno` and the iPhoneOS 16.5 SDK:

| Output | Size | Notes |
| --- | --- | --- |
| `out/libOSMesa.8.dylib` | 14.3 MiB | arm64 iOS 16.5 Mach-O, 1296 `gl*` exports, id `/redwood/lib/libOSMesa.8.dylib`, ad-hoc signed |
| `out/libredwood-gl.dylib` | 516 KiB | arm64 iOS 16.5, EAGL shim, links `/redwood/lib/libOSMesa.8.dylib`, ad-hoc signed |
| `out/gl_test` | 52 KiB | arm64 iOS 16.5, links `/redwood/lib/libOSMesa.8.dylib`, ad-hoc signed |

`mkeagl.py` reports `409 entries: 356 passed on, 30 by hand, 23 without a
function in the library`.


## Host build

The build is Linux-only and never touches the phone.

```sh
export IOS_SDK=$HOME/ios-sdk/iPhoneOS16.5.sdk   # default; the XZ3 root is 16.7.16
tools/redwood/mk-mesa.sh                       # Mesa -> tools/redwood/build/mesa/out
tools/redwood/build-gl.sh                      # -> tools/redwood/out/{libOSMesa.8.dylib,libredwood-gl.dylib,gl_test}
```

`mk-mesa.sh` downloads Mesa 25.0.7 from `archive.mesa3d.org` (SHA-256 checked)
and creates a Python venv for Meson. `build-gl.sh` uses the host `clang` +
`ld64.lld` and the iPhoneOS SDK; the tools are `llvm-ar`, `llvm-ranlib`,
`llvm-strip`, `llvm-nm`, `llvm-install-name-tool` (or cctools'
`install_name_tool`) and `ldid` (or `codesign`) for the ad-hoc signature.

Two Linux-only fixes are in the scripts, not in Mesa:

- `-Qunused-arguments` in the Meson cross-file. `-fuse-ld=lld` sits in the
  compiler command so link probes use lld, but Meson compiles header probes
  with `-c` and `-Werror=unused-command-line-argument`; without the flag every
  header probe (`dlfcn.h` included) looks missing.
- `llvm-strip` drops the code signature, so `mk-mesa.sh` re-signs the stripped
  `libOSMesa.8.dylib` with `ldid -S`.


## Device test (user flashes manually)

Use the raw test root `/home/sky/ios16-root-test.img`: a 48 GiB file (exactly the
`userdata` partition size) holding a 16 GiB **case-sensitive HFS+** (`HFSX`)
volume, 3.8 GiB free, `SystemVersion.plist` = 16.7.16 / 20H392. The volume is
cleanly unmounted (`0x100` set in its volume-header attributes).

`/run/media/sky/Windows/fixed-backup.img` is a live pull of the device's
`userdata` and is **not** the target; it was not cleanly unmounted, so its
journal is still pending. `/run/media/sky/Windows/ios16root.simg` is the same
kind of pull as an Android sparse image (48 GiB raw, 12560748 blocks).

A pull can be missing the HFS+ **alternate volume header** (Apple's HFS+ only
uses it in fsck; Linux's hfsplus driver refuses to mount without it) and is
larger than the volume it contains. `install-into-image.sh` handles both: it
reads `blockSize * totalBlocks` from the primary header, copies the primary
header to `volume_size - 1024` if that alternate header is zeroed, and mounts
the loop device with `sizelimit=` set to the volume size. `fsck.hfsplus -f -y`
on such an image also writes the alternate header and repairs the minor
volume-header damage that the pull left behind.

`install-into-image.sh` modifies a raw image, never the phone:

```sh
sudo tools/redwood/install-into-image.sh /home/sky/ios16-root-test.img
```

It installs:

- `/redwood/lib/libOSMesa.8.dylib`
- `/redwood/lib/libredwood-gl.dylib`
- `/usr/local/bin/gl_test`
- `/System/Library/LaunchDaemons/org.redwood.gltest.plist`

A job plist on disk is not enough. iOS 16's launchd does **not** scan
`/System/Library/LaunchDaemons`: it loads the pre-built dictionary in
`/System/Library/xpc/launchd.plist`, whose `LaunchDaemons` key maps every job
plist path to its parsed contents. The boot arg `launchd_unsecure_cache=1`
lets it use that file without the detached `.sig` (see `NOTES.md`, patch
0039). A job that is not in that dictionary is never started — which is why
`org.redwood.gltest.plist` never ran, even though it was in the image and in
the on-device catalog.

Two ways to get a job started:

- add it to the dictionary with `tools/redwood/launchd-cache.py CACHE JOB.plist
  PROGRAM`, or
- repoint a job that is already in it, which is what this port does:

```sh
sudo tools/hijack-daemon.sh /home/sky/ios16-root-test.img com.apple.DumpPanic /usr/local/bin/gl_test
```

`hijack-daemon.sh` rewrites the plist file *and* that job's cache entry (and
keeps `.orig` copies of both). `com.apple.DumpPanic` is a good target:
`RunAtLoad`, no Mach service, no `_PanicOnCrash`, so losing the stock crash
reporter costs nothing. `com.apple.BlueTool` does not work: it is an on-demand
Mach service and launchd never runs it at boot.

Flash the modified raw image (fastboot accepts raw; no `simg2img` needed):

```sh
fastboot flash userdata /home/sky/ios16-root-test.img
```

Boot with `adreno=9 zap=1 gpuhold=1` (the GPU kernel bring-up). The probe must
run as an ordinary daemon, not from `/sbin/launchd`, which has no GPU
user-client rights. Check the persistent kernel log for `gl_test:` lines and
pull `/tmp/gl_test.ppm`.

For a software control run, set `GALLIUM_DRIVER=softpipe` in the daemon's
environment (`EnvironmentVariables` in the plist). If softpipe renders and
freedreno does not, the build is good and the kernel ABI or the GPU bring-up is
the problem.

## 20H392 status and backboardd injection (next step)

`gl_test` needs no dispatch table: it calls OSMesa directly. Injecting
`libredwood-gl.dylib` into `backboardd` needs three things, in this order:

1. **AMFI dyld policy.** This kernel's `sweet_amfi` policy
   (`xnu/patches/0025`, `0035`) implements only `mpo_vnode_check_signature`.
   dyld asks AMFI which dyld flags it may honour; with no `mpo_policy_syscall`
   the answer is `ENOPOLICY`, which dyld treats as "allow nothing", so
   `DYLD_INSERT_LIBRARIES` is ignored. Port
   `~/ios-sailfish/xnu/patches/0139-sailfish-amfi-dyld-policy.patch` (returns
   `0x7b`: `@path`s, path variables, fallbacks, print variables, failed
   insertions and interposing).
2. **Deliver the variable.** Either port sailfish's `sweetenv` boot-arg
   (`0104` + `0163`) or add `EnvironmentVariables` /
   `DYLD_INSERT_LIBRARIES=/redwood/lib/libredwood-gl.dylib` to backboardd's
   job in `/System/Library/xpc/launchd.plist`. The XZ3 cmdline already carries
   `launchd_unsecure_cache=1`, so launchd reads that plist;
   `tools/patch-launchd-plist.py` edits it.
3. **QuartzCore.** `eagl.c`'s constructor swizzles `EAGLContext` methods, which
   is enough when CoreAnimation falls back to its OpenGL ES renderer (it has no
   Metal device on this kernel). dipper's `inject.c`, which also replaces
   `CA::WindowServer::EAGLServer` vtable slots, was not imported; add it only if
   the swizzle alone leaves CoreAnimation on the CPU path.

`eagl.c` looks for a `RedwoodWaitsForGPU` property on `IOMobileFramebuffer`; the
XZ3 framebuffer does not publish it, so `display_waits()` is false and the
dylib does not wait for the display — harmless.


## Provenance and licences

Imported from `youzjuzi/dipper-xnu` at `5fcd752` (`patches/xnu-mi8.patch`,
`upstream.lock.json`: HackiOS `8e61187`, userland `906425b`, xnu `c54f35c`).
Mesa patches and userspace sources retain the upstream repository's licences;
see its `LICENSES/`, `THIRD_PARTY_NOTICES.md` and
`docs/legal/GPU_LICENSE.md`. This tree takes only the graphics subset, not the
UEFI/APFS stack.
