<h1 align="center">F I L A K I S M E N O S</h1>

<p align="center">
  <b>φυλακισμένος</b> · <i>imprisoned</i><br>
  The Last Guardian, set free on Apple Silicon.<br>
  Native 1920×1080 · Metal 4 · 30 FPS · no emulator, no JIT
</p>

<p align="center">
  <img alt="Platform: macOS on Apple Silicon" src="https://img.shields.io/badge/macOS-Apple%20Silicon-1d3138?logo=apple&logoColor=white">
  <img alt="Graphics: Metal 4" src="https://img.shields.io/badge/graphics-Metal%204-3f5f5c">
  <img alt="Game: CUSA03627 version 01.00" src="https://img.shields.io/badge/game-CUSA03627%2001.00-8a7440">
  <a href="../../releases"><img alt="Release 0.1" src="https://img.shields.io/badge/release-0.1-b0532f"></a>
  <a href="LICENSE"><img alt="License: GPL-2.0-or-later" src="https://img.shields.io/badge/license-GPL--2.0--or--later-555"></a>
</p>

**Filakismenos** runs your own copy of *The Last Guardian* (PlayStation 4) as a native Mac app, at the resolution it was made for.

It is a fork of [PS4Recomp](https://github.com/wie-project/PS4Recomp), an ahead-of-time recompiler: the game's x86-64 code is translated to ARM64 once, before the game runs, and the picture is drawn with Metal. There is no JIT and no virtual machine. This fork cares about one game, with one goal: **it plays exactly as on the console, at a steady 30 FPS, on a fanless M4 MacBook Air.**

> *Filakismenos* (φυλακισμένος) is Greek for "imprisoned". One of the meanings behind the name Trico is the Japanese word 虜 (*toriko*), "captive".

> [!IMPORTANT]
> **There are no game files here**, and none may be added: no part of the game, no Sony library or firmware, no keys, no dumped shaders, no translated game code. This holds for the source and for the download. You bring everything yourself: a decrypted dump of the game you own and, for complete sound, one library file of your own console. We do not help with getting either.
>
> **Never share a finished build.** An app built from your dump contains the game's translated code. It is for your own use.

## State

| | |
| :-- | :-- |
| **Game** | Starts, saves, loads and plays. Not yet played from start to end. |
| **Picture** | 1920×1080, as on the console. No reduced resolution, no upscaling, no skipped effects. |
| **Sound** | Complete with the mixer library of your own console (see [Building](#building)). |
| **Input** | DualShock 4 and other controllers that macOS supports. |

### Speed

Measured on a MacBook Air M4 with 16 GB, macOS 27, Metal 4, standing still outdoors, the heaviest area known so far.

| Outdoors at 1080p, 30 FPS cap | Result |
| :-- | :-- |
| GPU time per frame, Mac cool | about 25 to 28 ms (30 FPS allows 33.3 ms) |
| Mac cool | about 30 FPS |
| Mac hot (long play, fanless) | can fall below 30 FPS in the heaviest places |
| First visit to a place | short stutters while its shaders are compiled, once |

## How it works

```mermaid
flowchart LR
    subgraph once ["Once, on your Mac"]
        A["Your game dump<br>x86-64 code"] --> B["Recompiler<br>(Go)"] --> C["ARM64 assembly"] --> D["Native .app"]
    end
    subgraph play ["While you play"]
        D --> E["Runtime<br>system calls, files, sound, input"]
        D --> F["GPU command processor"]
        G["Console shaders"] --> H["Shader translator"] --> F
        F --> I["Metal 4"]
    end
```

## What this fork adds

<details open>
<summary><b>Speed</b></summary>

- **Compiler profile:** the renderer is built with a profile of its own hot paths.
- **Recompiler:** cheaper ordered memory accesses, constants, address arithmetic, conversions and shuffles, and an analysis that drops unused work on the upper halves of vector registers.
- **Shaders:** fewer barriers and votes in compute shaders written for the console's 64-lane waves.
- **Renderer:** the command processor and the Metal calls can run on their own threads, draws reuse the targets and images of the previous draw, depth is read in place, and offsets of indirect draws stay on the GPU.
- **Cores:** the game's job threads can stay on the efficiency cores, which leaves the performance cores to the threads that set the pace.

</details>

<details>
<summary><b>Correctness</b></summary>

- The sky outdoors is no longer green, and its cube edges are filtered.
- A switch against the picture turning black at some camera angles.
- Alpha-tested leaves and grass pick the right texture detail; shadows in the distance are no longer left over from earlier frames; wet fur and clothes can dry again.
- Several ordering faults of labels, flips and indirect draws.

</details>

<details>
<summary><b>Sound</b></summary>

- The recompiler can link the sound library of your own console. The game then uses Sony's original sound mixer instead of an approximation.

</details>

## Install

1. Download `Filakismenos-0.1.dmg` from the [releases page](../../releases) and drag the app to Applications.
2. Open it. It is not notarized by Apple, so the first time macOS asks you to allow it: the steps are in the [release notes](docs/release-0.1.md).
3. The app checks what your Mac needs, asks for the folder of your own game dump, builds the game on your Mac and starts it.

You need an Apple Silicon Mac, the Xcode command line tools and `brew install ninja freetype ffmpeg`.

## Building

You need an Apple Silicon Mac, [Go](https://go.dev) 1.27.1 or later, the Xcode command line tools, and:

```bash
brew install cmake ninja freetype ffmpeg
```

**1. Build the recompiler**

```bash
git clone --recursive https://github.com/katsifolis/Filakismenos.git
cd Filakismenos
./scripts/build.sh
```

**2. Build the game from your own dump**

```bash
./bin/ps4-recomp build path/to/CUSA03627 -o path/to/build \
  --patches patches/CUSA03627-01.00.xml --patch "PAUSE in busy-wait loops" \
  --system-module path/to/libSceNgs2.sprx
```

The patch marks two wait loops of the game, which saves CPU time and changes nothing else. `--system-module` takes the decrypted sound mixer of your own console, see [docs/ngs2-custom-audio.md](docs/ngs2-custom-audio.md). Without it, a built-in replacement is used, and in our tests part of the sound was missing.

**3. Play** with these settings in the environment:

| Setting | Effect |
| :-- | :-- |
| `PS4_UPSCALE=off` | Original resolution |
| `PS4_FPS_CAP=30` | The game's own frame rate |
| `PS4_GNM_METAL=4` | The Metal 4 renderer |
| `PS4_GNM_NO_ASYNC_SNAPSHOT=1` | Needed: without it the picture turns black at some camera angles |
| `PS4_GNM_CP_THREAD=1` `PS4_GNM_METAL_THREAD=1` | Spread the renderer over more threads |
| `PS4_EFFICIENCY_THREADS=workerThread` | Keep the game's job threads on the efficiency cores |

All other options are described in the [PS4Recomp README](docs/ps4recomp-readme.md).

## Documentation

| | |
| :-- | :-- |
| [Priorities and measurements](docs/fps-priorities.md) | What was measured, what helped and what did not |
| [Texture uploads](docs/render-performance.md) | How textures get from game memory to the GPU, with timings |
| [Shader translator changes](docs/gcn-recompiler-custom-patches.md) | Every change to the bundled `gcn-recompiler` |
| [Sound mixer](docs/ngs2-custom-audio.md) | Built-in replacement and the console's own library |
| [PS4Recomp README](docs/ps4recomp-readme.md) | The original project, all options |

## Contributing

Run this before every push. It looks for proprietary and private content in the tracked files and in the new commits:

```bash
scripts/check-public.py d0f891f
```

## Credits

[PS4Recomp](https://github.com/wie-project/PS4Recomp) and its contributors wrote the recompiler, the runtime and the renderer this fork builds on. Their history is kept in this repository. Their thanks go to [shadPS4](https://github.com/shadps4-emu/shadPS4), [OpenOrbis](https://github.com/OpenOrbis) and [ps4libdoc](https://github.com/idc/ps4libdoc), and so do ours.

## Legal

Filakismenos is not affiliated with, endorsed by or supported by Sony Interactive Entertainment. "PlayStation", "PS4" and "The Last Guardian" are trademarks of their owners and are used only to say what the software works with.

License: [GPL-2.0-or-later](LICENSE), as PS4Recomp.
