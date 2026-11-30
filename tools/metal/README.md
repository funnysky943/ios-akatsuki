# HakiosMetal: the Metal userspace for the XZ3 (Adreno 630)

This directory builds the userspace half of hardware Metal on `akatsuki`. The kernel half is
already in `xnu/patches/0099`-`0164` (`SweetAdreno630`, IOSurface BO request `0x71`) and the
accelerator service naming is `xnu/patches/0175`/`0177`.

It is Route A of the Metal plan: HakiOS's Objective-C `_MTLDevice` (`components/metal/src/
metal_driver.m`, measured on iOS 16.5 / Metal 306.6.4) over its AIR -> NIR -> ir3 front end,
with **this** port's proven freedreno/libdrm stand-in underneath. HakiOS's kernel, boot chain
and hand-written a6xx encoder are not used.

| Output | Installed as | Built by |
| --- | --- | --- |
| `libredwood-air.dylib` | `/redwood/lib/libredwood-air.dylib` | `build-air.sh` |
| `HakiosMetal.bundle` | `/System/Library/Extensions/HakiosMetal.bundle` | `build-bundle.sh` |

`metal_driver.m` asks `SweetAdreno630` for the GPU and `dlopen`s the library by that path; it
does not link Mesa. `drawable.m` (the `CAMetalLayer` bridge) was changed from HakiOS's
`HakiosGPU`/`0x7e` ABI to `SweetAdreno630`/`0x71`, including the `iova` field the XZ3's
`struct sweet_gpu_surface_bo` carries. Those changes are `patches/hakios-xz3.patch`.

## Build

Both scripts cross-compile on Linux with clang + `ld64.lld`, the iPhoneOS 16.5 SDK and `ldid`.
Neither downloads into git: HakiOS is fetched at the pinned commit `62e09f85` and Mesa
26.2.5 is fetched from `archive.mesa3d.org` with its SHA-256 checked.

```sh
export IOS_SDK=$HOME/ios-sdk/iPhoneOS16.5.sdk
tools/metal/build-air.sh        # Mesa + AIR -> tools/metal/out/libredwood-air.dylib
tools/metal/build-bundle.sh     # -> tools/metal/out/HakiosMetal.bundle
sudo tools/metal/install-into-image.sh /path/to/root.img
```

The AIR library needs a Python venv with `meson`, `mako`, `pyyaml` and `packaging`; the script
creates it under `build/air/venv`. Mesa's custom commands invoke the host `python3`, so the
script exports `PYTHONPATH` to that venv rather than changing `PATH`.

## Boot argument

`metalplugin=2` selects `HakiosMetal`/`HakiosMetalDevice`; `1` still selects Chlorophyll's
`SweetBGMTL`, and the default (`0`) the declining `SweetMetalProbe`. The bundle name and
PrincipalClass must match those two strings exactly, because Metal composes
`/System/Library/Extensions/<MetalPluginName>.bundle`.

`metalplugindelay=N` (patch `0177`) keeps the accelerator service away for N seconds; the
first-boot LaunchServices seeding stalls when it is present from boot on the fajita port. It
is worth trying on the XZ3 with the real device if SpringBoard stalls.

## How the ABI was checked

- `sweet_gpu_surface_bo` is 48 bytes (`surface_id`, `handle`, `size`, `iova`, then five
  `uint32_t`). `struct rwd_surface` now has the same fields in the same order.
- `GET_PARAM`/`GEM_NEW`/`GEM_INFO`/`GEM_CLOSE` (selectors `0x40`, `0x42`, `0x43`, `0x09`)
  and their structs are unchanged from the `SweetAdreno630` client; only the surface request
  differs.
- Mesa 26 takes the A630's `highest_bank_bit`, `ubwc_swizzle` and `macrotile_mode` from its
  own device table, not from the kernel, so the XZ3's `GET_PARAM` need not grow those.
