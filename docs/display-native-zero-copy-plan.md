# Akatsuki (Sweet / SDM845, iOS 16.7.x) — True DPU Zero-Copy Scanout Plan (“no shortcuts”)

**Status:** Draft design (for high-level review before implementation)  
**Owner context:** `~/ios-akatsuki/akatsuki-dipper` (build/package work here). Follow `brg-port/AKATSUKI.md`. Do **not** touch `ios-fajita-brg/brg-port` for packaging. User flashes manually via `fastboot boot`.  
**Goal:** Achieve **direct DPU scanout from compositor-rendered buffers** (GPU → physical scanout buffer → DPU) with **no CPU memcpy** into a temporary scanout pool as the steady-state path, improving toward near-60fps under Metal (HakiosMetal/freedreno) while preserving current stability where possible.

---

## 0) Reviewer context (no prior conversation needed)

**What this is (plain language):** A design document for fixing display scanout on a port of iOS 16.7.x (Sweet stack) running on **Sony Xperia XZ3 (akatsuki, SDM845)** with the project’s custom XNU/kernel + userspace stack (including HakiosMetal/freedreno/GPU bring-up work). Today the system can show UI but suffers graphical artifacts/perf issues; the current “mitigation” copies compositor frames into a contiguous pool and flips the DPU to that pool (CPU memcpy). This plan proposes the **real fix**: make compositor-produced surfaces backed by a shared **scanout pool** of contiguous (WC/appropriate) physical buffers so the **DPU scans them directly** (analogous to dipper-xnu’s `fb_native=2` approach), eliminating the per-frame copy in the common path.

**Key repositories / paths (absolute, on the reviewer’s machine context if mirrored similarly):**
- Main working repo (build/package, XNU patches here): `~/ios-akatsuki/akatsuki-dipper/`
  - XNU patches: `~/ios-akatsuki/akatsuki-dipper/xnu/patches/*.patch` (append-only style for the GPU series in practice; **always** run `python3 tools/check-hunk-counts.py xnu/patches` before pushing changes to that set).
  - Build/packaging scripts and outputs live under `~/ios-akatsuki/akatsuki-dipper/tools/...` (e.g. `mkpayload.py`, metal/out dirs). User flashes images manually with `fastboot boot <image>`.
  - Project rules: see `~/ios-akatsuki/akatsuki-dipper/brg-port/AKATSUKI.md` and related `AGENTS.md`/notes in that repo (constraints: no edk2-sdm845 UEFI changes, no GPT/UFS writes without approval, cmdline rules like `cpus=8`, avoid `noconsole` patterns as documented, etc.).
- Reference implementation (dipper-xnu, Mi8/sdm845 context) used as the model for `fb_native=2`: `~/ios-akatsuki/dipper-xnu/`  
  - Relevant sources cited in this doc: `dipper-xnu/work/hackios/xnu-src/xnu-8796.121.2/iokit/Kernel/MiniIOMobileFramebuffer.cpp`, `MiniIOSurface.h`, `MiniIOSurface.cpp`, `RedwoodGPU.cpp`.

**Device/build/flash facts (important):** Images are produced in `akatsuki-dipper` tooling; the user flashes **one** boot image at a time via `fastboot boot` (no persistent writes described here unless explicitly approved). Logs are pulled from device (recovery/adb workflows referenced in repo scripts, e.g. under `~/ios-akatsuki/ios-sweet/tools/sweet-log-pull.sh` in practice). This doc is about **kernel/XNU + Sweet driver/surface changes** (and coordination) to achieve true zero-copy scanout.

**Current symptoms / evidence (from instrumented test gpufix22 / kernelgpu5, ring log summarized):**
- SweetSurface (Phase 1, patch 0282 style instrumentation): for fullscreen BGRA candidates (example)  
  - `SWEET SURF: contig-cand id=0 1440x2880 bpe=4 bpr=5888 off=0 sz=16957440 try=1`  
  - `SWEET SURF: contig alloc failed id=0, fallback`  
  - `SWEET SURF: seg id=0 phys=0xf74c4000 len=16384 off=0 need=16957440`  
  (Repeated for other fullscreen ids/formats in that log set.) Interpretation: kernel-allocated compositor surfaces are **not physically contiguous** over the full frame; direct DPU scanout from them is not possible with current allocation.
- SweetFramebuffer: allocated scanout pools and used CPU-copy fallback, e.g.  
  - `SWEET FB: scanout pool[0] phys=0xb75f0000 size=16588800`, `SWEET FB: scanout pool[1] phys=0xb8644000 size=16588800`  
  - `SWEET FB: DPU zero-copy via pool[...] : ... srcPhys=... len=16384 bpr=5888 ...` (meaning: copy compositor content into pool, then flip DPU to pool). This is the **workaround** this plan aims to replace with true zero-copy (compositor/GPU writes into scanout-capable pool buffers that DPU scans directly).

### Review summary (2026-12-13, external AI review — incorporated below)
- **Verdict:** CONDITIONAL GO. Diagnosis/direction sound; **do not start implementation as previously written** until Phase 2a instrumentation + gate data and key correctness decisions are done.
- **Key shifts from the original draft:**
  - Insert **Phase 2a (instrumentation only, default-off)** before any behavioral change; use data to gate Phase 2b.
  - **Move up into Phase 3 prerequisites (do not defer to “hardening”):** swap-complete/retire semantics + minimal hold/retire model, GPU-completion wait before flip (confirm), and explicit eligibility predicate with reject reason codes.
  - **Keep the copy path permanently** (wrapped/odd formats/multi-layer and as safety fallback); do not remove it as a long-term goal.
  - **Do not unify `fPool[2]` (current copy destination pool) with new scanout-pool slots in Phase 2**; keep them separate until Phase 3 validated (add `dst != src` assert in copy path). Cache attribute is a **Phase 2 decision** (decide from who writes: CPU vs GPU, and pick one mapping helper for kernel/user/GPU).
  - Patch plan should be split into **default-off steps** (example naming `0283` instrumentation, `0284` registry only, `0285` create-path binding, `0286` direct flip) with `tools/check-hunk-counts.py xnu/patches` after each and clean-tree apply/build sanity checks.
- **Top unresolved items called out by review (must address):** eligible-frame frequency (`nReal!=1`) and per-scene breakdown; retire/slot lifetime hazards; eligibility by dims/format alone is a trap (creator/properties/FB selector path); cache coherency; GPU render layout (linear vs tiled/UBWC) risk; hidden work in copy path (stride/alpha/swizzle/`b3a8`); memory budget across boots; panel/TE/present model and DPU pipe/SMMU facts; perf not yet measured vs copy cost.

### Review summary (2026-12-13, follow-up after Phase 2a data)
- **Verdict:** still **CONDITIONAL GO**; Phase 2a data (gpu7/gpu8, §10) clarifies the blocker but does **not** satisfy the gate as written (missing per-scene `nReal`/reject histograms with codes, missing timing aggregates in the required form, missing contiguity diagnostics `kr`/free-run/segment-count/max-phys at failure sites, sampling too thin). Treat gate as **inconclusive** until a small additional data round is done.
- **Key observations from 2a data (to drive next decisions):**
  - Canonical backboardd fullscreen surfaces: BGRA 1440×2880, `bpr=5888` (256 B aligned), `AllocSize=16957440`, `CacheMode=1024` (`kIOMapWriteCombineCache`, 0x400) → GPU is the writer; WC is the right default for scanout slots. `CacheMode=1792` (`0x700`, realtime/WC-class in that tree) appears on other classes seen later — do **not** assume CPU writes to canonical swapchain outputs. CPU copy reads from WC-mapped source memory in the current path (performance impact to measure).
  - Swapchain depth observed: only sid2/sid3 appear as canonical candidates/pool-flip sources in captured runs (suggests depth ~2).
  - Repack confirmed: source `bpr=5888` copied into pool/flipped with fb stride `bpr=5760` in logs; direct flip would require programming stride 5888 and slot sizing must be `~5888×2880` class (16,957,440 B), not the old 16,588,800 B pool sizing in that context.
  - Non-canonical classes seen (e.g. `PixelFormat` `0x62336138` ≈ b3a8-like packed layouts implied by sizes, and others like `0x77333072`) are unlikely DPU-scannable as-is → treat as fallback/convert candidates; eligibility should prefer creator/role/properties/tags (e.g. `backboardd`, `PurpleGfxMem`, `QuartzCore`, BGRA + canonical geometry + CacheMode `0x400`) rather than dims/format alone.
  - “0 direct-flip observed” in 2a means only that 0283 did not implement direct flip and sampling was gated — **not** evidence about would-be eligibility; the critical missing metric is **would-be-eligible rate with reject reason codes per scene**.
  - `mask`/`nReal` semantics must be defined and logged clearly (same `mask` value can mean different `nReal` cases in rejects) before gating.
- **Recommended next small round (one patch/boot cycle, flag-gated), before behavioral Phase 2b:** (E1) no-copy upper bound test (skip memcpy for ~10s/scene, compare present/frame intervals) to bound win; (E2) contiguity parity at SweetSurface failure site: log failed `kr`, diff alloc params vs FB pool alloc, optionally try once at 16,588,800 B and once without <4GB mask (diagnostic only) plus free-run/segment-count/max-phys; (E3) FB-init soak: allocate 3–4 extra 16,957,440 B slots (never bind) over ~10 boots logging phys; (E4) 1 Hz aggregates: `nReal`, `mask`, per-layer summary, **reject reason codes**, tagged by scene with presents/sec; (E5) timing aggregates for memcpy/flip/wait (min/avg/max); (E6) artifact sanity: test GPU-completion wait before memcpy on copy path to see if artifacts change (sync vs zero-copy).
- **Suggested thresholds to write before collecting that round (example starting points):** in home/scroll/app fullscreen scenes ≥80% of presents `nReal==1` and would-be-eligible for canonical class **or** explicitly justified fallback; E1 shows meaningful gain (e.g. ≥15% frame-interval improvement or memcpy+wait ≥20% of interval) — otherwise deprioritize zero-copy and consider alternatives (e.g. D/E from earlier review; A/MDSS SMMU only if contiguity remains the hard blocker after E2/E3).
- **Phase 2b/3 adjustments implied:** start pool **N≥3** (observed swapchain depth ~2, but bind-at-create means missers stay on copy path for life; respring must prove new canonical surfaces get slots). Use **WC** mappings consistently (kernel/user/GPU) matching `CacheMode 0x400` for canonical writes; verify current SweetSurface user mapping attributes. Enforce/document 256 B pitch rule location (grep for 256/0xFF masks) since canonical `bpr` is 5888. Phase 3 prerequisites unchanged (retire/hold + GPU wait + explicit eligibility + reject codes).

