# Filakismenos 0.1.3

Plays your own copy of *The Last Guardian* (PlayStation 4, CUSA03627, version 01.00) as a native app on Apple Silicon Macs: 1920×1080, Metal 4, capped at the game's 30 FPS.

**This download contains no part of the game and no Sony software.** It is a tool that builds the game on your Mac from what you own. You bring:

- the folder with a decrypted dump of your own copy of the game, CUSA03627, version 01.00, without a game update;
- optional, the decrypted sound library `libSceNgs2.sprx` of your own console. Without it a built-in replacement mixes the sound, and part of the sound is missing.

We do not help with getting either.

## New in 0.1.3

**Graphics settings inside the game.** Open the title or pause menu and press △: a small panel lets you switch five things on or off with the controller.

- **Show FPS**
- **Bloom**: the glow around bright areas
- **Depth of Field**: the soft background
- **Ambient Occlusion**: soft shading in corners
- **Volumetric Light**: visible light in the air

Everything is on by default, so the game looks like the original until you change something. Your choice is remembered. The same switches are in the **Graphics** menu at the top of the screen. If the game falls below 30 FPS on a hot Mac, switching off Ambient Occlusion and Depth of Field saves the most.

**Under the hood**

- The game's own code now needs fewer processor instructions.
- Threads of the game that share data on the stack now see it in the same order as on the console. That could have caused rare errors.
- The image effects start earlier in each frame, so the graphics chip waits less when the Mac is hot. The picture is the same. The gain in speed from these changes is small.

To update, replace the app and click **Set Up and Play**: the game is built again. macOS may ask you to allow the new version as well (steps 2 and 3 below). Saves stay, and so do the compiled shaders if you come from 0.1.2.

## Requirements

- A Mac with Apple Silicon and Metal 4, macOS 26 or later. Tested only on a MacBook Air M4 with 16 GB and macOS 27.
- Apple's command line tools 26 or later, free, more than 1 GB. The app offers to install them.
- 6 GB of free disk space, besides the game itself: the build takes 1.2 GB, the rest is room for the shader cache. Building again needs 2 GB.

## Install

1. Open `Filakismenos-0.1.3.dmg` and drag Filakismenos to Applications.
2. Open it once. macOS refuses, because the app is not notarized by Apple: that needs a paid developer account, which this project does not have. Click **Done**.
3. Open **System Settings, Privacy & Security**, scroll down to **Security** and click **Open Anyway** next to the message about Filakismenos. Confirm with your password. macOS shows this button for about an hour after step 2. These steps follow the description by Apple and were not tried on many Macs. Apple describes them [here](https://support.apple.com/guide/mac-help/mh40616/mac). Do this only if the file comes from this project's releases page and its SHA-256 is the one given there: `shasum -a 256 Filakismenos-0.1.3.dmg`
4. If the command line tools are missing, click **Install…** and follow Apple's window. The app goes on by itself when they are there.
5. Drop the folder of your game on the window, or a folder or disk that has it inside. The app also finds `libSceNgs2.sprx` there; you can drop it separately as well.
6. Click **Set Up and Play**. The app builds the game, which took 3 minutes on a MacBook Air M4 with 4 compilers at a time and about 0.8 GB of memory for the largest step, and then starts it. The first time, a window asks for the language and other settings. Play with a DualShock 4 or another controller that macOS supports.

The finished game, saves, shader cache and logs are in `~/Library/Application Support/Filakismenos`. The game folder is only read and has to stay where it is. To remove everything, delete that folder and the app.

**Do not share the finished game.** It contains the game's code and is for your own use.

## Known limits

- Not yet played from start to end. Keep copies of your saves (`data/saves` in the folder above).
- In the first minutes, and in every new place, the picture stutters while shaders are compiled for the first time.
- On a MacBook Air M4 the heaviest places outdoors can fall below 30 FPS when the Mac is hot. Slower chips have not been tested.
- Things very close to the camera turn black, for example the boy's clothes. That is the game's own effect.
- Only this game in this version works with the app.

## Source and licence

Filakismenos is free software, GPL-2.0-or-later, without any warranty. The exact source of this version is the tag [`v0.1.3`](https://github.com/katsifolis/Filakismenos/tree/v0.1.3) of this repository with its submodules; the commit is in `SOURCE.txt` in the app's Resources folder. `scripts/make-dmg.sh` builds the disk image. It is a fork of [PS4Recomp](https://github.com/wie-project/PS4Recomp). All other parts and their licences are in [THIRD-PARTY.md](../THIRD-PARTY.md), the licence texts are in the app.

Filakismenos is not affiliated with, endorsed by or supported by Sony Interactive Entertainment. "PlayStation", "PS4" and "The Last Guardian" are trademarks of their owners and are used only to say what the software works with.
