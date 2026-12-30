# FPS optimization priorities

The reference is one 300-present window ending at present 6901 on Apple M4,
Metal 4, 960×540 with MetalFX, in The Last Guardian. It recorded 38.4 renderer
FPS with no skipped draws. CPU, GPU and wait intervals overlap. Their durations
cannot be added or treated as achievable savings.

| Priority | Work | Reference cost or count per frame | Potential |
|---|---|---|---|
| 1 | Compute shader compiler and wave64 | 10.28 ms GPU | Very high |
| 2 | CPU command processor | 15.6 ms elapsed | Very high |
| 3 | Asynchronous compute and graphics overlap | 6.5 ms waiting across all causes | Very high |
| 4 | Lossless render-target compression | Bandwidth cost unmeasured | High |
| 5 | Shadow and depth passes | 2.88 ms across three 2048² depth passes | High |
| 6 | Render pass merging | 30 passes | High |
| 7 | Compute batching and barriers | 660 dispatches, 154 barriers | High |
| 8 | GPU-driven indirect draws | 68 user SGPR fallbacks, now 1 | Mostly done |
| 9 | Encoder resource binding | 8.3 ms CPU for the whole encoder | Medium–high |
| 10 | Shader and pipeline prewarming | Compilation stalls during transitions | Frame stability |

Development order starts with the compute compiler, then compute batching,
the command processor, compression, queue overlap, and render passes and
indirect draws. Use offline comparisons and native regressions during
development. Reserve the combined gameplay comparison for a separate run.

The [compiler patch log](gcn-recompiler-custom-patches.md) records the
wave64 changes and regression coverage.

## Priority 1 offline results on Apple M4

The saved fur simulation shader produced identical output in seven test cases
with synthetic inputs. Its generated code went from 16 to 14 threadgroup
barriers and from 829 to 424 unsigned 32-bit selects in the compiler IR.
GPU timings varied in both directions across runs.

A separate two-register lookup benchmark checked 524,288 lane results per
dispatch over 101 pairs. Median GPU time fell from 254 to 23 µs with 12
candidate registers and from 578 to 93 µs with 81. These figures apply only
to the isolated lookup. The combined gameplay run below cannot isolate this change.

## Compute batching and barriers on Metal 4

Main-queue DMA fills and copies now share the compute encoder with dispatches.
Metal 4 waits at the next dependent command, combining repeated requests
and letting the next encoder's queue barrier cover any trailing request.
Copies still order both sides, including access through aliased guest buffers.
Metal 3 keeps separate blit encoders.

On Apple M4, the mixed sequence in `TestMetalIndirectRectList` went from
eight in-encoder barriers to four. It includes a GPU-written indirect
dispatch, a copy and explicit synchronization requests. The DMA regression
in `fence_order.mm` checks four transfers in one encoder with three barriers.
These counts describe the tests only.

The per-frame barrier metric now counts emitted barriers inside backend
compute encoders, including automatic Metal 4 copy barriers. It excludes
queue barriers at encoder starts. The original 154 counted selected renderer
requests. Reprofile both versions with the same counter before comparing
frame totals.

## Command processor results on Apple M4

The 15.6 ms reference measures elapsed time inside submission processing,
including waits. The profiler now labels this value `CP (wall)`. The figures
below are isolated medians from 101 timed batches, without gameplay.

| Operation | Before | After |
|---|---:|---:|
| Saved fur shader compatibility lookup | 170 ns | 89 ns |
| Vertex attribute descriptor lookup | 87 ns | 55 ns |
| Graphics context register packets | 133 µs | 73 µs |
| Graphics shader register packets | 114 µs | 61 µs |
| Mixed graphics register packets | 216 µs | 182 µs |
| Compute register packets within the queue block | 112 µs | 49 µs |
| Mixed compute register packets | 281 µs | 242 µs |

The two lookup cases went from two C++ allocations to zero per call.
Changing each of the 60 flattened descriptor words in turn gave identical
lookup decisions across builds. The synthetic packet batches each contain
16,384 register packets. Checks covered the register files, extent hints
and compute ring progress. The permanent boundary tests run with
`scripts/test-gnm-fence-order.sh` against a native build.

## Lossless color targets on Apple M4