**What you are reviewing:** The technical design/plan below (phases, risks, validation) **as updated by these review summaries**. Please be explicit about: (a) correctness of the dipper mapping, (b) missing steps/risks for Sweet/Akatsuki specifics (DPU constraints, formats like BGRA vs b3a8, wrapped client surfaces, multi-layer composition), (c) whether phases are safely ordered, (d) concrete changes you would require before implementation (“green light”), and (e) any alternative designs that are safer/faster to reach the goal.

---

## 1) Current state (as of gpufix22 / kernelgpu5 instrumented runs)

### Hardware / platform (from project notes)
- Sony Xperia XZ3 (akatsuki, SDM845), iOS 16.7.16 (Sweet stack).
- Display pipeline: SweetFramebuffer (`AppleCLCD` / IOMobileFramebuffer-style user client) driving DPU/MDSS path used in this tree; SweetSurface provides IOSurface-like surfaces to clients (backboardd/SpringBoard/CoreAnimation paths).
- GPU: Adreno 630 via HakiosMetal/freedreno; packaging uses `mkpayload.py`, ADT `tools/metal/out/akatsuki-gpu-lowmem.adt`, blobs under `/home/sky/gpu-fw/`, cmdline conventions documented in `AKATSUKI.md`.

### What is working now (recent)
- **0279 + 0280:** SweetFramebuffer allocates a small **contiguous scanout pool** (`fPool[2]`, allocated via contiguous IOBMDs < 4GB in the patched behavior) and, when a compositor surface is not directly flippable to DPU, **copies** the compositor’s CPU-mapped pixels into a pool buffer then flips DPU to the pool (`SWEET FB: DPU zero-copy via pool[...]` in logs). Pool allocations logged (e.g. `scanout pool[0] phys=... size=...`).
- This avoids the old hard rejects in some cases but is still **CPU memcpy per presented frame** (expensive) and is a workaround, not the final fix.

### What Phase 1 (0282) showed (gpufix22 ring log excerpts summarized)
- For fullscreen BGRA-ish compositor candidates (e.g. 1440×2880, bpe=4, bpr 5760/5888, off=0, sz ~16.9MB):
  - `SWEET SURF: contig-cand ... try=1`
  - `SWEET SURF: contig alloc failed id=..., fallback` (attempted `kIOMemoryPhysicallyContiguous`)
  - `SWEET SURF: seg id=... phys=... len=16384 off=0 need=bpr*height` (e.g. need 16957440)
- **Conclusion:** compositor-created kernel surfaces are **not physically contiguous** over the full required span; SweetSurface’s contiguous allocation attempts fail for these cases in practice. Therefore the DPU cannot directly scan the compositor’s surface; the CPU-copy-into-pool fallback is the only current path to a contiguous scanout buffer.

### Observed presentation behavior (relevant)
- Many frames go through pool fallback copy + DPU flip to pool (good for DPU path stability) but performance remains poor relative to target.
- Some `nReal!=1` / multi-layer mask cases still reject in DPU layer composition paths (seen in earlier logs), causing additional fallback complexity (details to be re-verified against latest kernel logs when iterating).

### Key code locations (current tree snapshots referenced)
- `xnu/iokit/Kernel/arm/SweetSurface.cpp` (create/wrap, kernel allocation path, wrapping client memory paths)
- `xnu/iokit/Kernel/arm/SweetSurface.h`
- `xnu/iokit/Kernel/arm/SweetFramebuffer.cpp` (+ related headers/classes in tree)
- Patches live under `akatsuki-dipper/xnu/patches/` (append-only rule for GPU patch series after 0236 context; always validate with `tools/check-hunk-counts.py xnu/patches` before pushes as per repo workflow).

---

## 2) Reference: dipper-xnu `fb_native=2` (what it does — “no shortcuts” analog)

**Reference paths (local):**  
- `dipper-xnu/work/hackios/xnu-src/xnu-8796.121.2/iokit/Kernel/MiniIOMobileFramebuffer.cpp`  
- `dipper-xnu/work/hackios/xnu-src/xnu-8796.121.2/iokit/Kernel/MiniIOSurface.h/.cpp`  
- `dipper-xnu/work/hackios/xnu-src/xnu-8796.121.2/iokit/Kernel/RedwoodGPU.cpp` (coordination notes)

### 2.1 Scanout pool registered by framebuffer/driver
- When enabled (`fb_native>=2`, with required flip/mailbox/boot-FB conditions), the display driver computes native source size/stride (e.g. 1125×2436, stride 4608 in that mode; may vary with `fb_dpu` scaling path), `slotSize = round_page(stride*srcH)`.
- Registers up to **4 WC/contiguous scanout slots** via `MiniIOSurfaceRegisterScanPool(width,height,stride,bytes,slots,count)`:
  - Up to 2 slots carved/mapped from a reserved splash/boot region area as **Write-Combined** kernel mappings (physical ranges wrapped and mapped WC).
  - Up to 2 slots allocated as **contiguous < 4GB** buffers via `IOBufferMemoryDescriptor` with physically contiguous + WC-related options, zeroed, validated.
- On success: sets native/zero-copy flags, configures DPU scaler/stride state as needed, keeps fallback/base mappings for quiesce/fallback behavior.

### 2.2 IOSurface allocation backs matching surfaces from the pool
- `MiniIOSurfaceRegisterScanPool` stores slots (descriptors/maps/kvirt/phys, in-use).
- `surfaceCreate()` (kernel/non-wrapped path): if properties match pool criteria (e.g. non-wrapped, single plane, offset 0, BGRA, matching W/H/stride constraints, cache mode set for realtime/WC intent as in that code path), it **acquires a free pool slot**, allocates only the **shared state page** normally, sets `pixelDesc/kvirt/phys/writeCombined/scanSlot`, uses pool slot size. On surface free, releases the slot (`scanPoolRelease`). Hit/miss logging exists.
- `MiniIOSurfaceCreateScanout(...)` forces matching props and calls `surfaceCreate()` to obtain pool-backed scanout surfaces when available (used by framebuffer for default surfaces in that mode).

### 2.3 GPU coordination (relevant concepts)
- `displayReaders` tracks how many times display holds a surface (latched/pending). `RetainDisplay/BeginDisplay/EndDisplay` manage holds.
- If GPU must write a surface currently held by display and it’s a scanout pool surface (`pixelPhys != 0` in that context), the GPU path may poll/latch, call `evictSurface()` when appropriate, and use wait hints (TE-aware) to allow DPU to release the surface. 
- GPU skips cache flushes for `writeCombined`/scanout-pool-style surfaces in the relevant paths.

### 2.4 Present path chooses zero-copy when eligible
- For a **single fullscreen bottom-layer** frame that is directly scanout-capable (has `pixelPhys != 0`, correct format/size/stride/offset/alignment/bounds vs native pool config, full src/dst), framebuffer does **direct zero-copy flip**: programs DPU (scaler/stride as needed), latches the surface into scan chain with display holds, manages TE/mailbox and retirement of old surfaces. No CPU copy.

### 2.5 Net effect
Compositor/GPU renders into pool-backed IOSurfaces (phys known, WC/contiguous). DPU scans those same buffers. Pool slots are finite and reused via acquire/release; contention coordinated via eviction/holds. This is the target class of solution (not a “copy into pool every frame” workaround).

---

## 3) Design goals and non-goals

### Goals
- **G1 (primary):** Enable **direct DPU scanout** from buffers that the compositor/GPU stack actually produces for fullscreen presentation when feasible, reducing/eliminating the per-frame CPU memcpy currently used in the SweetFramebuffer pool fallback for that case (subject to Phase 2a gate data).
- **G2:** Use a **bounded pool** of contiguous (and appropriately mapped) scanout buffers with clear lifecycle (acquire/assign tied to safe ownership, release on true end-of-ownership) analogous in spirit to dipper.
- **G3:** Preserve correctness: DPU receives valid phys/stride/format/off0 semantics; no visual corruption from wrong stride, wrong offsets, tearing, or stale-slot pixel leaks across allocations.
- **G4:** Keep changes **append-only** in the established patch workflow (`xnu/patches/…`), validate with `python3 tools/check-hunk-counts.py xnu/patches` before pushes; prefer split **default-off** steps (e.g. `0283` instrumentation, `0284` registry only, `0285` create-path binding, `0286` direct flip) with clean-tree apply/build sanity checks between steps. Follow `AKATSUKI.md` and packaging rules.
- **G5:** Instrumentation first: add logs/metrics to prove eligibility rates, allocation success, phys/len/stride/format details, timing (memcpy/flip/wait aggregates), and direct-vs-fallback decisions with reject reason codes (build on 0282-style detailed logs).

### Non-goals (explicit)
- **NG1:** **Keep the CPU-copy-into-pool path permanently** as a fallback for wrapped/client-memory surfaces, non-canonical formats/sizes, multi-layer/composition cases not handled by direct flip, and as a safety net. Do **not** remove it; only demote it from the primary path for eligible frames.
- **NG2:** Do not redesign the entire compositor/GPU architecture in one step; prefer incremental phases (Phase 2a instrumentation → 2b pool+backing with behavior unchanged for display output → 3 direct flip with prerequisites → 4 edge cases → 5 hardening/tuning).
- **NG3:** Do not touch unrelated areas (edk2-sdm845 UEFI, GPT, UFS writes, etc.) without explicit approval.

---

## 4) Proposed architecture for Akatsuki/Sweet (target)

