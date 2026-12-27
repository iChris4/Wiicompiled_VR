# WiiCompiled Vision

The Apple Vision Pro app around the game runtime. To make the app from your
own disc, follow [`../docs/visionos-getting-started.md`](../docs/visionos-getting-started.md)
(double-click `Make-VisionOS-App.command`). Design and status:
[`../docs/visionos-port.md`](../docs/visionos-port.md).

- `CMakeLists.txt`: the Xcode project (the runtime tree as a subdirectory, the
  SwiftUI app embedding the games as frameworks, WiiCompiled and, when
  translated, Retro Rewind, and loading the chosen one at Play).
- `App/`: the SwiftUI sources (launcher in Wheel Wizard's layout, a sidebar
  with Home, My profiles, My Miis and Settings, the game switch, the Retro
  Rewind pack downloader, the game loader,
  Retro Rewind's licences with their Retro WFC data and profile import and
  export, the Mii database editor
  and its picture renderer, the Config.toml editor), `Info.plist` and
  entitlements.
- `Build-VisionOSDawn.sh`: Dawn (Metal, static) for the `xros` or
  `xrsimulator` SDK, as the package Aurora's provider consumes.
- `Build-VisionOS.sh`: Dawn, configure, build, optionally install on the
  paired headset.
- `Make-VisionOS-App.command`: the whole path for players, from the disc image
  to the running app: prerequisite checks, extraction, translation
  (`Launcher/local-build-macos.command --translate-only`), Retro Rewind's pack,
  `Build-VisionOS.sh --install`, the disc copied to the headset with
  `devicectl`, launch. Every step is skipped once done. Double-clicked, or run
  without options, it opens the installer app instead; `--check` reports what the
  Mac has and lacks.
- `Installer/`: WiiCompiled Vision Installer, the Mac app (SwiftUI, in Wheel
  Wizard's layout) that runs that script behind a window. `Build-Installer.sh`
  compiles it into `build/visionos-installer/`; `Tests/run-tests.sh` checks how it
  reads the script's output.

```bash
visionos/Installer/Build-Installer.sh --open
# or, without the installer app:
visionos/Make-VisionOS-App.command --game /path/to/RMCP01.rvz --retro-rewind download
# or, with a translation already in generated/:
visionos/Build-VisionOS.sh --team <TEAMID> [--bundle-id <ID>] [--retro-rewind-dir /path/to/RetroRewind6] --install
```
