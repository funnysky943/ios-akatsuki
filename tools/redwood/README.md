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
- The `eagl_slots.txt` table is from **iOS 16.5 (20F66)**. The XZ3 root is
  **iOS 16.7.16 (20H392)**, so the table must be regenerated before
  `libredwood-gl.dylib` is injected into `backboardd` (see below).

## Host build

The build is Linux-only and never touches the phone.

```sh
export IOS_SDK=$HOME/ios-sdk/iPhoneOS16.5.sdk   # default; the XZ3 root is 16.7.16
tools/redwood/mk-mesa.sh                       # Mesa -> tools/redwood/build/mesa/out
tools/redwood/build-gl.sh                      # -> tools/redwood/out/{libOSMesa.8.dylib,libredwood-gl.dylib,gl_test}
```

`mk-mesa.sh` downloads Mesa 25.0.7 from `archive.mesa3d.org` (SHA-256 checked)
and creates a Python venv for Meson. `build-gl.sh` uses the host `clang` +
`ld64.lld` and the iPhoneOS SDK; it needs `llvm-ar`, `llvm-ranlib`,
`llvm-strip` and `install_name_tool`.

## Device test (user flashes manually)

`install-into-image.sh` modifies a **raw** HFS+ root image, not the phone:

```sh
simg2img ios16-root-backup.simg ios16-root-backup.img   # if the source is sparse
sudo tools/redwood/install-into-image.sh ios16-root-backup.img
```

It installs:

- `/redwood/lib/libOSMesa.8.dylib`
- `/redwood/lib/libredwood-gl.dylib`
- `/usr/local/bin/gl_test`
- `/Library/LaunchDaemons/org.redwood.gltest.plist`

Boot the modified image with `adreno=9 zap=1 gpuhold=1`. The probe runs as an
ordinary daemon (not from `/sbin/launchd`, which has no GPU user-client
rights). Check the persistent kernel log for `gl_test:` lines and pull
`/tmp/gl_test.ppm`.

`OSMESA_SOFTWARE=1` makes the same probe use softpipe; if that renders and
freedreno does not, the build is good and the kernel ABI is the problem.

## iOS 16.7.16 adaptation (next step)

`eagl_slots.txt` is a table of offsets inside `-[EAGLContext
getMacroContextPrivate]` of the 16.5 `OpenGLES.framework`. The 16.7.16 offsets
almost certainly moved. Before injecting `libredwood-gl.dylib` into
`backboardd`:

1. Extract `dyld_shared_cache_arm64e` from the 20H392 root.
2. Disassemble 20H392's `OpenGLES.framework` `getMacroContextPrivate` and
   record the offset of each slot.
3. Regenerate `src/eagl_slots.txt` and rebuild `libredwood-gl.dylib`.
4. Re-derive the `QuartzCore` `CA::WindowServer::EAGLServer` vtable slots that
   dipper's `inject.c` replaces.

Until then, only `gl_test` (which links OSMesa directly) is expected to work.

## Provenance and licences

Imported from `youzjuzi/dipper-xnu` at `5fcd752` (`patches/xnu-mi8.patch`,
`upstream.lock.json`: HackiOS `8e61187`, userland `906425b`, xnu `c54f35c`).
Mesa patches and userspace sources retain the upstream repository's licences;
see its `LICENSES/`, `THIRD_PARTY_NOTICES.md` and
`docs/legal/GPU_LICENSE.md`. This tree takes only the graphics subset, not the
UEFI/APFS stack.