### 4.1 Components to extend
1. **SweetFramebuffer (display driver side)**  
   - Owns (or registers) a **separate scanout pool for compositor surfaces** (do **not** unify with the existing `fPool[2]` copy destination until Phase 3 is validated). Phase 2a suggests swapchain depth ~2 for the canonical path; recommend **initial N≥3** (bind-at-create means a miss is sticky for that surface’s lifetime; respring must not strand new sessions on copy path) pending soak/E3. Each slot is a contiguous physical buffer of the **canonical** layout (from 2a: 1440×2880, bpe 4, **bpr 5888**, 256 B aligned; slot size ~16,957,440 B).  
   - Stores per-slot: `phys`, kernel `virt`/mapping, `size/bytesPerRow/height`, cache attributes (chosen in Phase 2 from write pattern: CPU vs GPU writes; use **one mapping helper** for kernel/user/GPU), plus a **slot state machine** with locks (e.g. FREE / ASSIGNED / DISPLAYED with hold count / RETIRING as appropriate) and rules for release timing.  
   - Provides internal APIs: init/register pool, acquire for an eligible request (policy must be stricter than “dims+format only”), release only when ownership ends safely, query slot info. Consider whether to source some slots from the boot/splash reserved region if free/usable (verify memory map) in addition to/alternative to IOBMD allocation.
   - In present/DPU flip logic (Phase 3): prefer **direct flip to a pool-backed surface’s phys** only when eligible and retire/hold rules satisfied; otherwise fall back to the existing copy path. Keep copy path intact.
   - **Add `dst != src` assert** in any copy path that might reference pool buffers during transition work.

2. **SweetSurface (IOSurface-like layer)**  
   - Holds optional pool-backing metadata per surface instance (slot id, stored phys/bpr/size, ownership flags). Slot release must be tied to **descriptor/subrange ownership lifetime** (not only `SweetSurface::free()` if userspace/GPU can retain mappings/descriptors) — design explicitly; pool memory is never returned to VM, only slot state toggles. On acquire, **clear/zero the slot** to avoid leaking prior pixels.
   - **Kernel-allocated (non-wrapped) create path:** when properties match the **canonical scanout pool layout** **and** satisfy an eligibility policy (not dims/format alone): prefer deterministic assignment if the stack provides an FB/user-client “create scanout/default surface” selector (investigate in 2a); otherwise guarded heuristic match with strict checks and reject reason logging. If a slot is assigned, back the surface with that slot’s memory so kernel VA and framebuffer-visible phys are consistent (use the chosen cache/mapping strategy).
   - **Wrapped client memory (`IOSurfaceAddress` / wrap paths):** do **not** pool-back by default; remain on fallback/copy path (permanent). Optionally track for metrics.
   - Registry/API between FB and Surface should be lock-protected (C-linkage style acceptable) with clear ownership.

3. **Eligibility (do not do “dims+format only”)**  
   Must be defined before Phase 2b coding, using at minimum: canonical dims/stride/bpr/format/offset/plane rules, **creator/role filtering** (avoid stealing slots for snapshots/app-switcher artifacts unless intended), and if available **IOSurfaceMemoryRegion / PurpleGfxMem-like tagging** or an explicit FB-provided allocation path. Determine whether CoreAnimation/backboardd obtains surfaces via a specific user-client selector and route that path to pool allocation if so.

4. **Cache attribute (Phase 2 decision)**  
   Choose based on who writes presented surfaces (GPU via Metal/HakiosMetal vs CPU):  
   - If **GPU-only writes** into scanout buffers, WC-like behavior may be appropriate but must match **all** mappings (kernel, user IOSurface mappings, GPU) and be coherent with DPU reads on this hardware path.  
   - If **CPU** writes/blends into them, WC is harmful; cached mapping requires explicit cache clean before flip (e.g. tied to lock/unlock/swap semantics).  
   Pick **one mapping helper** used everywhere. Validate against HakiosMetal render target layout (linear vs tiled/UBWC) — UBWC/tiled from GPU is incompatible with DPU reading linear BGRA unless resolved; confirm what is actually presented.

5. **Coordination (GPU/display contention) — prerequisites pulled into Phase 3**  
   - Dipper uses `displayReaders`, eviction/waits, and GPU skips flushes for WC scanout in coordinated paths. In Sweet/HakiosMetal the cooperation is **unknown**.  
   - **Before Phase 3 direct flip is enabled:** define swap-complete/retire semantics (old surface not reusable/freeable in effect until DPU has latched the new one / appropriate retire point), add a **minimal hold/retire model** (e.g. per-slot DISPLAYED/RETIRING with counts), and **confirm/add a GPU-completion wait before flip** if the current path does not guarantee the compositor/GPU finished writing the presented surface.  
   - Defer speculative eviction logic to Phase 5 only if testing shows hazards; otherwise document hazards and test them.

### 4.2 Canonical pool layout (finalize after Phase 2a)
Use Phase 2a surface census (all fullscreen variants: formats like `0x42475241` BGRA, `0x62336138` b3a8 if seen, bpr values). Start with the dominant case (observed 1440×2880, bpe 4, bpr **5888**, off 0). Clarify whether bpr is chosen by clients vs kernel alignment rules. Note ~16.9 MB class sizing in logs but be precise (5760*bpp would differ). Decide single canonical pool vs multiple classes only if data requires; prefer single class + fallback.

### 4.3 Data flow (target, steady state)
1. Eligible client creates/obtains a scanout-capable surface → SweetSurface assigns a free pool slot (cleared) → surface backed by slot phys/mapping (canonical cache attrs).
2. GPU/CPU produces pixels into that buffer (per chosen write model).
3. On present/swap, SweetFramebuffer: if eligible + pool-backed + retire/hold rules allow → direct DPU flip to slot phys/stride (Phase 3). Else → permanent fallback path (copy/composite into `fPool[2]` or existing behavior), unchanged semantics.
4. Slot returns to FREE only after retire/hold rules allow (no display hold, and any required GPU wait satisfied per policy).

### 4.4 Fallback policy (permanent)
- **Always keep** the existing CPU-copy/composite fallback (`fPool[2]` and related paths) for: wrapped surfaces, ineligible formats/sizes/strides, multi-layer cases not directly flippable, pool exhaustion, and as an emergency path. Gate new direct path with a boot-arg (e.g. `sweetfb_zc=0/1`) for A/B and first-frame-after-boot/wake safety (start through fallback, then enable after validation as designed).
- Log loudly (rate-limited, with reject reason codes) on fallback usage in the new paths.

---

## 5) Phased implementation plan (revised)

### Phase 2a — Instrumentation only (default-off), no display behavior change
**Objective:** collect evidence to justify/go or stop, before allocating pool-backed surfaces in the compositor path.

- Ship as an append-only patch (e.g. `0283-...`) behind a boot-arg (default off), rate-limited logs (no per-frame spam in the ring where it hurts timing). Run `python3 tools/check-hunk-counts.py xnu/patches` after edits.
- **Surface census (SweetSurface):** on create/free log keys present in the property dict (at least the ones you already inspect), allocation path (kernel-alloc vs wrapped), creator identity if available (pid/name/task hints), surface id, dims/format/bpr/offset/size/plane info. Correlate with flip logs by id.
- **Per-scene/aggregate layer histogram (SweetFramebuffer):** for presented/swap context record `nReal`, mask presence/value/behavior, per-layer format/rect/src/dst/mask flags, and a **would-be direct-eligible?** evaluation with **one reject reason code** per failing predicate (even if direct flip not implemented). Emit 1 Hz aggregates or periodic summaries; avoid logging every frame at full verbosity.
- **Contig-alloc diagnostics (SweetSurface):** on failures log `kr`, free page counts / largest free run / time since boot / max phys of returned segments if obtainable; log segment count to distinguish fragmentation from <4GB issues (`len==16384` alone is ambiguous). Optional guarded **diagnostic-only** retry without <4GB mask when explicitly enabled (clearly labeled, not for shipping behavior).
- **Timing aggregates (1 Hz):** `mach_absolute_time` around memcpy, around flip/commit, around vsync/TE waits if identifiable; report min/avg/max or counts.
- **Tests/scenes:** lock screen, home, scrolling, app fullscreen, keyboard, Control Center, app-launch animation (and respring once). Do **not** change visible behavior except logs.
- **Go/no-go (write thresholds before looking at data, example starting point):** proceed to 2b only if in key interactive scenes (home/scroll/app fullscreen) a large majority of frames are single-layer eligible **and** memcpy+wait is a material share of frame time (tune numbers after first data). If eligible frames are rare or copy is not the bottleneck, stop and evaluate alternatives (e.g. A/C/D/E in §6).

**Validation:** logs captured via `ios-sweet/tools/sweet-log-pull.sh` (or documented method); attach summarized tables/histograms to the plan notes or PR description.

### Phase 2b — Scanout pool registry + SweetSurface backing (behavior-neutral for final output until Phase 3)
**Objective:** pool-backed compositor surfaces become possible without changing what users see except via temporary debug paths if any; **no direct DPU flip from pool-backed surfaces yet** except behind explicit debug (optional) — default path still uses existing copy/fallback behavior.

- Append-only patch(es), default-off flags where risky. `check-hunk-counts.py` after each.
- Define lock-protected FB↔Surface scanout pool API (C-style). **Keep `fPool[2]` separate** from this pool. Add `dst != src` assert in copy path.
- Implement slot state machine, clear-on-acquire, ownership via descriptor/subrange lifetime (do not release solely in `SweetSurface::free()` if mappings may outlive it). Pool memory never freed to VM.
- Choose **cache attribute in this phase** (from 2a: who writes?). One mapping helper for kernel/user/GPU. Confirm GPU render layout expectations (linear BGRA) vs HakiosMetal realities.
- Implement eligibility **strictly** (canonical layout + creator/role/properties/tags or FB selector path if found). Log reject reason codes.
- In kernel-alloc create path, attempt to assign pool slot when eligible; on success back surface by slot (shared state separate). On failure fall back to current behavior with clear logs.
- Validate: pool-backed surfaces created/freed, no leaks across respring (≥20) and multi-process create/free, logs show phys in pool range and span `bpr*height` (use canonical 5888×2880 class sizing). Respring test must assert **new canonical backboardd surfaces acquire pool slots** after respring (not only “no leaks”), because bind-at-create means a miss is permanent for that surface’s lifetime; start with **N≥3** given observed swapchain depth ~2. Still presenting via old copy path by default.

### Phase 3 — Direct DPU flip from pool-backed surfaces (with prerequisites met)
**Objective:** eligible fullscreen pool-backed presented surfaces flip DPU directly to slot phys (no memcpy) when safe.