Private, single-sample 2D color targets of at least 65,536 pixels start with
render and sample usage when possible. This lets Metal choose
[lossless compression](https://developer.apple.com/documentation/metal/optimizing-texture-data).
Linear and sRGB views share the backing. Other format views and storage writes
can require a new allocation and a preserving copy. A standalone full clear
of a new single-slice target skips the initial guest upload.

The synthetic test alternated the old and new usage flags over 12 full-screen
RGBA8 passes between two private textures. Each pass after the first read the
previous result and rotated RGB. Results below are the median of three runs
of 81 paired GPU timings per case, excluding readback. All 972 output pairs
matched byte for byte.

| Input | GPU time reduction at 960×540 | GPU time reduction at 1920×1080 |
|---|---:|---:|
| Repeating blocks | 8.0% | 69.7% |
| Pseudorandom RGB | 3.5% | 18.8% |

These timings isolate the descriptor change. They exclude upgrades, game
shaders and CPU work. Actual bandwidth, compression ratio and game FPS
remain unmeasured.

## Combined 720p gameplay check on December 21

The Last Guardian ran on M4 with Metal 4 and MetalFX from 1280×720 to 1920×1080.
Each row covers 300 presents with zero skipped draws. The first two rows have
similar work counts, but the camera and game state were uncontrolled.

| Run and ending present | Renderer FPS | Draws/frame | Dispatches/frame | GPU busy ms | CP wall ms | Encoder CPU ms |
|---|---:|---:|---:|---:|---:|---:|
| Earlier scaled run 6901 | 30.8 | 1263 | 697 | 26.3 | 16.6 | 8.4 |
| Combined build 6901 | 34.9 | 1267 | 682 | 22.6 | 17.0 | 9.5 |
| Combined build 8101 | 30.6 | 1625 | 633 | 24.7 | 19.5 | 11.3 |
| Combined build 8401 | 27.3 | 1966 | 633 | 25.5 | 23.3 | 14.5 |

The presenter dropped 564 of the final 600 frames. The log does not establish
why. Exclude that interval from displayed FPS comparisons.

- **Compute shaders (1)**. The first compiler pass is complete. Time individual
  kernels within normal batches before further wave64 work. For startup and
  transitions, prioritize pipeline warm-up (10). The encoder waited 2173 ms
  across 12 background kernel compilations, with a 723.3 ms maximum.
- **Command processor (2)**. Register packet and lookup optimizations passed
  offline tests. Measure active CPU time separately from waits inside submission
  processing. Profile encoder resource binding (9) in draw-heavy scenes.
- **Queue overlap (3)**. Identify which waits block independent work before
  changing scheduling. The 6.7 ms waiting at present 6901 includes all causes.

## Second CPU pass on Apple M4

The 720p session above skipped 176,674 unchanged texture uploads between
seconds 183 and 193. The saved CPU profiles show the encoder checking those
guest bytes inside texture binding. The cache now uses its eight independent
hash lanes for both whole pages and sampled blocks. The probe positions,
final bytes and rotating page checks are unchanged. A lookup also scans
the entries at one address once to select both the newest and the covering
color target. A newer partial write still triggers the prefix check.

Median thread time per unchanged texture refresh, including submission
invalidation amortized over eight textures, measured in three runs of
101 batches of 1,024 lookups each with the native Metal cache.

| RGBA8 texture | Before | After |
|---|---:|---:|
| 32×32 | 701 ns | 168 ns |
| 64×64 | 697 ns | 199 ns |
| 256×256 | 699 ns | 208 ns |
| 512×512, three mip levels | 216 ns | 99 ns |

These are isolated CPU costs. Measure gameplay separately. Each 300-present
log now includes submission thread CPU time alongside CP wall time. Both
start after the submission lock is acquired. The old sync counter named
`other` was specific to indirect argument reads (583 calls in the last
300 presents). It is now labeled `indirect_args`. The count alone cannot
attribute all GPU wait time to these calls.

## GPU offsets for indexed indirect draws

The PM4 walker checks whether later packets in the same stream overwrite
the draw's base vertex and start instance registers before any possible
use. For eligible indexed triangle lists without a fetch shader, the
renderer requests the compiler's indirect vertex variant. It reads the
offsets from Metal and reconstructs the local vertex and instance IDs.
Live registers, uncertain packet order, unsupported shaders and pending
variants retain CPU fallback.

The native PM4 test writes the record on the GPU. The eligible case submits
the copy and draw together. The control case leaves the registers live,
requiring a CPU read. The separate pixel test checks the generated shader
on both backends. In a warm synthetic run of 101 alternating pairs on M4,
each backend recorded 101 waits and 202 commits for the control, versus
zero waits and 101 commits for the eligible draws.

| Backend | Median submission wall time, control → eligible | Median CP thread time, control → eligible |
|---|---:|---:|
| Metal 4 | 269.75 → 19.88 µs | 13.17 → 7.08 µs |
| Metal 3 | 184.58 → 21.50 µs | 12.17 → 6.92 µs |

The timings exclude the final flush. The test measures submission latency
for one synthetic draw. Game coverage and FPS remain unmeasured. Compare
`indirect draws using GPU SGPR offsets`, `user-sgpr`, `indirect_args` and
skipped draws over matching 300-present windows.

### Longer look-ahead and the check at each draw

The Last Guardian issues 68 such draws per frame, and the walker first
rejected all of them. In a gameplay capture, 55 were followed by another
indirect draw that replaces both registers. The other 13 were followed by
direct draws. The walker now handles both:

- A following indirect draw counts as a write to the registers it names,
  unless it is predicated. The CPU path writes them for empty draws too.
- A direct draw blocks the GPU path only if its vertex program may read the
  registers. The program must load them (`USER_SGPR`) and not replace them
  first. The check decodes scalar loads, constant moves, `S_WAITCNT` and
  `S_NOP` in the first 16 dwords. Anything else counts as a read.
- Fences, waits, copies, direct dispatches and constant engine counters
  access no VS register and are passed over.

The guest may replace a program after the walker looked at it. The command
processor therefore remembers the address of each skipped value and checks
the current program again before every draw. If it may read the register,
the value is fetched after a full GPU sync. Any write to the register drops
the address. The remaining gap needs a program replaced behind a wait, a new
program that reads the register, and a record overwritten in the meantime.

`pm4_registers.mm` covers packet order, program openings and replaced
programs. `fence_order.mm` covers paired and predicated draws on both
backends.

M4, 1280×720 with MetalFX to 1080p, no FPS cap, 600 gameplay frames per run,
zero skips, peak thermal level 2 in every run. Order: new, old, old, new.

| Per frame | Old | New |
|---|---:|---:|
| FPS | 28.6, 27.6 | 35.9, 36.8 |
| GPU busy ms | 24.3, 24.5 | 24.0, 23.9 |
| GPU idle ms | 10.7, 11.8 | 3.9, 3.3 |
| Draws using the CPU path | 68 | 1 |
| `indirect_args` syncs | 1.95 | 1 |

One scene was measured and the camera is not fixed. One draw per frame still
takes the CPU path, for a reason not yet identified. Set `TLG_RES=720` for
`compare` and `timeline` to repeat this, and `TLG_FPS_CAP=30` to keep the cap.

## CPU and encoder overlap for indirect draws

The command processor can reuse a writer check for a 16 KiB guest page
across read-only draws. It still checks aliases and reads each record.
A possible shader write, overlapping color target or intervening encoder
job ends reuse. Pending writes and callbacks anywhere on the page prevent
reuse even if the current record is safe.

On Apple M4, a synthetic PM4 submission repeated the indexed draw from
`CheckIndirectOffsets` 68 times, with live user SGPRs, 32-byte record
spacing on one page and no intervening writers. Both runs used 10 warmups
and 101 timed submissions each, excluding the final GPU wait. The optimized
path avoided 67 encoder sync calls per submission with no skipped draws.

| Backend | Median submission time before, two runs | After, two runs |
|---|---:|---:|
| Metal 4 | 382.96 / 312.67 µs | 85.83 / 85.00 µs |
| Metal 3 | 325.21 / 314.46 µs | 84.25 / 84.62 µs |

This measures a favorable sequence. Check `indirect encoder syncs avoided`
over matching 300-present windows for actual game coverage. FPS is unmeasured.

## Async compute after a graphics wait

The earlier M4 async run recorded 97,028 jobs on Main due to a cross-queue
wait in presents 6901–7200. Only 15,635 jobs ran on the second queue.
These counts cover all jobs, including those with other reasons to stay on
Main. They cannot predict the benefit of changing the wait.

With `PS4_GNM_ASYNC_COMPUTE=1`, eligible compute work can resume on the
second queue once the graphics submission it depends on has been committed.
One GPU event orders the queues. Successful compute completion also proves
that the graphics generation it waited for has finished, even when Metal 4
delays feedback. Each submission still retires its own resources. Unknown
producers keep compute on Main for the rest of the submission.

`scripts/test-gnm-fence-order.sh` exercises a buffer copy and a compute
dispatch while later graphics is blocked. It checks label order, output,
the reverse dependency and unknown producers. Metal 3 and 4 passed on M4.
This tests independent progress. Gameplay FPS and visual correctness still
need a matched comparison. Keep the single-queue default and compare
`m4-async.log` with `m4-play.log` at the same resolution and camera position.
Check frame times, skipped draws, queue waits and compute encoder counts.

## Async sampled textures

A saved frame contained 44 compute-ring dispatches with one 4×4 or 128×128
sampled texture. Eligible single-level 2D textures up to 64 KiB can use a
CPU-uploaded cache entry on the second queue. A refresh replaces a version
that async work may still read. Pending GPU writes, aliased memory, depth,
storage and GPU-owned surfaces stay on the original path. The async log's
`sampled` count measures successful dispatches over 300 presents.

The native fence test checks two dispatches separated by a guest texture
update with the first dispatch gated, then a GPU fill followed by a sample
on Main. Run it on both backends with `scripts/test-gnm-fence-order.sh`.

### Native 1080p compute baseline, 2026-12-21

Before the barrier change, Metal 4 with MetalFX off averaged 24.90 renderer FPS
over frames 4801–6000, with 32.12 ms GPU time and 16.95 ms in compute.
The last 900 frames averaged 25.95 FPS with zero skipped draws or dispatches.
The older 22.41 FPS run had 2,096 skips and different movement, so it cannot
establish a causal speedup.

In isolation, narrowing nine fences in each of two cached Metal shaders
(`97bfce87f568b39f` and `f59217316e11bace`) saved about 0.15 ms combined
per dispatch pair at 1920×1080. Three runs of 81 alternating pairs per shader
gave 7.1% and 5.9% lower execution times. All 54 sampled outputs matched
byte for byte on synthetic inputs. This tested edited Metal source. Verify
the regenerated shaders and measure warmed gameplay before assigning an FPS gain.

### Wave64 tile experiment, 2026-12-21

Using the previous narrow-fence variant as baseline, removing three constant
votes and nine split stores reduced the two cached shaders above from 23 to
11 workgroup barriers each. In three runs of 81 alternating pairs per shader,
median paired execution time fell by 8.1% and 6.0%, about 0.14 ms combined.
All 54 sampled 1080p outputs matched byte for byte. These are isolated Metal
source edits with synthetic data. The separate compiler regression exercises
the same access pattern from GCN. Gameplay impact is unmeasured.

Cooperatively loading a 12×10 depth tile reduced 960 source reads to 120 per
8×8 group but increased median time by 4.2–4.3% and 3.1–3.3% across three
runs. Keep the original texture reads.

### Metal 4 compute shader ranking

Run `scripts/tlg-1080p.command profile` to capture a separate
`bin/tlg-profile/1080p/m4-shaders.log`. During or after gameplay, run
`scripts/tlg-1080p.command shaders` to see the ten highest cumulative costs
from the latest 300-present window averaging at least 500 dispatches per frame.
The log contains all measured guest shader addresses for each window.

`PS4_GNM_SHADER_TIMES=1` uses precise GPU timestamps around backend guest
dispatches, including indirect calls. It keeps existing batches. Timing can
perturb GPU scheduling, so use ordinary play for FPS comparisons. Costs group
all dispatch dimensions at an address and divide overlapping intervals within
a command buffer equally. Calls/frame and microseconds/call use valid timings.
Missing timestamp pairs and entries beyond 1,024 per command buffer are
reported as untimed. Raw side encoders, utility kernels and blits are outside
the ranking. Use the existing encoder timing mode for broader pass costs.

### Repeatable native 1080p checks

Use `scripts/tlg-1080p.command resume` to send Cross at the saved-game title
screen and continue playing with the normal save. Leave the controls neutral
until the loading illustrations appear. The game still boots normally.
Automatic Continue recognizes this title by its dispatch counts and assumes
Continue is selected. If detection fails, use the menu manually.

Run `scripts/tlg-1080p.command compare PREVIOUS CANDIDATE` with two executable
paths for the same native 1080p guest image. Change one thing between builds.
The launcher copies the save and cache for each run, uses synchronous shader
compilation, turns off profiling and drives both runs in the background.
It discards the first qualifying 300-frame window and compares the next 600
frames. The measurement requires native resolution, MetalFX off, a loaded
save, consecutive gameplay samples, no pending compilation skips throughout
the run and no skips in any of the three gameplay windows.

Use `scripts/tlg-1080p.command review DIRECTORY` to regenerate the report
from the printed comparison directory. ImageMagick supplies the difference
images. Compare the left and middle columns at both times. The right column
amplifies absolute channel differences by four. Idle animation and camera
motion change pixel values even within one build. Check the original frames
for geometry, shadows and lighting before accepting any improvement. The
workflow leaves the installed binaries and normal save alone.

### Native 1080p control runs, 2026-12-22

Tested the restored executable (`76c09aa38aada3`) and the profiler executable
(`52abd9493479fc`) with profiling disabled. Both used the pre-optimization
shader compiler. Each run reached the same checkpoint and closed through the
pad control file. All four measured 600 frames after a 300-frame transition,
with zero skipped gameplay draws or dispatches.

| Order | First launch | Second launch |
| --- | ---: | ---: |
| Restored then profiler | 21.30 FPS | 19.79 FPS |
| Profiler then restored | 24.95 FPS | 18.70 FPS |

Both second launches were slower. The tests do not establish which binary is
faster. Repeat with the order reversed before crediting an optimization.
The eight captures showed the same room and HUD with differences in idle
animation, particles and camera position. They cannot rule out transient
artifacts or issues in other scenes.

### Thermal bounds for measurements

The M4 MacBook Air has no fan. macOS logged thermal pressure during most
gameplay comparisons on December 22. Encoder CPU time was 7–8 ms per frame in
a run that stayed at level 0 and about 20 ms in runs mostly at level 2. GPU
time ranged from 34 to 44 ms. One run reached 40 ms before any logged pressure,
so heat does not explain all of the variation. Treat the earlier gameplay
comparisons as inconclusive, including the fur shader comparison.

`compare` and `timeline` wait for thermal pressure level 0 before each build and
print the peak level reached in each gameplay window. Level 1 is acceptable for
large changes. Distrust small differences between windows at different levels,
and alternate both variants within one run to measure them. The chassis can
still be warm at level 0.

### 30 FPS cap at 720p

`PS4_FPS_CAP=30` holds the guest after each flip until two vblanks have passed
since the previous one. Longer frames are not held. It is off by default and on
in both 720p launchers (run with `PS4_FPS_CAP=` to disable it). The installed
720p binary is the stable build plus this change and the longer indirect draw
look-ahead. With the cap, builds with and without the look-ahead both held 30.0
FPS for 600 gameplay frames in the opening scene at thermal level 0 to 1. Longer
sessions and other scenes are unmeasured. Capped logs cannot be compared
with earlier FPS results.

## CPU and Metal timeline at native 1080p

Run `scripts/tlg-1080p.command timeline path/to/executable` with a build that
includes `PS4_GNM_TIMELINE`. The launcher clones the save and cache, uses
automatic Continue, closes the game, validates the log and reports the last
two complete 300-present windows. The local profiling executable used here
is `bin/tlg-profile/compute-Y47U7I/rt/native/trace_app`. The installed play
build is unchanged.

The trace records uptime nanoseconds. Each row has an event name, start,
end and detail. Frame markers carry the present number. GPU rows carry the
host timestamp immediately before the backend commit call. The report
merges overlapping spans. A gap means no tracked GNM command buffer was
executing. Other system GPU work is invisible. CP starts after acquiring
the submission lock. CP and encoder wall times include waits. Tracing adds
clock and file I/O overhead, so use ordinary comparisons for FPS claims.

M4 capture `timeline-S9Z8Yb`, 600 gameplay frames, zero skips, MetalFX off.
The frame averaged 58.25 ms. GPU execution covered 38.01 ms, including
19.46 ms overlapping CP submission and 18.44 ms overlapping encoder batches.
During 2.65 ms of the 20.24 ms gap a buffer was already submitted. The
remaining 17.59 ms included 9.86 ms in encoder batches, 2.58 ms in CP alone
and 5.15 ms in neither.

The renderer reported 68 user-SGPR indirect draw fallbacks per frame and
zero uses of the GPU offset variant. Indirect flushes took 9.63 ms, of
which 7.95 ms overlapped GPU execution. After returning from these flushes,
7.07 ms passed per frame without queued or executing GNM work before the
next submit or indirect flush (7.47 and 6.68 ms in the separate windows).
This interval is part of the 17.59 ms above. It includes preparing subsequent
work. Measure which register lifetime or shader compatibility check causes
the fallbacks before changing eligibility. The interval is not a predicted
speedup.

## Handing work to an idle GPU inside a render pass

Uncapped and hot, the GPU waited for the encoder thread in most frames: the title records several
hundred draws into one render pass, and `CommitAtJobStart` never committed while a pass was open.
Removing the last full GPU stops (the user-SGPR check now decodes the shader, see
`NeverReadsUserSgpr`) saved about 1 ms per frame, so these stops were not the main cause.

`CommitAtJobStart` now also splits an open pass when 100 draws and dispatches are recorded and no
command buffer is in flight. Multisampled passes, EQAA passes and passes with occlusion counting are
not split. Capture `timeline-39kVsK`, native 1080p, M4 MacBook Air, no FPS cap, the setting switched
every 100 frames within one session. Medians per window (7 or 8 windows each) and per frame:

| | before | split when idle |
|---|---:|---:|
| FPS (median window) | 27.5 | 29.4 |
| Submit to GPU done | 33.95 ms | 31.27 ms |
| Longest GPU gap | 4.69 ms | 0.95 ms |
| GPU busy | 26.4 ms | 26.8 ms |
| Command buffers per frame | 16 | 18 |

Nine screenshots across the windows showed no visible defect. The scene is a cutscene that moves on
between windows, so the FPS difference is less certain than the gap. Narrower barriers at the start
of render encoders (vertex work overlapping the fragment work of earlier passes) were tried in the
same session and changed nothing measurable by themselves; they are not in the code.

## Freezes from slow storage

The game and the caches were in a disk image on a USB hard disk (64 KB random read: median 12 ms).
Two separate causes of freezes came from that:

- **Shader cache hits read their file on the CP thread.** 263 hits took 15.25 ms each on average, of
  which 15.22 ms was the file read (worst 188 ms). The entries now stay in memory after the startup
  loader read them (17 MB for this title): 285 hits took 4.4 ms together. `TestMetalShaderStore`
  deletes the files and expects a hit.
- **The game waits for its own reads.** Same build and same scripted start, from the hard disk and
  from a USB SSD (64 KB random read: median 1.1 ms): file reads over 2 ms added up to 58.6 s and
  2.7 s, the longest took 2178 ms and 8 ms, and frames over 60 ms with neither CP, encoder nor GPU
  busy for most of the time went from 26 to 3. Keep the game on an SSD.

Entering the saved game still has one frame of about 1.5 s on the SSD, and the first gameplay frames
have a few of 60 to 130 ms. Starting a build with another recompiler configuration deletes the cached
translations of the previous one, so tests of other builds must use a copy of the cache.

## Encoder thread cost with a hot CPU

In a 720p session with the 30 FPS cap, heat level 2 raised the encoder thread from 7.6 to 24.4 ms per
frame at nearly the same workload, so its CPU cost decides whether a hot frame fits in 33.3 ms. A
profile (12 s, all threads) is flat, with three avoidable costs, now removed:

- `TextureCache::InvalidateWrites` walked all ~4,050 textures under the cache lock at each completed
  command buffer (about 20 per frame) while the encoder waited for the lock. It now searches the
  address index of the sampled textures, once per written range.
- That index was rebuilt and sorted in full after any texture was added or dropped. New entries are
  now merged in. `TestMetalSampledTextureUpload` compares it with a search over all textures.
- Index data with a 16-bit offset not divisible by 4 was copied for each draw. Metal requires the
  offset to be a multiple of the index size only. Indirect draws with such offsets were skipped before.

Same scripted scene before and after, cool: encoder 7.6 and 7.7 ms CPU per frame, then 6.9 and 6.6 ms.
Capped at 30 FPS for four minutes of gameplay: 29.8 FPS with 1.5 % of frames over 42 ms during 2.5
minutes at heat level 2 (GPU 27 to 30 ms, encoder 16 to 19 ms per frame). No earlier build was
measured in that scene at that heat.

## Real cost of compute, and the loop log, 2026-12-22

`PS4_GNM_SHADER_TIMES` puts a precise timestamp around every dispatch, which keeps dispatches from
overlapping. Its per-shader times are therefore times per dispatch, not shares of a frame: a profiled
720p gameplay frame takes about 31 ms of GPU time, a normal one about 21 ms. Whole encoders
(`PS4_GNM_ENCODER_TIMES`, one frame average at heat level 2): 21.1 ms, of which compute 11.4 ms in 35
encoders, three shadow maps 3.6 ms and the main color pass 2.4 ms. Shaders with many small dispatches
(`0x15efb7000`, `0x15efb7800`) cost far less than the ranking above suggests.

The loop budget logged an exhausted loop through `os_log` in every shader loop, although the Metal 4
backend never set a log state to receive it. The log is now compiled in only with `PS4_GNM_LOOP_LOG=1`;
the budget itself stays. Over the captured shaders this saves 1.1 of 15.1 ms (one encoder per dispatch).
One scripted game run each, at heat level 2: GPU busy 21.2 and 21.3 ms before, 19.3 and 19.7 ms after.

Barriers between dispatches (sequence replay of captured frames, medians of 25 runs): removing barriers
whose dispatches have no overlapping ranges saves about 0.05 to 0.15 ms of GPU time per frame and adds at
least 0.036 ms of encoder CPU, so it was not implemented. Even without any barrier, which gives wrong
results, the longest segment gains only 0.3 ms. Real dependencies and the long dispatches set the time.

### Cheaper compute shaders in the game

Compiler sections 6.47 to 6.52 of `gcn-recompiler-custom-patches.md`, together with the removed loop
log, against the build before them. Same scripted 720p scene, uncapped, two runs each in the order old,
new, new, old, with the shader caches warm. Last three windows of 300 presents of each run, heat level 1
and 2: GPU busy 21.5, 22.9, 23.2, 22.6, 20.8 and 23.6 ms per frame before, 13.8, 16.4, 15.8, 16.4, 15.9
and 15.7 ms after. The frame rate in the last 20 seconds was 38.2 and 32.9 FPS before, 38.4 and 39.2
after: the CPU side of the frame (encoder 9 to 12 ms, one submission in flight) now sets it. A first run
with a cold cache skips about 5,000 draws and dispatches while pipelines compile.

### Where a frame goes, and vector code of the lifter, 2026-12-22

`PS4_GNM_TIMELINE` of the build above, uncapped at 720p with a hot CPU: in 11 ms of a 28 ms frame neither
the command processor, the encoder nor the GPU runs. The title computes the next frame there. From the
flip to the next submission it needs about 9 ms on a cool M4 Air and 20 ms on a hot one, so the CPU cost
of the translated code sets the frame rate and, through heat, the clock. The encoder already overlaps the
GPU; its cost is not the limit the section above took it for.

`PS4_GNM_ASYNC_NO_FENCE=1` shortens the submission from about 10 to 5 ms, but the next frame starts at
the flip, which the encoder reaches after its own work: the frame time stayed within the run-to-run
spread. It is not set in the launchers.

A 10 s sample at the 30 FPS cap put the title's audio output thread (the recompiled NGS2 mixer) at 63% of
a core, more than any other thread. Its hottest loops showed two weaknesses of the lifter:

- SHUFPS, VPERMILPS and the double forms built their result with one insert per lane, each depending on
  the one before; PSHUFD loaded a table index from up to eight immediates. `appendShuffle`
  (`pkg/lifter/arm64_shuffle.go`) starts from the one-instruction ARM shuffle that puts the most lanes in
  place and inserts the rest. `TestExecShuffles` compares every immediate with x86.
- Each VEX.128 instruction cleared its destination's upper half, also in functions without YMM code,
  where no upper half is live and lowerings already use those registers as scratch.
  `dropDeadVecWrites` removes these clears, self-moves and the clear before a scalar load.

The generated code of the title shrinks by 497,000 lines of 27.6 million (350,000 clears).

Ordered guest accesses check for a 16-byte boundary crossing. The usual case branched over the fenced
form; `SetOutOfLine` (`pkg/lifter/arm64_lifter_tso.go`) now keeps that form after the function, or in an
island where a TBNZ would not reach it, so the usual case takes no branch (626,560 accesses of the title).

Per-thread counters (`PROC_PIDTHREADCOUNTS`) over 18 s of the same scene at the 30 FPS cap, heat level 0
during the measurement, per second:

| Build | Runs | Instructions | Energy |
|---|---:|---:|---:|
| before | 2 | 11.8 G | 3.76 W |
| shuffles, dead vector writes | 3 | 11.0 G | 3.66 W |
| and out-of-line crossings | 2 | 11.0 G | 3.53 W |

One unnamed thread varied from 0.10 to 0.21 W between runs of the same build; without it the energy is
3.55, 3.49 and 3.38 W, each within 0.01 W between runs. After about 25 minutes of consecutive runs one run
fell to 15 FPS with nearly all CPU cycles on the efficiency cores and GPU times three times as long, on AC
power without Low Power Mode. The cause was not confirmed; sustained heat is the likely one.

### CPU work of the renderer, 2026-12-23

At the 30 FPS cap the command processor (`ps4render`) and the encoder (`GNM Encoder`) took about 1 W of
3.5 W of CPU power. Most of it repeated work whose result had not changed:

- Command processor: a draw decodes only the state whose registers were written since the last one
  (`RenderStateDecoder`), and a draw that differs from an earlier one only in what its shader permutation
  does not depend on skips the recompiler's lookup (`ps4_gnm_shader_fit.h`).
- Bindings: buffers and samplers are bound without reference counting, a guest range finds its buffer by
  address, and a completed submission visits only the pending writes it completes.
- Textures: a T# looked up before in the same submission returns its texture directly (`FindCurrent`), and
  lookups by address are left out where no GPU-owned surface starts (`MayHoldTarget`).
- Threads: jobs are handed over by reference, and the wait threads sleep while nothing is pending.

Same scene, counters and heat level (0) as above, two runs each in the order new, old, old, new, against
the build with the out-of-line crossings:

| Per second | Before | After |
|---|---:|---:|
| Instructions, all threads | 10.77, 10.79 G | 10.13, 10.16 G |
| Energy, all threads | 3.53, 3.48 W | 3.27, 3.30 W |
| Energy, command processor | 0.47, 0.47 W | 0.37, 0.38 W |
| Energy, encoder | 0.52, 0.52 W | 0.38, 0.40 W |

The frame rate stays at the cap (30 FPS, 0.4 to 0.5% late frames in all four runs).

Each shortcut has a check that also does the full work and reports a difference on stderr. They cost CPU
time and are off by default:

| Variable | Compares |
|---|---|
| `PS4_GNM_CHECK_STATE=1` | the incremental draw state with a full decode, at each draw |
| `PS4_GNM_VERIFY_FIT=1` | the remembered shader permutation with the recompiler's answer |
| `PS4_GNM_CHECK_IMAGES=1` | the texture shortcuts with the full lookups |

Deliberate faults showed what the texture check covers in this scene: a depth surface missing from the
address counts is reported at once, a stale texture 3 times in 916,357 shortcut lookups. A stencil plane
missing from them is not reported, because the scene samples none; that path is covered by review only.

### Core placement, profile-guided build and shader compile, 2026-12-23

Lake save, 720p with MetalFX, 30 FPS cap, external screen, all other programs closed.

`PS4_EFFICIENCY_THREADS=<name prefix>,...` (`kernel/threading/ps4_core_placement.c`) keeps the named guest
threads on the efficiency cores. An instruction costs 55-90 pJ there and 250-310 pJ on a performance core. A
selected thread that is at least 85 % busy gets a performance core back until it has been calm for a second.
Guest sleeps of a selected thread use critical kevent timers and stay exact; timeouts of waits can come up to
200 ms late. The TLG launchers select `workerThread`. The sound thread stays out: with it selected, one run had
160 ms of silence while Spotlight was indexing.

| | Normal threads | Workers on efficiency cores, profile-guided build |
|---|---:|---:|
| CPU power after cooling | about 4.3 W | about 2.1 W |
| 25 minutes at the lake | not measured | 30.0 FPS, 0.1 % late, 13.6-15 W for the whole Mac |

The normal-thread power comes from runs with other programs open; the runs with the workers and the sound
thread selected on the same day needed 1.9-2.1 W.

A profile-guided build of the runtime (clang IR profile of the lake and the cave) needs 10.5 % fewer
instructions in the encoder thread and 12 % less power there, in two pairs of runs. The command processor
thread changes by about 2 %. The build steps are not part of the repository build yet.

A real-time scheduling policy for the two render threads gave nothing on top of this and was removed.

Shaders compile as MSL 3.1 instead of the default 4.1, which takes about a fifth of the time and gives the same
GPU code. Draw shaders compile at utility class, and one compile slot is reserved for compute kernels.

### Black picture at some camera angles, 2026-12-23

At the lake, turning the camera made the whole picture black for as long as certain angles were in view. The cause
is the async-read snapshots (`AsyncSnapWrite`, added for NHL 24): a surface the compute ring samples is copied
just before a graphics dispatch writes it as a storage image, and the compute ring then reads the copy.

In The Last Guardian the compute ring runs the post-processing (luminance, bloom, depth of field, tone map) of the
previous frame's finished scene, and it already runs before graphics overwrites that scene. At most angles the copy
is the same picture. At others the game first resolves the pending fast clear of the scene target, the copy is
taken after it, and the whole post-processing chain reads zeros.

The TLG launchers set `PS4_GNM_NO_ASYNC_SNAPSHOT=1`. The scene target is the only surface for which the copy was
ever used in this game. The default for other games is unchanged.

| Moving-camera test, 58 gameplay pictures | Black pictures |
|---|---:|
| Lake 720p, snapshots on (six build and cache combinations) | 27-28 |
| Lake 720p, snapshots off | 0 |
| Cave 720p, snapshots off | 0 |
| Lake 720p without MetalFX, snapshots off | 0 |

Objects very close to the camera still fade to black. That is the game's own effect: its lighting composite
(`f1a4faed01503f49`) multiplies the color by a ramp between two distances, and its camera settings contain
`m_blackoutParams` and `m_waterBlackoutParams`.

### Green sky outside, 2026-12-23

Outside, the sky was plain green, or white with cyan and pink blocks, depending on the run. The game paints it into a
640x360 image it never clears (pixel shader `56e5cb1ccdeb2504`), then copies that into the scene. The draw blends with
"source alpha, one minus source alpha" and its shader always writes alpha 1. The console's color block does not read
the old pixel then. Metal computes `old * 0`, which is NaN when the old pixel is NaN, so memory left over from an
earlier use kept red and blue at NaN for good.

`OpaqueAlphaTargets` (`ps4_gnm_opaque_alpha.h`) finds the color targets a pixel shader always writes with alpha 1.
`PipelineBlend` replaces the source alpha factors by one and zero for them, and switches blending off where the result
is just the source. In the shader set of this game 158 color targets qualify. Test: `TestGnmOpaqueAlpha`.

Not covered: a shader whose alpha is 1 for some pixels only, over a NaN. No such case is known in this game.
