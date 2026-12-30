<h1 align="center">F I L A K I S M E N O S</h1>

<p align="center">
  <b>φυλακισμένος</b> · <i>imprisoned</i><br>
  The Last Guardian, native on Apple Silicon.<br>
  1920×1080 · Metal 4 · 30 FPS · no emulator, no JIT
</p>

<p align="center">
  <a href="../../releases"><img alt="Release" src="https://img.shields.io/github/v/release/katsifolis/Filakismenos?color=b0532f"></a>
  <img alt="Game: CUSA03627 version 01.00" src="https://img.shields.io/badge/game-CUSA03627%2001.00-8a7440">
  <a href="LICENSE"><img alt="License: GPL-2.0-or-later" src="https://img.shields.io/badge/license-GPL--2.0--or--later-555"></a>
</p>

A fork of [PS4Recomp](https://github.com/wie-project/PS4Recomp) for one game. It translates your own copy of *The Last Guardian* (PlayStation 4) into a Mac app, once, before you play. The goal: exactly as on the console, at a steady 30 FPS, on a fanless M4 MacBook Air.

> [!IMPORTANT]
> **There are no game files and no Sony files here**, not in the source and not in the download. You bring a decrypted dump of the game you own and, for complete sound, `libSceNgs2.sprx` of your own console. We do not help with getting either. **Never share a finished build:** it contains the game's code.

## State

It starts, saves, loads and plays with a DualShock 4 at the original resolution, without upscaling or skipped effects. It has not been played from start to end yet. On an M4 MacBook Air (16 GB) it runs at about 30 FPS outdoors; a hot Mac can fall below that. New places stutter once while their shaders are compiled. Press △ in the title or pause menu to switch single effects off.

## Install

1. Get the disk image from the [releases page](../../releases) and drag the app to Applications.
2. Open it and allow it once in the system settings: [step by step](docs/release.md).
3. Drop the folder of your game dump on the window and click **Set Up and Play**.

If Apple's free command line tools are missing, the app starts their installation. Nothing else has to be installed.

## Build from source

With [Go](https://go.dev) 1.27.1 or later and `brew install cmake ninja`:

```bash
git clone --recursive https://github.com/katsifolis/Filakismenos.git
cd Filakismenos
scripts/make-dmg.sh
```

## More

[What was measured and what helped](docs/fps-priorities.md) · [Shader translator changes](docs/gcn-recompiler-custom-patches.md) · [Sound mixer](docs/ngs2-custom-audio.md) · [All options](docs/ps4recomp-readme.md)

Before every push: `scripts/check-public.py d0f891f` looks for proprietary and private content.

## Credits and legal

[PS4Recomp](https://github.com/wie-project/PS4Recomp) and its contributors wrote what this fork builds on, with thanks to [shadPS4](https://github.com/shadps4-emu/shadPS4), [OpenOrbis](https://github.com/OpenOrbis) and [ps4libdoc](https://github.com/idc/ps4libdoc). Licence: [GPL-2.0-or-later](LICENSE); parts of others: [THIRD-PARTY.md](THIRD-PARTY.md).

Not affiliated with, endorsed by or supported by Sony Interactive Entertainment. "PlayStation", "PS4" and "The Last Guardian" are trademarks of their owners and only say what the software works with.