**Prerequisites (must be satisfied before enabling):**
- Swap-complete/retire semantics documented and implemented: old surface not treated as reusable until DPU latched/retired appropriately (minimal hold/retire model on slots).
- GPU-completion wait before flip confirmed/added if required by the stack.
- Eligibility predicate is explicit list with reject reason codes: e.g. nReal==1, full src/dst, canonical dims/bpr/format, offset 0, pool-backed, and any mask/blend policy decided (opaque base / X-format choice to avoid darkening on alpha<255).
- Boot-arg kill switch `sweetfb_zc=0/1` (default per your rollout plan), first frame after boot/display wake goes through fallback, and copy path remains permanent.

**Implementation:** direct flip path for eligible cases; log `SWEET FB: direct flip ... slot=... phys=... sid=... bpr=...`; on any reject use fallback with reason. Do **not** remove fallback code.

**Validation:** logs show direct flips for target scenes; visual tests (color bars, slow horizontal motion for tearing, 30-min soak), respring/jetsam cycles, compare against gpufix22 behavior (reduction of `via pool memcpy` on primary path).

### Phase 4 — Multi-layer, formats, and edge cases (informed by 2a)
- Use 2a data to decide: CPU composite into a pool slot when multi-layer needed (pragmatic A) vs explore DPU multi-layer paths for small overlays (evaluate feasibility) vs keep fallback. Quantify how often fallback frames occur.
- Handle `b3a8`/wide formats: classify (native DPU support? convert into canonical pool buffer? or permanent fallback) based on data and hardware capability.
- Wrapped client memory remains fallback (fullscreen video out of scope unless data demands).
- Revisit panel mode/TE behavior if artifacts appear under direct flip timing changes.

### Phase 5 — Hardening, tuning, and performance (renamed scope)
- Retire/hold and GPU-wait work is done in Phase 3 prerequisites where needed; Phase 5 covers: hazard table for “who may write a held slot?” tests, pool-size tuning (2→3→4) from thrash/leak/respring data, cache/DMA maintenance documentation (`dsb`/flush rules) aligned with mappings, eviction only if proven necessary (not speculative). 
- Operational tests: suspend/resume/display re-init, panic/debug console impact review, respring/jetsam loops, boot-FB→compositor handoff.
- Performance validation: frame-interval histograms, dropped frames, flip-to-latch/TE latency if measurable, CPU time in present path — not just subjective feel.

---

## 6) Risks and mitigations (augmented)

| Risk | Mitigation | Status (post-2a, 2026-12-13) |
|------|------------|------------------------------|
| Eligible frames rare (`nReal!=1` or overlays/masks dominate) | Phase 2a histogram per scene + reject reason codes; if rare, deprioritize full zero-copy and evaluate DPU multi-layer or other optimizations (see §6 notes). | **Inconclusive** (gpu7/gpu8 lacked per-scene `nReal`/reject aggregates and clear `mask`/`nReal` semantics in reported data; need E4). |
| Retire/slot reuse before DPU done → tearing/corruption | Phase 3 prerequisites: documented retire semantics + minimal hold model; do not enable direct flip without them. | **Open** |
| Slot lifetime/aliasing (GPU or userspace retains mappings after “free”) | Tie release to descriptor/subrange holder lifetime; never free pool VM; clear slots on acquire; audit GPU kext retains in 2a/2b. | **Open** |
| Eligibility by dims/format alone picks wrong surfaces (snapshots, switcher cards) | Strict policy: creator/role/properties/tags or FB selector path; verify `IOSurfaceMemoryRegion`/equivalents in dumps. | **Partially informed** (data points to `backboardd` + `PurpleGfxMem` + `QuartzCore` + BGRA 1440×2880 bpr5888 CacheMode `0x400` for canonical class; still must enforce policy and reject logging). |
| Cache coherency (kernel/user/GPU mismatched attributes) | Choose cache mode from write pattern; one mapping helper everywhere; document clean/flush rules; validate HakiosMetal behavior. | **Informed for canonical class** (declared `CacheMode 0x400` / WC from backboardd → GPU writes; use WC consistently; verify SweetSurface user mapping). **Open** for other classes and full coherency validation. |
| GPU renders tiled/UBWC; DPU expects linear BGRA | Confirm render target layout in practice; if not linear, direct scanout wrong without resolve—fallback or separate resolve. | **Open** |
| Hidden copy work (stride repack 5760↔5888, alpha/swizzle, `b3a8`) | Audit copy path; direct flip must match semantics or fallback/convert; pick opaque/alpha policy. | **Informed** (repack 5888→5760 observed; non-canonical formats like `0x62336138`/others seen → fallback). **Open** on full semantics/policy and DPU format support for odd classes. |
| Contiguous/WC allocation fails or <4GB/fragmentation issues | Reuse 0279/0280 strategies; log `kr`, free run, time, segment count, max phys (E2); consider splash carveout only after memmap verification; allow smaller N with fallback. | **Informed** (canonical attempts fail with seg fallback `len 16384`, need 16957440; FB pool allocs succeeded historically in that context) but **no `kr`/free-run/segment-count/max-phys diagnostics captured yet** → **Open/Inconclusive** pending E2. |
| Pool exhaustion / thrashing | Log acquire-miss rates; size N from data; consider larger N/carveout. | **Inconclusive** (swapchain depth appears ~2; recommend N≥3) pending respring/soak tests. |
| Physical budget on SDM845 (<4GB DRAM pressure) | Measure allocation success over ~10 boots for N=2,3,4. | **Open** (E3 proposed). |
| Panel/TE/present model unknown → timing artifacts | Document video vs command mode, TE handling, flip completion semantics before Phase 3. | **Open** |
| Performance target unmeasured (copy may not be bottleneck) | Timing aggregates + E1 upper bound; proceed only if significant. | **Inconclusive** (no timing aggregates in 2a; E1/E5 needed). |
| Regression in copy-fallback path | Keep fallback permanent; `dst != src` asserts during transition; test respring/jetsam loops. | **Open** (mitigations planned). |

**Additional notes:** The stray note “Let’s also update Section 7 and 8.” is not present in the current doc (historical review text only). `b3a8`/wide-like classes observed are treated as fallback/convert unless proven DPU-scannable; confirm layout/support. Any splash/boot-reserved slot source requires memory-map/ADT verification (free post-ExitBootServices, not VM-owned).

**Additional notes (from review):** `b3a8` (0x62336138) needs bpe/channel/layout confirmation; if not natively DPU-friendly, treat as fallback/convert case. Splash/boot-reserved region (~0x9d400000 area on some SDM845 platforms, ~36 MB) may be a candidate slot source only after verifying it’s free post-ExitBootServices and not owned by VM—verify in memory map/ADT.

## 7) Validation checklist (per phase)

- `python3 tools/check-hunk-counts.py xnu/patches` passes before any push (per repo rules). Also do a clean-tree apply/build sanity check for the patch series step you changed when practical.
- For each test build: provide **exactly one** boot image and **exact** `fastboot boot ...` command; include cmdline notes (`cpus=8`, no `noconsole`/required `sweetfb_noconsole=1` behavior as per `AKATSUKI.md`, plus any test boot-args like `sweetfb_phase2a=1`, `sweetfb_zc=0/1`).
- Log pulls via `ios-sweet/tools/sweet-log-pull.sh` (or documented method). Prefer rate-limited/aggregated logs for timing; search for phase tags:
  - **Phase 2a:** surface census keys, creator hints, allocation paths, contig diag (`kr`, free run, seg count, max phys), 1 Hz timing aggregates, layer histogram + reject reason codes (per scene).
  - **Phase 2b:** `scanpool-*` (cand/acq ok/fail/rel), pool phys ranges, no unintended display changes, respring/jetsam leak checks.
  - **Phase 3:** chosen direct-flip tag (e.g. `direct flip ...`), reduction/absence of primary-path `DPU zero-copy via pool[...] memcpy` for eligible frames, retire/hold logs if added, boot-arg A/B results.
- Functional/visual: lock screen, home, scroll, app launch/fullscreen, keyboard, Control Center; check color/alpha/swizzle, tearing (slow horizontal bar), 30-min soak for Phase 3+. Note artifacts/hangs.
- Performance: use Phase 2a aggregates to decide go/no-go; in Phase 3+ report frame-interval/dropped-frame observations and any measured flip/CPU time if available (avoid “subjective only” as the sole metric where possible).
- Operational: respring loop (≥20), jetsam/respring cycles, suspend/resume/display wake tests as applicable, and note boot-FB→compositor handoff behavior.

---

## 8) Open questions (to resolve)

1. **Canonical surface format(s)/bpr:** Phase 2a (gpu7/gpu8) indicates dominant canonical backboardd fullscreen is BGRA `0x42475241`, 1440×2880, `bpr=5888` (256 B aligned), `bpe=4`, `AllocSize=16957440`, `CacheMode=0x400` (`PurpleGfxMem`/`QuartzCore`). Other classes observed (e.g. `0x62336138`, `0x77333072`, propsCount 10 sets) → treat as fallback/convert unless proven DPU-scannable; complete census via E4/deeper dumps. Repack 5888→5760 confirmed in copy path.
2. **Cache attribute + mapping ownership:** Canonical class declares `CacheMode=0x400` (WC) → GPU writes; use WC consistently for kernel/user/GPU mappings of scanout slots. Validate SweetSurface user mapping attributes and HakiosMetal render target layout (linear vs tiled/UBWC).
3. **Pool ownership/API boundary:** SweetFramebuffer owns pool memory and exposes lock-protected APIs to SweetSurface (or shared module) — choose minimal coupling matching Sweet code style; document slot state machine.
4. **Coordination now?** Phase 3 requires retire/hold + GPU wait confirmation before direct flip; E6 can probe artifact correlation on copy path (GPU-completion wait before memcpy). Audit GPU kext retains in 2a/2b work as needed.
5. **`fPool[2]` relationship:** **keep separate** from new scanout-pool slots through Phase 3 validation; add `dst != src` asserts. Observed swapchain depth ~2 → plan **N≥3** and verify respring doesn’t permanently strand new sessions on copy path. Revisit unification only after design review.
6. **Multi-layer composition:** Phase 4 decision driven by E4 histogram (`nReal`/masks) and scene breakdown; options include pragmatic CPU composite into a pool buffer then flip, or DPU multi-layer only if feasible for small overlays.
7. **Panel/present model:** video vs command mode DSI, TE handling, when present “completes” relative to latch/retire (needed for Phase 3 semantics).
8. **FB/user-client selector for scanout surfaces:** does backboardd/CoreAnimation request default/scanout surfaces via a specific IOMobileFramebuffer selector? If yes, route to pool allocation for determinism.
9. **Splash/boot region as slot source:** verify memory map (e.g. SDM845 splash area ~0x9d400000 class reservations) is free post-ExitBootServices and not VM-owned before using it.
10. **Physical budget:** run E3 (allocate extra 16,957,440 B slots at FB init, never bind, log phys) across ~10 boots for N=2,3,4 context.
11. **`b3a8`/non-canonical handling:** observed non-BGRA fullscreen-like classes; confirm layouts/support and classify native DPU vs convert vs fallback (likely fallback).

