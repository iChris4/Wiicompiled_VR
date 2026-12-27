# Installing WiiCompiled Vision on Apple Vision Pro

WiiCompiled Vision is the Apple Vision Pro app of this fork of [WiiCompiled](https://github.com/patchzyy/Wiicompiled), which turns Mario Kart Wii's PowerPC code into native code with a static recompiler: there's no emulator at runtime. On the headset the game opens in a window beside your other apps, and races take you into them in stereo, from the chase camera or life-size in the cockpit, with bare hands or a Bluetooth game controller. The visionOS port is experimental. It's built from this repository's main branch, `openxr-work`, which also holds the Windows and Meta Quest builds. The full tutorial is [docs/visionos-getting-started.md](docs/visionos-getting-started.md).

## What you need

- An Apple Silicon Mac (M1 or later), with about 15 GB free besides Xcode
- Xcode 26 or later with the visionOS platform (**Xcode > Settings > Components**), and your Apple ID signed in under **Xcode > Settings > Accounts**. A free account works, but its apps stop opening after 7 days.
- Homebrew with CMake, Ninja and the .NET SDK 8 or newer:

  ```sh
  brew install cmake ninja
  brew install --cask dotnet-sdk
  ```

  Building Dawn, the graphics library, also uses Python 3 and git.
- Apple Vision Pro, paired with the Mac
- Your own Mario Kart Wii disc image: the European PAL release, `RMCP01`, unmodified, as `.iso`, `.rvz`, `.wbfs`, `.ciso` or `.gcm`
- About an hour the first time, mostly compiling

## Your game files

There's no Nintendo code, asset or game data in this repository or its releases. You make the app on your Mac from your own disc.

1. Give your disc image to `visionos/Make-VisionOS-App.command` (see *Build from source*): double-click it in Finder and choose the image in the installer app it opens, or drop the file on its window; in Terminal, pass `--game /path/to/RMCP01.rvz`.
2. The script extracts the disc to `Assets/DATA` and checks that it's a clean PAL `RMCP01` image. Other regions and modified images are refused.
3. It translates the game's code, builds the app, and copies the extracted disc into the app on the headset (`Documents/WiiCompiled/DATA`).

If the copy can't finish, run the script again (it resumes), or copy everything inside `Assets/DATA` into the app yourself with Finder: the headset > **Files** > **WiiCompiled Vision** > **WiiCompiled** > **DATA**.

## Install

There's no prebuilt app or TestFlight build for Apple Vision Pro: visionOS only runs apps signed by Apple or by you, and the app carries code translated from your own disc. The releases on this repository are for Windows and Meta Quest. Build it with the steps below.

## Build from source

Start from a clone of this repository: `git clone https://github.com/iChris4/Wiicompiled_VR.git` checks out its default branch, `openxr-work`.

1. Pair the headset. On the Vision Pro, open **Settings > General > Remote Devices**. On the Mac, open **Xcode > Window > Devices and Simulators**, pair the headset and enter the code it shows. Turn on **Developer Mode** when asked (**Settings > Privacy & Security > Developer Mode**) and restart the headset.
2. Double-click `visionos/Make-VisionOS-App.command` in Finder. It builds and opens **WiiCompiled Vision Installer**, a Mac app that lists what is missing on your Mac, takes your disc image, and builds and installs the app with one button. Or run the script in Terminal, without the app:

   ```sh
   visionos/Make-VisionOS-App.command --game /path/to/RMCP01.rvz
   ```

   Add `--retro-rewind download` to include [Retro Rewind](https://wiki.tockdom.com/wiki/Retro_Rewind); then, on the headset, choose it with the game switch on the launcher's **Home** and press **Download Retro Rewind** (about 2 GB from Retro Rewind's server). If Xcode has several teams, the script asks which one signs the app (or pass `--team TEAMID`); `--device UDID` picks the headset. The app's bundle identifier is made from that team's ID; `--bundle-id com.yourname.wiicompiled` chooses another. The script checks the Mac, extracts the disc, translates the game, builds and signs the app, installs it, copies the disc and launches the app. The first build takes 30 to 60 minutes; later runs skip the finished steps. Keep the headset unlocked and awake while it installs and copies.
3. The first time, trust your developer profile on the headset: **Settings > General > VPN & Device Management**, tap your Apple ID, then **Trust**. Open **WiiCompiled Vision** from the Home View; the launcher's **Home** shows **Play** once the disc is there.

With a free Apple ID, press **Sign again** in the installer (or run `visionos/Make-VisionOS-App.command --reinstall`) every 7 days. To update, `git pull` and run the script again.

To run the steps by hand instead (translation, Dawn, then `visionos/Build-VisionOS.sh`), see *Building* in [docs/visionos-port.md](docs/visionos-port.md#building).

## Notes

- **Play** opens the game in a window of its own. Look at a button and pinch, move your hand to adjust the pointer while pinching, and let go to press. The bar under the window opens the game's settings and has **Quit game**. From the window, the Digital Crown takes you to your other apps with the game still running.
- Races start in first person, seated in the cockpit. In the launcher, **Settings > Camera** switches to the chase camera, and **Settings > VR > Race view** chooses **Immersive**, **Immersive window** (the stereo race through a window, with your room around it) or **Flat screen**.
- An Immersive or Immersive window race takes you into it on its own once the course preview is over, and the game is back in its window when the race ends. During such a race the Digital Crown takes you back to the window, where the race goes on and **Enter immersive** returns you to it; holding the Crown seats you again in the kart. A Flat screen race plays in the window.
- To race without a controller, use **Settings > Camera > Drive with your hands** (on by default, in the cockpit): close a hand on the wheel to steer and hold the gas, pinch with an open free hand to use an item, and flick your hands up for a trick. Choose automatic drift; manual drift has no gesture. Hands aren't tracked in the window, so a Flat screen race needs a Bluetooth game controller.
- Each run of the game needs a fresh launch of the app.
- If Retro Rewind online play stops with error 61070, turn off iCloud Private Relay, or **Limit IP Address Tracking** for your Wi-Fi network. The tutorial explains why.
- Comfort, frame timing and the bare-hand gestures are still being tuned on hardware; [docs/visionos-port.md](docs/visionos-port.md) lists the known gaps.