---

## 9) References (local)
- `~/ios-akatsuki/akatsuki-dipper/docs/display-native-zero-copy-plan.md` (this file), `~/ios-akatsuki/akatsuki-dipper/NOTES*.md`, `~/ios-akatsuki/akatsuki-dipper/PORTING.md`, `~/ios-akatsuki/akatsuki-dipper/AGENTS.md`, `~/ios-akatsuki/akatsuki-dipper/brg-port/AKATSUKI.md`.
- `~/ios-akatsuki/dipper-xnu/work/hackios/xnu-src/xnu-8796.121.2/iokit/Kernel/MiniIOMobileFramebuffer.cpp`
- `~/ios-akatsuki/dipper-xnu/work/hackios/xnu-src/xnu-8796.121.2/iokit/Kernel/MiniIOSurface.cpp`, `MiniIOSurface.h`, `RedwoodGPU.cpp`
- Prior patches in `~/ios-akatsuki/akatsuki-dipper/xnu/patches/` (0276–0282 context) and ring logs under `~/ios-akatsuki/ring-gpufix*.txt`.

---

## 10) Phase 2a results (2026-12-13, gpu7/gpu8, improved 0283)

**Artifacts (for traceability):**
- Patch: `xnu/patches/0283-sweet-phase2a-instrumentation.patch` (commits `06b4645`, `a8a0c77` on `akatsuki-dipper`; pushed). Phase 2a gated by boot-arg `sweetfb_phase2a=1` (default off). Validated via `python3 tools/check-hunk-counts.py xnu/patches`.
- Builds/logs (user-flashed via `fastboot boot`, single image each):
  - **gpu7 (gpufix24):** kernel `/home/sky/Downloads/kernel.developmentgpu7.sweet`, image dir `tools/metal/out/gpufix24-kernelgpu7-phase2a-improved/`, log `~/ios-akatsuki/ring-gpufix24-phase2a-improved.txt` (shorter capture).
  - **gpu8 (gpufix25):** kernel `/home/sky/Downloads/kernel.developmentgpu8.sweet`, image dir `tools/metal/out/gpufix25-kernelgpu8-phase2a-improved/`, log `~/ios-akatsuki/ring-gpufix25-phase2a-improved.txt` (longer capture; user exercised apps/lock screen/home etc.).

### 10.1 What the instrumentation showed (enabled)
- Both runs logged: `SWEET SURF: phase2a instrumentation enabled` and `SWEET FB: phase2a instrumentation enabled`.
- **SweetSurface p2a (create):** logs caller (`proc_selfname`), `parentID`, `propsCount`, timestamp, and real values for watched keys when present (`OSNumber`/`OSString`) including observed `IOSurfaceWidth/Height/BytesPerRow/PixelFormat/BytesPerElement/AllocSize/CacheMode/IOSurfaceMemoryRegion/IOSurfaceName` (others omitted if absent). **No** `SWEET SURF p2a: wrap ...` entries observed.
- **SweetFramebuffer p2a:** periodic `present sample #... mask=...` (every ~300 presents when reached), `canonical-candidate ...` (rate-limited for canonical-looking single-layer candidates), and sampled `direct-flip ...` / `pool-flip ...` notes (gated by the same sampling counter). **No** `direct-flip` observed in gpu7/gpu8.
- **Terminology (define once, current tree):** `mask` is the per-layer present mask bitfield taken from the swap/present record (as used in `AppleCLCD::present`). `nReal` is the count of “real” layers considered in the DPU flip eligibility path (layers with mask bit set and not the boot/default FB surface id, per current code). In logs, the same `mask` value can appear with different `nReal` contexts (e.g. `nReal==0` rejects) — so **do not infer eligibility from `mask` alone**; Phase 2a must log `nReal`, `mask`, and a reject reason code per evaluation (E4).

### 10.2 Surface census (key findings)
**Canonical backboardd fullscreen (early, propsCount 11), dominant observed class for primary fullscreen path:**
- `backboardd`, `parentID=0`, `propsCount=11`. Example: `Width=1440, Height=2880, BytesPerRow=5888, PixelFormat=1111970369` (`0x42475241`, BGRA as logged), `BytesPerElement=4, AllocSize=16957440, CacheMode=1024, IOSurfaceMemoryRegion="PurpleGfxMem", IOSurfaceName="QuartzCore"`. `Offset/PlaneCount/IOSurfaceAddress/ElementW/H` not logged when absent.
- Adjacent kernel logs: `contig-cand ... 1440x2880 bpe=4 bpr=5888 off=0 sz=16957440 try=1`, then `contig alloc failed ... fallback`, then `seg ... len=16384 off=0 need=16957440` and create succeeded (e.g. ids 2/3) — **non-contiguous fallback observed** for this class.

**Other surfaces during activity (gpu8, 72 SURF p2a creates):**
- Many `propsCount=10` (backboardd/SpringBoard): common `PixelFormat=1647534392` (`0x62336138`) with `AllocSize=21381120, CacheMode=1792, Name="QuartzCore"` (and some other PFs such as `1999843442`) — **not** the canonical BGRA 1440×2880 bpr5888 class. Surrounding logs show varied bpr/plane/layout cases.
- **SpringBoard/CoreUI** small tiles (propsCount 6): BGRA (`0x42475241`) and LA08 (`0x4C413038`, PF 1279340600), various sizes — not fullscreen candidates.

### 10.3 SweetFramebuffer p2a / runtime (gpu7 vs gpu8)
- **gpu7 (short):** 2× `canonical-candidate` (sid2,sid3). No `present sample` / sampled `direct-flip`/`pool-flip` p2a lines (sampling not reached). Normal: pool-copy flips (`DPU zero-copy via pool...`) and `nReal=0 mask=0x80000007/0x1` rejects observed; **no `DPU zero-copy active`**.
- **gpu8 (longer):** 16× `canonical-candidate` (sid2/sid3). 6× `present sample` (`#300,#600,#900,#1200,#1500,#1800`, all `mask=0x1`), each paired with sampled `pool-flip` (sid2/sid3, `poolPhys 0xb8648000`, logged `bpr 5760` in that path). **0** `direct-flip`. Normal: pool-copy path and layer rejects observed; **no `DPU zero-copy active`**.

### 10.4 Implications (go/no-go inputs)
- **True direct DPU zero-copy from today’s canonical compositor surfaces is not feasible today** under current eligibility: surfaces are non-contiguous (contig fail → seg fallback, observed `need=16957440` vs `seg len=16384`), so presented path uses the permanent pool-copy fallback in observed runs.
- **Cache/ownership signal (important):** canonical backboardd swapchain surfaces report `CacheMode=1024` (`0x400`, write-combine) → GPU writes; WC is the intended/default mapping class for matching scanout slots (verify kernel/user/GPU mapping consistency). Other classes show `CacheMode=1792` (`0x700`) and mixed formats — do not generalize CPU-write assumptions.
- **Swapchain/geometry signals:** only sid2/sid3 observed as canonical candidates/pool-flip sources (depth ~2). Canonical `bpr=5888` is 256 B aligned (5760 rounded up); repack 5888→5760 is confirmed by logs. Direct-flip slot sizing must match the canonical class (e.g. 16,957,440 B) and stride 5888, not the old 16,588,800 B `fPool` sizing.
- Other formats/sizes appear during use (e.g. `0x62336138`, `0x77333072`, propsCount 10) and are treated as **fallback/convert candidates** unless proven DPU-scannable; eligibility must be strict (creator/role/properties/tags such as backboardd + `PurpleGfxMem` + `QuartzCore` + BGRA + canonical geometry + CacheMode `0x400`) with reject reason codes.
- **“0 direct-flip observed”** means 0283 did not implement direct flip and sampling was gated — it is **not** evidence of would-be eligibility. The required metric is would-be-eligible rate with reject reason codes per scene (E4).
- **Gate status: inconclusive.** The plan’s example thresholds were not written down before this data; gpu7/gpu8 lacked per-scene `nReal`/reject histograms with codes, lacked contiguity diagnostics (`kr`, free-run/segment-count/max-phys) at failure sites, lacked timing aggregates, and sampling was thin (gpu8: 6× present samples at every ~300 presents). Do **not** claim go/no-go from §10 alone.
- **Recommended next small round (one append-only, flag-gated patch + one boot cycle):** E1 no-copy upper bound (~10s/scene, compare present/frame intervals); E2 contiguity parity at SweetSurface failure site (log failed `kr`, diff vs FB pool alloc params, diagnostic retries once at 16,588,800 B and once without <4GB mask, log free-run/segment-count/max-phys); E3 FB-init soak allocating 3–4 extra 16,957,440 B slots (never bound) over ~10 boots; E4 1 Hz aggregates of `nReal`/`mask`/per-layer summary + reject reason codes tagged by scene with presents/sec; E5 memcpy/flip/wait timing (min/avg/max); E6 test GPU-completion wait before memcpy on copy path for artifact correlation.
- **Suggested thresholds (write before collecting the round):** in home/scroll/app fullscreen scenes ≥80% of presents are `nReal==1` canonical/would-be-eligible by the explicit predicate **or** a justified fallback plan; E1 shows meaningful gain (example: ≥15% frame-interval improvement, or memcpy+wait ≥20% of interval). If not met, deprioritize zero-copy and evaluate alternatives (e.g. D/E in §6 review notes); MDSS SMMU (A) is only a path if contiguity remains the blocker after E2/E3.
- **Decision guidance:** do **not** enable a behavioral direct-flip path for current canonical surfaces. Prioritize **contiguity/allocation strategy** for eligible fullscreen surfaces (E2/E3-driven), keep `fPool[2]` copy path permanent, plan pool **N≥3** with respring tests proving new canonical surfaces obtain slots, and enforce WC mappings consistently for canonical class.

### 10.5 Phase 2a follow-up run (2026-12-13, gpufix26, kernelgpu9/buildtreegpu9, 0284 + 0285)

**Artifacts:** kernel `/home/sky/Downloads/kernel.developmentgpu9.sweet` (built from `buildtreegpu9.tgz`, includes 0284 and the E3 timing fix 0285 applied for this test), image `tools/metal/out/gpufix26-kernelgpu9-p2a2-main/hakiosmetal-gpufix26-kernelgpu9-p2a2-main-boot.img`, log `~/ios-akatsuki/ring-gpufix26-p2a2-main.txt`. Cmdline included `sweetfb_p2a2=1 sweetfb_p2a2_e2=1 sweetfb_p2a2_e3=1 sweetfb_p2a2_e4=1 sweetfb_p2a2_e5=1` (E1/E6 off).

**Findings (gpufix26, short/early capture context noted):**
- `SWEET FB p2a2: enabled e1=0 e2=1 e3=1 e4=1 e5=1 e6=0` observed after early FB init (so E3 placed in `dpuFlipSetup()` would have run too early before parsing in the unpatched timing; **0285** moves parsing/check into `dpuFlipSetup()` before E3). In that captured log, **no `SWEET FB p2a2 E3:` lines** were recorded.
- **E2 (strong):** `SWEET SURF p2a2: enabled (e2=1)`. Repeated canonical contig attempts for `id=0 1440x2880 bpe=4 bpr=5888 off=0 sz=16957440 try=1` showed: `contig attempt flags=0x10013 (PhysContig)`, kernel `vm_page_find_contiguous` found no suitable run, `contig alloc failed ... fallback`, then `failed params ... flags=0x10013`. **DIAG1:** `size=16588800 flags=0x10013` → failed NULL (sampled). **DIAG2:** `size=16957440 flags=0x10003 (no PhysContig)` → succeeded as a non-contiguous IOBMD with first segment `segLen=16384` (released, `need=16957440`) in all sampled cases; normal path proceeded with segmented fallback (`seg ... len=16384 need=16957440`) creating backboardd/SpringBoard surfaces (e.g. BGRA `0x42475241` bpr5888 and `0x77333072` classes). This corroborates Phase 2a: contiguous 16.9 MB PhysContig allocation fails at runtime in observed attempts; non-contig allocation yields fragmented segments.
- **E4/E5:** **No** `SWEET FB p2a2 E4/E5 300win:` and **no** `SWEET FB p2a2 E5 ticks:` lines in that log (likely <300 instrumented presents in capture/window).

**Findings (gpufix27, kernelgpu10 a525bd3 with 0284+0285, short window):** Log `~/ios-akatsuki/ring-gpufix27-p2a2-main.txt`.
- `SWEET FB p2a2: enabled e1=0 e2=1 e3=1 e4=1 e5=1 e6=0` at init; **E3 present and succeeded:** `SWEET FB p2a2 E3: attempting 4x extra slots size=16957440 (canonical) with PhysContig` → `extra[0..3]` allocated contiguous: `phys 0xb9618000, 0xba644000, 0xbb670000, 0xbc69c000`, each `len 16957440` (held/not bound), `allocated 4/4 extra canonical slots`. This validates E3 timing fix (0285) and shows 4× canonical-sized PhysContig slots are allocatable at init in this boot state.
- **E2:** patterns consistent with gpufix26 for canonical `1440×2880 bpe4 bpr5888 sz16957440` (PhysContig attempts fail; DIAG1 16,588,800 B PhysContig fails; DIAG2 16,957,440 B no-PhysContig yields `segLen=16384` non-contig released). Also observed DIAG behavior for another class (`size 21381120`) failing contig/DIAG1 and DIAG2 yielding fragmented non-contig segment report as logged.
- **E4/E5:** **No** `300win`/ticks lines in this short capture (expected).

**Implications (delta):** E3 is now observable and succeeded at init (4/4 extra 16.9 MB contiguous slots held) under this boot — positive for physical feasibility of extra canonical slots at init, but **not** the same as proving long-term availability under all pressure/respring/soak without further tests. E2 remains a strong signal that runtime contiguous allocation of new canonical surfaces via the current SweetSurface contig path is failing and falls back to segmented/non-contig (segLen 16384). E4/E5 still need sustained/targeted runs (or lower debug window) to quantify would-be-eligibility and timing.


### 10.6 gpufix28–33: 60win capture fix and first complete E2–E5 dataset (2026-12-14/15, kernelgpu11/12/13)

**Build/patch chain:** gpufix28 (`kernelgpu11`, 0284+0285) and gpufix29 (`xnu-kernel11.zip`, +0286 300→60 window) still produced no E4/E5 60win/ticks in logs despite healthy boots. gpufix30 (no `sweetfb_keepon=1`) showed SpringBoard SIGSEGV crash loop in ring log (iOS setting/userdata state issue; resolved after userdata reflash, not a keepon/0286 regression). gpufix31 post-reflash boot was healthy (E3 4/4, E2 present) but still no 60win. gpufix32 (`xnu-kernelgpu12.zip`, 4210172, +0287 heartbeat) proved the counter path was alive (`SWEET FB p2a2 E4: presents=N (window target 60)` incrementing continuously to 591+) but no 60win/ticks/reset: `present()` took direct/pool-flip early-return paths before the end-of-function 60win emit. 0288 (`30521b5`, fixed by `d6aae77` to apply on top of 0287) emits+resets the 60win/E5 block before those early returns.

**Artifacts (this run):** kernel `/home/sky/Downloads/kernel.developmentgpu13.sweet` (CI build including 0284–0288, commit `d6aae77` patch fix), image `tools/metal/out/gpufix33-kernelgpu13-p2a2-main/hakiosmetal-gpufix33-kernelgpu13-p2a2-main-boot.img`, log `~/ios-akatsuki/ring-gpufix33-kernelgpu13-p2a2-main.txt`. Cmdline: same as gpufix32, no `sweetfb_keepon=1`, `cpus=8`, `sweetfb_p2a2=1 sweetfb_p2a2_e2=1 sweetfb_p2a2_e3=1 sweetfb_p2a2_e4=1 sweetfb_p2a2_e5=1`.

**E3 (boot prealloc, confirmed):** `allocated 4/4 extra canonical slots` (16,957,440 B, PhysContig, held/not bound) at phys `0xb961c000`, `0xba648000`, `0xbb6f4000`, `0xbc720000`. Confirms contiguous 16.9 MB PhysContig is feasible at early boot.

**E2 (contiguity, confirmed same pattern):** 70 `contig-cand` lines total (29 try=1 canonical-like, 41 try=0 small). try=1: 22× `1440x2880 bpr=5888 sz=16957440`, 4× `1440x2880 bpr=5760 sz=21381120`, 3× `1440x2880 bpr=5760 sz=20840448`. **0/29 contig ok.** 29/29 `contig alloc failed` (PhysContig). 29/29 DIAG1 (`size=16588800 flags=0x10013` same contig flags) failed NULL. 29/29 DIAG2 (`no PhysContig`) returned a buffer but physically fragmented (`segLen=16384`, need 16.9–21.4 MB; released). No canonical IOSurface full-screen buffer was physically contiguous.

**E4/E5 (first complete 60win capture, 23 completed windows + 1 in-progress = 24 windows started):** 0288 fix confirmed working (heartbeat advances and 60win emits+resets every 60 presents).
- Window 1 (boot/transition): `nReal(0/1/2+)=4/56/0 mask(1/other)=56/4 rej(layers/surf/rect/phys/nofind)=4/0/0/0/0`; fence cnt=60 min=39 avg=60 max=98; memcpy cnt=56 min=76576 avg=106313 max=171917; flip cnt=56 min=49 avg=88 max=359. The 4 layer-rejects match 4 logged `DPU flip reject layers: nReal=0 ...` events.
- Windows 2–23 (steady UI, 22 windows / 1320 presents): all `nReal(0/1/2+)=0/60/0 mask(1/other)=60/0 rej=0/0/0/0/0`; fence cnt=60 avg ~62–72 ticks (min 25–49, max 82–129); memcpy cnt=60 avg ~99k–134k ticks (min ~70k–77k, max ~163k–229k); flip cnt=60 avg ~74–94 ticks (min 48–60, max 96–1007, rare outliers). (Ticks are `mach_absolute_time()` units.)
- Observed present path: **pool-flip** (CPU memcpy into contiguous pool + DPU flip to pool phys). 8 `SWEET FB: DPU zero-copy via pool[...]` lines logged (flip_diag cap); **no** `DPU zero-copy active` (direct IOSurface-phys flip) observed. Pool slots seen: `pool[0]=0xb75f4000`, `pool[1]=0xb8648000` (bpr 5888).

**Go/no-go (explicit):**
- **Direct zero-copy (IOSurface phys → DPU): NO-GO for current IOSurface path.** Present-shape eligibility is excellent (steady state 100% single full-screen layer, mask==1, rect match implied by zero rejects), but the source IOSurface full-screen buffers are not DPU-scanout-eligible: 0/29 canonical PhysContig allocs succeeded and all DIAG2 no-PhysContig allocations were fragmented (segLen 16384). A contiguous physical range is required.
- **Pool-flip + CPU memcpy: KEEP as permanent safe fallback/current path.** It is active and stable in this log (no panic, no layer/phys rejects in steady state).
- **E3 prealloc feasibility: positive but not a scanout solution by itself.** 4/4 contiguous 16.9 MB slots can be allocated at boot; using them for scanout would require a different binding/surface-ownership strategy (and is out of current evidence).
- **Memcpy is the dominant measured cost** (~99k–134k ticks avg per present, 16.6 MB class) vs fence/flip (~60–90 ticks avg). Eliminating memcpy is the only meaningful zero-copy win target.

**Practical go/no-go thresholds for any future direct-flip attempt (before enabling behavior):**
1. Contiguity: >=99% of canonical full-screen present-eligible surfaces (1440x2880, bpr 5888/5760-aligned as applicable) are physically contiguous (`segLen >= need`) over >=3 boots and >=10 minutes active UI / respring stress.
2. Eligibility: steady-state E4 windows show >=99% `nReal==1 mask==1` with zero unexplained phys/rect/surf rejects for the target path.
3. Safety: no black/garbled/frozen frames, no panic, no fence starvation; pool-flip fallback remains available.
4. Performance: memcpy count drops to ~0 on the direct-flip path and frame pacing/copy cost improves measurably vs pool-flip baseline (same scene).
5. Rollout: keep `fPool[2]` CPU-copy path permanent; do not unify `fPool[2]` with any new scanout pool until (1)-(4) pass.

**Next work (evidence-driven):** do not enable direct-flip on IOSurface phys. Investigate a contiguous-backing strategy (e.g. make canonical scanout-eligible surfaces use preallocated contiguous memory / bind E3-style slots into the surface lifecycle) behind a new default-off flag; keep instrumentation; re-run E2-E5 after any allocator/backing change.


### 10.7 gpufix34: E7 contiguous-slot bind — first direct zero-copy (2026-12-15, kernelgpu14, `2382ef5`+0289)

**Build/patch:** 0289 (`xnu: add 0289 Phase 2a E7 bind canonical surfaces to contiguous slots`, `2382ef5`) on top of 0284–0288. When `sweetfb_p2a2=1 && sweetfb_p2a2_e7=1`, E3 allocates 4× 16,957,440 B PhysContig slots (as before) and canonical 1440x2880 BGRA surface creates that fail fresh contig alloc bind a free E3 slot as backing (retain+reuse; released on surface free). Fallback unchanged when e7 off / no slot fits / no slot free.

**Artifacts:** kernel `/home/sky/Downloads/kernel.developmentgpu14.sweet` (gpu14), image `tools/metal/out/gpufix34-kernelgpu14-p2a2-e7/hakiosmetal-gpufix34-kernelgpu14-p2a2-e7-boot.img`, log `~/ios-akatsuki/ring-gpufix34-kernelgpu14-p2a2-e7.txt` (465929 B, 9 completed 60win windows; log pulled mid-10th window). Cmdline same as gpufix33 plus `sweetfb_p2a2_e7=1` (no `sweetfb_keepon=1`, `cpus=8`).

**E3/E7 init (confirmed):** `enabled e1=0 e2=1 e3=1 e4=1 e5=1 e6=0 e7=1`. 4/4 extra canonical slots allocated (PhysContig, 16,957,440 B): `extra[0]=0xb959c000`, `extra[1]=0xba648000`, `extra[2]=0xbb674000`, `extra[3]=0xbc6a0000` (`e7 bind enabled`).

**E7 binding (confirmed):** 16 binds / 14 releases / 5 `no free extra slot` (all 5 were size-mismatch: alloc 21,381,120 or 20,840,448 > slot 16,957,440; no "all slots busy" case). Bound surfaces were bpr=5888 alloc=16,957,440 (full contiguous segLen). Slots 0 and 1 were bound early and remained pinned (long-lived surfaces); slots 2 and 3 churned across later surfaces. Example: `bound canonical id=0 to extra[0] phys=0xb959c000 segLen=16957440 ... bpr=5888` and matching `released extra[3] from id=17` etc. (Instrumentation note: bind/seg log prints `id=0` because id is logged before `sweet_surface_publish()` assigns it; release logs show real ids — cosmetic only, not behavioral.)

**E2 (same contiguity pattern):** 48 contig-cand (21 try=1, 27 try=0). Canonical fresh PhysContig allocs still fail; E7 slot bind is the fallback that provides contiguity for bpr=5888 16.9 MB surfaces.

**Present path / direct zero-copy (confirmed):** 4 logged `SWEET FB: DPU zero-copy active: sid={2,3} phys=0xb959c000/0xba648000 len=16957440 bpr=5888` (flip_diag cap; path continued). **0** `DPU zero-copy via pool` lines. **0** `DPU flip: using pool` / CPU-blit / bpr-mismatch lines. The active scanout phys values match E7 slots 0/1 exactly.

**E4/E5 (9 completed 60-present windows, 540 presents):**
- Window 1: `nReal(0/1/2+)=2/58/0 mask(1/other)=58/2 rej(layers/surf/rect/phys/nofind)=2/0/0/0/0` (matches 2 `DPU flip reject layers: nReal=0`); fence cnt=60 min=40 avg=63 max=94; **memcpy cnt=0**; **flip cnt=0**.
- Windows 2–9 (steady UI, 8 windows / 480 presents): all `nReal(0/1/2+)=0/60/0 mask(1/other)=60/0 rej=0/0/0/0/0`; fence cnt=60 avg ~61–66 ticks (min 38–50, max 80–113); **memcpy cnt=0 min=0 avg=0 max=0; flip cnt=0 min=0 avg=0 max=0** (direct-flip path does not memcpy and does not record memcpy/flip ticks; fence only).

**Health:** no panic, no SIGSEGV/SIGBUS/crash loop. Only boot-time panic-buffer flush lines.

**Go/no-go update (evidence-based):**
- **Direct IOSurface→DPU zero-copy: FEASIBLE (mechanically proven) when surface backing is physically contiguous.** gpufix34 shows stable direct scanout of E7-bound contiguous IOSurfaces for 540+ presents with zero memcpy, zero pool-flip, zero rejects in steady state.
- **Not yet "done/production-ready".** Coverage is partial: only bpr=5888 / 16,957,440 B canonical surfaces are slot-bound (5 larger bpr=5760 canonical candidates were size-mismatched and fell back to non-contig). Slot pool is small (4 slots, 2 pinned long-lived) and hardcoded to one size. The mechanism depends on E3 preallocated slots rather than solving general IOSurface contiguity.
- **CPU-copy-into-pool fallback remains permanent** (and is still needed for non-fitting / non-eligible cases).
- **Decision:** keep E7 as default-off diagnostic/bring-up evidence. Next step before any default-on behavior: (1) fix cosmetic id logging (log after publish / pass real id), (2) size slots to cover bpr=5760 canonical allocs too (or allocate per-size), (3) confirm >=99% canonical present-eligible surfaces are contiguous over >=3 boots + >=10 min active UI/respring stress, (4) verify no black/garble/freeze and sustained direct-flip (memcpy=0) under stress, (5) only then consider gating policy/defaults; do not unify `fPool[2]` with scanout pool.


### 10.8 gpufix35: E7 slot-size fix (0290) — bpr=5760 covered, 1020 presents memcpy=0 (2026-12-15, kernelgpu15, `6988c46`)

**Build/patch:** 0290 (`xnu: add 0290 Phase 2a E7 slot size cover bpr=5760 and clarify bind log`, `6988c46`) on top of 0289. Slot size bumped to 21,381,120 B (canonical-max) to cover bpr=5760 allocs (20,840,448 / 21,381,120) in addition to bpr=5888 (16,957,440). Bind log clarified as `prepub-id`.

**Artifacts:** kernel `/home/sky/Downloads/kernel.developmentgpu15.sweet` (gpu15), image `tools/metal/out/gpufix35-kernelgpu15-p2a2-e7/hakiosmetal-gpufix35-kernelgpu15-p2a2-e7-boot.img`, log `~/ios-akatsuki/ring-gpufix35-kernelgpu15-p2a2-e7.txt` (499,730 B, 17 completed 60win windows; pulled mid-18th). Same cmdline as gpufix34 (`e2-e5+e7=1`, no `sweetfb_keepon=1`, `cpus=8`).

**E3/E7 init (confirmed):** `enabled e1=0 e2=1 e3=1 e4=1 e5=1 e6=0 e7=1`. 4/4 slots allocated (PhysContig, **21,381,120 B canonical-max**): `[0]=0xb961c000 [1]=0xbaa80000 [2]=0xbbfe4000 [3]=0xbd448000` (`e7 bind enabled`).

**E7 binding (0290 confirmed):** 16 binds / 13 releases / 10 `no free extra slot`. **No size-mismatch misses.** Bind mix: 10× alloc=16,957,440 bpr=5888, 2× alloc=20,840,448 bpr=5760, 4× alloc=21,381,120 bpr=5760 (bpr=5760 now covered). All 10 misses were **busy-exhaustion** (`alloc=16957440 count=4 size=21381120`) — 4-slot pool fully occupied (slots 0/1 pinned long-lived; slots 2/3 churned). Missed surfaces fell back to normal alloc (non-contig risk remains for those specific surfaces).

**Present path / direct zero-copy (confirmed):** 4 logged `SWEET FB: DPU zero-copy active` (flip_diag cap; path continued) — sids 2/3, phys `0xb961c000`/`0xbaa80000` (slots 0/1), len 21,381,120 bpr=5888. **0** `DPU zero-copy via pool`, **0** pool-flip/CPU-blit/bpr-mismatch.

**E4/E5 (17 completed 60-present windows, 1020 presents):**
- Window 1: `nReal(0/1/2+)=3/57/0 mask(1/other)=56/4 rej(layers/surf/rect/phys/nofind)=3/0/0/0/0` (matches 3 `DPU flip reject layers: nReal=0`); fence avg=57 min=41 max=89; **memcpy cnt=0; flip cnt=0**.
- Windows 2–17 (steady UI, 16 windows / 960 presents): all `nReal(0/1/2+)=0/60/0 mask(1/other)=60/0 rej=0/0/0/0/0`; fence avg 59–66 (min 38–47, max 75–115); **memcpy cnt=0; flip cnt=0** for every window.

**Health:** no panic, no SIGSEGV/SIGBUS/crash loop (boot-time panic-buffer flush only).

**Go/no-go update:**
- **Direct zero-copy remains FEASIBLE and now covers all observed canonical alloc sizes** (bpr=5888 + bpr=5760) when bound. 1020 presents with memcpy=0 / no pool-flip / no steady-state rejects.
- **Remaining coverage gap:** 4-slot pool exhaustion (10 busy misses this run). No observed fallback in sampled windows, but a missed canonical surface could be presented under different pressure → would fall back to pool-flip (safe, but loses zero-copy). Next tuning knob (default-off): increase slot count (e.g. 6–8) or make count configurable, balancing wired memory (21.4 MB/slot).
- **Still required before any default-on:** >=3 boots + >=10 min active UI + respring stress with memcpy=0 dominant and no black/garble/freeze/panic; confirm no busy-miss on presented surfaces (or enlarge pool). Keep CPU-copy-into-pool fallback permanent; do not unify `fPool[2]`.


### 10.9 gpufix36: E7 slot-count knob (0291, e3n=6) — busy misses eliminated (2026-12-15, kernelgpu16, `3e38216`)

**Build/patch:** 0291 (`xnu: add 0291 Phase 2a E7 configurable slot-count knob (default 4, max 8)`, `3e38216`). Boot-arg `sweetfb_p2a2_e3n` (default 4, clamp 1..8). This run used `e3n=6`.

**Artifacts:** kernel `/home/sky/Downloads/kernel.developmentgpu16.sweet` (gpu16), image `tools/metal/out/gpufix36-kernelgpu16-p2a2-e7n6/hakiosmetal-gpufix36-kernelgpu16-p2a2-e7n6-boot.img`, log `~/ios-akatsuki/ring-gpufix36-kernelgpu16-p2a2-e7n6.txt` (553,436 B, 10 completed 60win windows; pulled mid-session). Cmdline as gpufix35 plus `sweetfb_p2a2_e3n=6`.

**E3/E7 init (confirmed):** `attempting 6x extra slots size=21381120 (canonical-max) ... allocated 6/6` (`0xb961c000, 0xbaa80000, 0xbbee4000, 0xbd448000, 0xbe8ac000, 0xbfd10000`).

**E7 binding:** 34 binds / 31 releases / **0 `no free extra slot`** (vs 10 busy misses at 4 slots in gpufix35). Bind mix: 27× bpr=5888/16,957,440, 4× bpr=5760/20,840,448, 3× bpr=5760/21,381,120.

**Present path / E4/E5 (10 windows / 600 presents):** 4 logged `DPU zero-copy active` (flip_diag cap; slots 0/1 phys). **0** pool-flip. Window 1: `nReal(0/1/2+)=3/57/0 mask=55/5 rej=3/0/0/0/0` (3 early nReal==0 rejects). Windows 2–10: all `nReal=0/60/0 mask=60/0 rej=0`; **memcpy cnt=0, flip cnt=0** every window; fence avg 59–69. No panic/SIGSEGV/SIGBUS/crash loop.

**Go/no-go update:** direct zero-copy remains mechanically proven and now has full canonical-size coverage + no busy misses at `e3n=6` in this run. Memory cost is material (6×21.4 MB = ~128 MB wired, default-off). Remaining before any default-on/gating change: >=3 boots + >=10 min active UI + respring stress, confirm no presented-surface fallback (memcpy stays 0), no black/garble/freeze/panic, and decide acceptable memory/default policy. CPU-copy-into-pool fallback stays permanent; do not unify `fPool[2]`.


### 10.10 gpufix37: E8 cadence/FPS diagnosis (2026-12-15, kernelgpu17, `bbbb3b3`)

**Build/patch:** 0292 (`xnu: add 0292 Phase 2a E8 cadence/fps/present-path instrumentation`, `bbbb3b3`) on top of 0291. Adds `SWEET FB p2a2 E8` window summary (gated by existing `sweetfb_p2a2=1 sweetfb_p2a2_e5=1`): window wall-clock ticks + ns/ms conversion (timebase logged once), present interval min/avg/max, present() total min/avg/max, path counters (`direct/pool/cpublit/skip`), swap-call count, fps_x10.

**Artifacts:** kernel `/home/sky/Downloads/kernel.developmentgpu17.sweet` (gpu17), image `tools/metal/out/gpufix37-kernelgpu17-p2a2-e7n6-e8/hakiosmetal-gpufix37-kernelgpu17-p2a2-e7n6-e8-boot.img`, log `~/ios-akatsuki/ring-gpufix37-kernelgpu17-p2a2-e7n6-e8.txt` (535,682 B, 14 completed 60-present windows). Cmdline: gpufix36 baseline (`sweetfb_p2a2=1 e2=1 e3=1 e4=1 e5=1 e7=1 e3n=6`, `cpus=8`, no `sweetfb_keepon=1`).

**Timebase:** `1000000 ticks = 52,083,333 ns` (19.2 MHz).

**E8 results (14 windows, 840 presents):**
- Window 1 (boot): `fps_x10=5 window_ms=113217 interval avg_ms=1918 max_ms=75453 present_total avg_us=30 max_us=94 fence avg=58 memcpy=0 flip=0 path direct=57 pool=0 cpublit=3`.
- Windows 2–4: `fps_x10=56/63/39` (heavy/early UI), interval avg 179/161/255 ms, present_total avg 24–26 us, fence avg 57–59, memcpy/flip 0, direct=60.
- Window 5: `fps_x10=240` (simpler moment), interval avg 42 ms, present_total 25 us.
- Windows 6–8: `fps_x10=76/79/159`, interval avg 133/127/63 ms.
- Windows 9–11 (simple screen, user-reported smooth Wi‑Fi/settings-like): `fps_x10=405/436/471` (`40.5/43.6/47.1 fps`), interval avg 25/23/21 ms, present_total avg 27–30 us (max 104 us), fence avg 63–66 ticks, memcpy/flip 0, direct=60.
- Windows 12–14 (heavier/complex again): `fps_x10=96/124/69`, interval avg 105/81/146 ms.

**Conclusion (evidence-based):**
- **Kernel present/scanout path is not the bottleneck.** `present_total` ~24–30 us avg (max ~104 us), fence wait ~3 us avg (58–66 ticks @ 19.2 MHz), memcpy/flip 0, direct zero-copy active. The display/scanout path can sustain ~47 fps on simple scenes (and is not the limiter there).
- **Bottleneck is upstream frame production (render pace).** Present interval scales with scene complexity (21 ms simple → 127–1918 ms complex) while kernel present cost stays flat. This points to GPU/Metal render work and/or CPU-side command build / WindowServer pacing waiting for render completion (HakiosMetal/Metal translation + freedreno/turnip + A630 GPU execution/driver overhead), not to DPU flip/copy.
- The zero-copy scanout work remains valid (copy removed; simple scenes prove near-60-capable path) but next FPS gains must come from the render/driver stack.

**Next instrumentation/fixes added (default-off, need CI build):**
- 0293 (`xnu: add 0293 sweetgpu_prof submit/wait timing instrumentation`, `395c7ee`): `sweetgpu_prof=1` logs per-window GPU submit/wait ioctl counters (submit count/dwords/CPU ticks, wait count/blocked/already/timeout/wait ticks, fence last/done/lag). Use to distinguish GPU-execution-bound (waits blocked, large wait_ms) vs CPU/userspace-bound (waits return already-done, low wait_ms but slow frame cadence).
- 0294 (`xnu: add 0294 sweet_ddrmax fixed DDR/MC0+SH0 vote test knob`, `fc7c311`): `sweet_ddrmax=1` pins SDM845 Apps RSC BCM vote for MC0/SH0 to 16/16 once (default off). Rationale: dipper-xnu reported DDR idled at 2/16 and boosted on activity; low DDR bandwidth is a plausible A630/UI complexity bottleneck on the same SoC. Conservative fixed-max test (no dynamic governor/restore); skip if TCS busy.
- 0295 (`xnu: fix 0293 sweetgpu_prof to hook IOKit submit path`, `601542d`, wait hook 0296 reverted `62312a1` then removed): 0293 instrumented BSD ioctl path only; actual Metal/freedreno workload uses `SweetAdrenoUserClient` (IOKit), which calls `sweet_gpu_submit()` directly. 0295 moves submit profiling into `sweet_gpu_submit()` and exports `sweet_gpu_prof_is_enabled()`/`sweet_gpu_prof_note_wait()`; IOKit `waitFence()` instrumentation was attempted but reverted due to patch/compile fragility (deferred).

### 10.11 gpufix38: DDR max applied, prof gap found (2026-12-15, kernelgpu18, `5596aa5`)

**Artifacts:** kernel `/home/sky/Downloads/kernel.developmentgpu18.sweet` (gpu18, `5596aa5`), image `tools/metal/out/gpufix38-kernelgpu18-p2a2-e7n6-e8-prof-ddrmax/hakiosmetal-gpufix38-kernelgpu18-p2a2-e7n6-e8-prof-ddrmax-boot.img`, log `~/ios-akatsuki/ring-gpufix38-kernelgpu18-p2a2-e7n6-e8-prof-ddrmax.txt` (486,768 B, 12 E8 windows). Cmdline: gpufix37 baseline + `sweetgpu_prof=1 sweet_ddrmax=1`.

**Results:**
- DDR vote applied: `SWEET DDR: vote 16/16 MC0=0x50000 SH0=0x5003c irq=0x1 status=0x10101/0x10101 done=1`.
- `sweetgpu_prof` enabled but **no `SWEET GPU prof window` lines** (0) from that build (0293 hooked BSD ioctl path only; 0295 hooks IOKit submits in `sweet_gpu_submit()`). Waits from IOKit `waitFence()` not instrumented (0296 attempted, reverted).
- E8 (12 windows, rough manual compare): fps_x10 = 7/60/47/54/103/420/281/157/383/93/93/213; present_total avg 20-26 us, fence ~2.5-3.4 us, memcpy/flip 0, direct path. Still scene-complexity-dependent (4.7–42 fps range) with DDR pinned max.

**Next:** build kernelgpu19 with 0295 (submit profiling in `sweet_gpu_submit()`) + `sweetgpu_prof=1 sweet_ddrmax=1`; even without IOKit wait counts, submit_win may trigger `SWEET GPU prof window:` logs (submit timing/dwords) to help attribute CPU-side submit overhead.

---

*End of draft (updated 2026-12-15 with gpufix38 DDR/prof-gap result; 0295/0296 fix prof hook). Proceed in order: **Phase 2a (instrumentation, default-off, gated)** → **Phase 2b (pool+backing, display output unchanged by default)** → **Phase 3 (direct flip with prerequisites)** → Phase 4/5 as informed. Implementation uses append-only patches under `xnu/patches/` with `python3 tools/check-hunk-counts.py xnu/patches` before pushes; provide exactly one boot image + exact `fastboot boot` + log checklist per test.*
