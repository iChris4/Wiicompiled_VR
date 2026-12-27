# WiiCompiled VR on Apple Vision Pro (visionOS)

This document is the design and build reference for the Apple Vision Pro build.
It complements `OPENXR.md`, which remains the specification for the
presentation policy, the virtual screen, the immersive window, the first-person
camera and frame interpolation: all of that is shared, unchanged, with the
Windows and Quest products. What differs is everything below the stereo replay:
the headset runtime (visionOS has no OpenXR), the graphics binding (Metal), the
input (hands, no controllers) and the app shell (SwiftUI, a static library).

Status: **runs on an Apple Vision Pro.** On 2026-09-26 the base game booted on
a headset running visionOS 26.6.1, reached the menus on the virtual screen with
the hand-driven pointer, and entered a race with the immersive stereo replay
submitted as a projection layer at 1888 x 1792 per eye; the same build runs in
the visionOS 27 simulator (head tracking, no hands). Comfort, frame timing and
input tuning on hardware are the open work. See
[Validation status](#validation-status).

## Sources of the design

- **KartPad** showed that
  the translated game runs on the iOS family: Aurora on Dawn/Metal, SDL3, a
  static library inside an app bundle. Its lessons carried over: the guest's 4
  GiB flat address space has to be placed with care because the iOS family's
  virtual address space is small (16 GiB there; 480 GiB here, below); `/tmp` is not writable (use `TMPDIR`);
  Dawn's `ios-arm64` prebuilt cannot be reused for another Apple platform, so
  Dawn is built from source for the SDK at hand (`scripts/build-dawn-ios-simulator.sh`
  there, `visionos/Build-VisionOSDawn.sh` here); the app exports its
  directories to the runtime through the environment.
- **Dolphin iOS**  informed the shape of the
  interface: a small native launcher, game data through the Files app, the
  emulator core on a thread of its own with UIKit never blocked by it.
- **Apple's CompositorServices and ARKit C APIs** supply what OpenXR runtimes
  supply elsewhere: frame pacing and prediction (`cp_frame_*`), the eye
  drawables and their view transforms and projections, the device pose
  (`ar_world_tracking_provider`) and the hand skeletons
  (`ar_hand_tracking_provider`).

## Architecture

### One runtime, a third graphics binding

`runtime/src/vr/openxr_integration.cpp` owns the pacing thread, policy
evaluation, the retained-layer protocol and the head-pose maths, written against
the backend-neutral vocabulary in `runtime/include/vr/openxr_backend.h`. It
selects one backend class at compile time:

| Platform | Backend | Binding |
| --- | --- | --- |
| Windows | `OpenXRD3D12Backend` (`openxr_d3d12.cpp`) | Dawn's D3D12 device; eyes copied on its queue into the XR images. |
| Android | `OpenXRVulkanBackend` (`openxr_vulkan.cpp`) | A second Vulkan device from the runtime; Dawn and it meet on `AHardwareBuffer`s. |
| visionOS | `OpenXRMetalBackend` (`openxr_metal.mm`) | Dawn's Metal device; the XR images are `IOSurface`s Dawn imports as shared texture memory. |

The Metal backend follows the D3D12 one step for step: Aurora renders straight
into the acquired swapchain images (no intermediate copy), a second pair of
swapchains holds the last submitted frame for retained resubmission, the
settings panel gets its own quad layer, and the virtual screen crops the eye
image to the drawn area so the room frames the picture.

### The OpenXR provider

visionOS ships no OpenXR runtime and no loader. Rather than rewrite the pacing
thread, the controller actions and the swapchain protocol against Apple's APIs,
`runtime/src/vr/visionos/` implements the OpenXR 1.0 entry points those call
(the ~45 `xr*` functions the runtime uses, plus `XR_KHR_convert_timespec_time`
and `XR_FB_display_refresh_rate`) on top of CompositorServices and ARKit. It
links in place of the Khronos loader as `mkw_openxr_visionos`
(`runtime/CMakeLists.txt`); the Khronos headers are fetched, nothing else of
the SDK is needed.

| OpenXR | visionOS |
| --- | --- |
| Instance, system, `xrEnumerateViewConfigurationViews` | The `cp_layer_renderer_t` the app hands over (`xr_visionos_set_layer_renderer`); eye sizes from the first drawable's view texture map, 1888 x 1792 until one is seen. A foveated layer's viewport is its rate map's logical screen (4493 x 3604), so there the eye is as large as the drawable's texture, which the layer allocates for its maximum render quality. |
| Session states | `cp_layer_renderer_get_state`: paused → `READY`/`SYNCHRONIZED` (should-render off), running → `VISIBLE`, `FOCUSED`, invalidated → `STOPPING`, `EXITING`. |
| `xrWaitFrame` | `cp_layer_renderer_query_next_frame` + `cp_frame_predict_timing`; the predicted display time is the frame's presentation time, the period its measured cadence (11.1 ms until measured). That time is the slot the compositor shows the frame in, about 27 ms after it is begun, so the Metal backend marks it exact and VR interpolation's scene playback follows its steps even for an image rendered late (`exact_display_times`; OPENXR.md, "Scene playback"). |
| `xrBeginFrame` | `cp_frame_end_update`, `cp_time_wait_until` a third of a display period before `optimal_input_time`, or more while frames miss (see "GPU deadlines" below), `cp_frame_start_submission`, the drawable, whose rate maps (a foveated layer) are kept for the writer's next eyes (`xr_visionos_view_rate_map`). On visionOS 26 and later a foveated layer's render quality is set here, from the render scale (`xr_visionos_set_render_scale`). |
| `xrLocateViews` | `cp_view_get_transform` (device-from-view) composed with the ARKit device anchor at the display time; the FOV from `cp_drawable_compute_projection`, which the runtime turns back into its own projection. |
| `xrEndFrame` | The provider *composites*: projection layers are drawn as full-view textured quads at a constant depth per eye, quad layers as world-placed quads; depth is written so the compositor can reproject; on a foveated layer each view's pass goes through the drawable's rasterization rate map for that view's texture, with no scissor, and an eye image drawn through a map of its own is sampled through that map's decoder; the composite's end signals an event that the writer's next eyes wait for on the GPU (`xr_visionos_last_composite_fence`); `cp_drawable_encode_present`, `cp_frame_end_submission`. |
| Swapchains | Triple-buffered `IOSurface`s with an `MTLTexture` each (`XrSwapchainImageMetalMKW` in `runtime/include/vr/visionos/xr_visionos.h`). The writer tags each eye image with the rate map it was drawn through, or none, before releasing it (`xr_visionos_swapchain_image_set_rate_map`). |
| Reference spaces | `LOCAL` and `STAGE` are the ARKit world origin, `VIEW` the device anchor. |
| Actions | `xr_visionos_input.mm`: hand-tracking gestures. |
| Time | `XrTime` is nanoseconds on the `mach_absolute_time` clock, the clock behind `cp_time_t`. |

Synchronisation between Dawn's queue and the compositor's uses
`MTLSharedEvent`s in place of the Quest's sync fds: after `xrWaitSwapchainImage`
the backend asks for the event and value at which the compositor's last read of
the image completes (`xr_visionos_swapchain_image_acquire_fence`), and Aurora's
Dawn `BeginAccess` waits on it; Dawn's `EndAccess` exports the event and value
its copy reaches, which the backend hands back before `xrReleaseSwapchainImage`
(`xr_visionos_swapchain_image_set_release_fence`), and the compositor's render
pass waits on it. Aurora's side is `aurora-main/lib/webgpu/metal_interop.cpp`
(`aurora/metal_interop.h`), the Metal twin of `vulkan_interop.cpp`, using Dawn's
`SharedTextureMemoryIOSurface` and `SharedFenceMTLSharedEvent` features.

### Passthrough and immersion

The SwiftUI `ImmersiveSpace` always opens in *mixed* immersion, where the
compositor blends the drawable over the surroundings by alpha. Whether the
room shows is the game's live `[vr] passthrough` setting alone (the same one
as on the Quest, on by default; "Show my room around the menu screen" in the
launcher's Settings > VR > Virtual screen, "Passthrough around the menu screen" in
the settings panel). It reaches the provider as `xr_visionos_set_frame_environment`: when set,
frames outside an immersive race clear the drawable transparent, so the room
frames the virtual screen and the immersive window; immersive races draw
opaque eyes and cover the room either way. A mixed space also shows the room
wherever the drawable's depth is 0 (reverse-Z infinity), whatever its alpha,
and decides that in tiles: an opaque frame therefore clears its depth to a
backdrop 100 m away (`kOpaqueBackdropMeters`), not to infinity, or the room
would show around the screen with a staircase of black at its edges. A layer without
`XR_COMPOSITION_LAYER_BLEND_TEXTURE_SOURCE_ALPHA_BIT` is written to the
drawable with alpha 1, as OpenXR ignores an opaque layer's alpha: the eye
images carry whatever alpha the game's TEV left (the held Bullet Bill's body
ends at zero), which mixed immersion would otherwise blend the room through.

### Input

The Vision Pro has no controllers. `xr_visionos_input.mm` derives the OpenXR
action state from the ARKit hand skeletons, and the provider is a real
`XR_EXT_hand_tracking` runtime (`xr_visionos_hand_tracking.mm`, with
`XR_EXT_hand_tracking_data_source` and `XR_FB_hand_tracking_aim`), so the
runtime's bare-hand driving (`OPENXR.md`, "Steering wheel and hand steering")
runs here exactly as on a Quest with the controllers put down.

**Drive with your hands** (`[vr] hand_tracking`, on by default here). While the
runtime holds hand trackers the hands are bare hands and the provider answers
the `khr/simple_controller` bindings:

| Gesture | Effect |
| --- | --- |
| Close a hand on the wheel or handlebar | Holds it (grasp from the fingers' flexion) and holds the gas; turn to steer. |
| Pinch (thumb to index) with an open free hand | Uses an item (Z). |
| Flick both hands up on the wheel, or a free hand | A trick or wheelie (one shake of the remote, Wii Remote mode). |
| Little-finger pinch | Pause (+). visionOS keeps its palm-up system gesture to itself. |
| Index pinch, no hand on the wheel | A (select); the pointer is by gaze, below. |

The joints come from `ar_hand_tracking_provider_query_anchors_at_timestamp` at
the frame's predicted time, so every 90 Hz frame has a fresh sample (the latest
anchors repeat between ARKit's ~30 Hz updates, which the flick detector would
read as a hand standing still). ARKit has no palm joint; the provider
synthesizes one between the wrist and the middle knuckle, oriented from the
wrist and knuckle positions (OpenXR's −Z towards the fingers, +Y out of the
back of the hand) whether ARKit measures or estimates them, so the held item
faces the player. The other joints keep ARKit's own axes (+X along the bone);
only their positions are read. With `[vr] real_arms` on (the default; "Show my
real arms" in the settings panel and the launcher's Settings) no hand of ours is
drawn: the app's `upperLimbVisibility(.visible)` composites the wearer's own
arms and hands over the immersive race, `BuildCockpit` sends each hand's pose
marked hidden, so Aurora draws no hand but still stands the held item
(`cockpit_item_hand`) over the real palm, and the character body is neither
posed nor drawn (`RuntimeConfigFile::VrCharacterBody`). Off, the app asks for
`upperLimbVisibility(.hidden)` and the cockpit is the other headsets' one: the
character body, or hands drawn from the joints, since the provider offers no
`XR_FB_hand_tracking_mesh`. The launcher reads the setting from the loaded game
(`mkw_visionos_real_arms`) before the immersive space opens and polls it twice a
second while the game runs, so the panel's checkbox applies live. Manual drift has
no gesture: choose Automatic drift. The headset panel's "Drive with your
hands" checkbox reads out each hand's grasp, hold and pinch for tuning.

**Off**, the hands play a Touch controller instead, as before:

| Gesture | Action |
| --- | --- |
| Index pinch | trigger / select |
| Middle-finger pinch | A (right) / X (left) |
| Ring-finger pinch | B (right) / Y (left) |
| Little-finger pinch | menu |
| Fist (fingers curled) | squeeze / grip (a fist near the wheel takes hold of it) |

In both modes: the grip pose is at the palm, from the hand skeleton; the left
aim pose runs from the wrist through the index knuckle; the right aim pose (the
Wii pointer) is look and pinch, below.

**Pointing is by gaze, adjusted by hand, pressed on release.** Aiming a
hand at a screen a few metres away proved far too coarse to land on a menu
button, and a press at the instant of the pinch landed where the eyes happened
to be. visionOS never exposes the gaze itself, but every pinch in an immersive
space arrives as a spatial event (`LayerRenderer.onSpatialEvent`, forwarded
through `mkw_visionos_spatial_event`) carrying the ray from the eyes to where
the user was looking when the fingers met, and, for as long as the pinch is
held, the pinching hand's pose. The provider aims the pointer hand's aim pose
along that ray at once, then moves it with the hand (the hand's displacement,
times a gain of 1.5, applied to the target at 2 m), so a wrong landing is
corrected by a small motion; when the fingers part it presses select where the
pointer is, for 120 ms, and the pointer stays parked there until the next
pinch. Either hand's pinch works, each with its own state, and the skeleton's
own index pinch never presses select, so nothing fires before the adjustment.
A pinch the system cancels presses nothing. Before the first pinch there is no
pointer. This holds on the virtual screen (menus, the flat-screen race); in an
immersive race the skeleton's pinch stands as it is and presses at once, since
there it is an item or a trick and the delay would only be lag. The provider
tells the two apart by the layers of the last `xrEndFrame`: a projection layer
means immersive.

That is enough for the menus, the settings panel and, with "Drive with your
hands", a race. A Bluetooth game controller (SDL3's GameController backend)
still works and is the way to race with the option off; `[controls]` bindings
apply as on the desktop. Haptics are no-ops.

### Platform glue

- **The games are frameworks loaded at Play.** The products are
  `WiiCompiledGame.framework` and `RetroRewindGame.framework`
  (`runtime/cmake/PublicProducts.cmake`), both embedded and signed with the app
  when the translation includes the mod. The app does not link them:
  `visionos/App/GameLibrary.swift` loads the chosen one with `dlopen` when the
  player presses Play and looks the C bridge up by name
  (`runtime/include/platform/visionos/visionos_host.h`), as the Quest launcher
  loads `libmain.so`. That order matters: dozens of the runtime's globals read
  `Config.toml` in their static initialisers, which run when the framework
  loads, so the launcher's Settings page has to have written the file first.
  `main()` becomes `mkw_runtime_main`, called on a 64 MiB game thread by the
  bridge in `runtime/src/platform/visionos/visionos_host.mm`. One process
  holds one game (they define the same runtime); switching means relaunching.
- **Retro Rewind and its pack.** Home's game switch (`GameChoice`,
  `GameModel.swift`) chooses the game, remembered in `UserDefaults`. The pack
  the modded game reads (`[paths] retro_rewind_root = "RetroRewind6"`, next
  to `DATA`) is fetched by `visionos/App/RetroRewindPack.swift`, a port of the
  Quest's `RetroRewindPack.kt`: Retro Rewind's own feeds
  (`RetroRewindInstall.txt`, `RetroRewindVersion.txt`,
  `RetroRewindDelete.txt`), the base zip unpacked into a staging folder and
  swapped in, updates applied in order with their deletions, `version.txt`
  written last; only the zip's `RetroRewind6/` subtree is kept. Zips are read
  with `ZipArchive.swift` (central directory, ZIP64, raw deflate through the
  Compression framework), streamed to disk from a temporary download. One
  thing the Quest and PC launchers do that this one cannot: rebuild the game
  when the pack's `Code.pul` changes (the translator binds the mod, and the
  base translation's inlining, to that file). So the configure records the
  pack version and the `Code.pul` SHA-256 the translation used
  (`RetroRewindBuild.swift`, generated from `App/RetroRewindBuild.swift.in`),
  the launcher installs the pack only up to that version. A pack whose
  `Code.pul` differs is not played: one older than that version (the app
  rebuilt for a newer Retro Rewind) is offered the update to it, and any other
  is shown as a mismatch until the app is rebuilt from it.
- **SDL without a window.** Aurora selects SDL's `offscreen` video driver and
  renders the flat image to a `CAMetalLayer` of its own
  (`aurora-main/lib/dawn/MetalBinding.mm`, `aurora-main/lib/window.cpp`): SDL
  never touches UIKit, so the game thread need not be the main thread. The app
  hosts that layer in its game window (`aurora_visionos_display_layer`). Dawn
  configures it on the frame worker, a thread without a run loop, so Aurora
  flushes Core Animation's transaction after each configure
  (`CommitDisplayLayerChanges`); without it the system never learned the
  layer's drawable size and format and the window stayed black. Aurora's frame
  worker stays enabled here (`aurora.cpp`), unlike macOS.
- **Crash and stall reports.** A fatal signal's crash log carries the host
  stack, walked with `_Unwind_Backtrace` and named with `dladdr` as on the
  Quest (`FormatHostStackTrace`, `main.cpp`); `atos -o` the build's game
  framework binary names the module offsets. A stall detector
  (`visionos_host.mm`) watches the presentation count
  (`VI_HLE_PresentedFrameCount`): when no frame is presented for 8 s after the
  first, it writes every other thread's stack to the run log once, each thread
  suspended only while its frame-pointer chain is read.
- **GPU deadlines.** The provider's composite command buffer waits for the eyes
  Aurora rendered, so its completion is when a frame is done on the GPU. A Metal
  completion handler compares it with the frame's
  `cp_frame_timing_get_rendering_deadline`, and the run log gets a
  `[mkw-visionos] GPU` line every 5 s while frames finish past it (every minute
  otherwise): frames, how many were late and by how much at worst, the closest
  and the average on-time margin, the longest composite, the window visionOS
  allows from the optimal input time to the deadline, how early frames started
  and how long they took from the start of submission to the GPU's end. A late
  frame is shown a refresh late, the previous image reprojected for the head
  alone, which none of the pacing thread's timings show. The window is one
  display period (10.00 ms at 100 Hz), fixed: waiting until the optimal input
  time left frames 0.0 to 0.1 ms to spare whatever their GPU cost, so any jitter
  made one late. The provider therefore starts each frame a third of a display
  period early (`BeginFrame` in `xr_visionos_compositor.mm`), for that much more
  pose prediction, and earlier still while frames keep missing: a late frame
  adds 0.75 ms and one within 0.3 ms of its deadline 0.25 ms, which leak away at
  about 0.6 ms a minute, up to a whole period; a frame more than half a period
  late is a stall no lead covers and adds nothing. In races the lead settled at
  5.8 to 7.4 ms. A headset image's eyes usually take about 6 ms of GPU and now
  and then 9 to 10; a composite that then shared the GPU with the next frame's
  eyes took 5 to 7 ms instead of 1. So the eyes wait on the GPU for the
  previous composite (`AuroraMetalStereoTarget::gateEvent`, a queue wait in
  Aurora's Metal Dawn patch; Dawn's own fences only hold back the copy into the
  shared surface), which costs nothing when that composite is long done. With
  `--fpslog` (`MKW_FPSLOG=1`) the provider also logs each window's slowest frame
  from its start: when the composite was committed, when Aurora's eyes were
  done on the GPU (a listener on their release events), when the composite ran
  and where the deadline was.
- **Two displays.** The headset owns the display only while the OpenXR session
  runs (`aurora_set_stereo_display_active`, from the integration's
  `SetSessionActive`); otherwise Aurora presents the plain mono image to the
  window, whatever `mirror_view` says, and only while the window is on screen
  (`aurora_set_display_layer_visible`). Each presentation job carries the
  answer it was encoded with, so a switch never puts a cleared image in the
  window. First person (the hidden driver, the character body) applies only
  while the session runs, so the window keeps the game's own camera
  (`MkwVRPolicySessionActive`).
- **Guest memory.** The flat guest space is reserved at 480 GiB
  (`runtime/include/guest_abi/flat_memory.h`); `vm_allocate` replaces
  `mach_vm_allocate`, whose header the SDK refuses; each region is an unlinked
  file in `TMPDIR` mapped twice, since the SDK has no `mach_vm_remap` either
  (`guest_flat_memory_macos.cpp`; macOS aliases anonymous memory with
  `mach_vm_remap` instead). The app carries the
  `extended-virtual-addressing` and `increased-memory-limit` entitlements
  (`visionos/App/WiiCompiledVision.entitlements`). The translated code takes
  the flat path (plain loads and stores at the fixed base): the Darwin backend
  used to fall back to the checked path (`Memory::Read*`/`Write*`, a bounds
  check, a page-table lookup and a deferred-read check per access) because
  Apple Silicon's 16 KiB pages are larger than the Wii's 4 KiB, which cost the
  video-background menus half their frame rate (28 FPS on the cup select) and
  slowed every memory-heavy guest routine. The backend now protects deferred
  EFB-read destinations at 16 KiB granularity and, on the fault the runtime's
  POSIX handler routes to `HandleAccessViolation`, materializes every pending
  read sharing the page before reopening it; the MMIO window is `PROT_NONE`
  and a read there is reported fatally, as elsewhere. The executable-write
  guard is not implemented (code and data share 16 KiB pages).
  `MKW_CHECKED_GUEST_MEMORY=1` restores the checked path. Only visionOS takes
  the flat path: macOS keeps the checked path upstream's backend chose.
- **Directories.** The app's `Documents/WiiCompiled` folder holds `Config.toml`,
  `DATA` (the extracted disc), `NAND` and `Logs`; it is visible in the Files
  app and through Finder file sharing (`UIFileSharingEnabled`). The Mii parts
  My Miis downloads live apart from it, in `Application Support/MiiRendering`. Bundled
  resources (`wii_bootstrap/`, `dsp_coef.bin`, `initial_pipeline_cache.db`)
  live at the bundle root, where `RuntimePlatform::ExecutableDirectory()` finds
  them (`host_platform.cpp`). The runtime's transcript is mirrored to the
  unified log (subsystem `org.wiicompiled.vision`) since stdout goes nowhere on
  a device.
- **Blob assembly.** A translation made on Windows or Linux carries
  PE/COFF or ELF section directives in `data_sections_init_blobs.S`;
  `PublicProducts.cmake` rewrites them for Mach-O and adds the `_`-prefixed
  label aliases (`generate-data-init --target-os macos` emits that syntax
  directly).

### The app

`visionos/App/` is a SwiftUI app: a launcher `WindowGroup`; the game's window
(`GameWindowView`); and an `ImmersiveSpace` whose content is
a `CompositorLayer` (dedicated layout, `bgra8Unorm_srgb`, `depth32Float`,
foveated when `[vr] foveation` is on and the device supports it), whose
`LayerRenderer` goes to the provider.

The launcher is laid out as the PC launcher (WheelWizard VR) and the Quest's
are, in Wheel Wizard's palette (`LauncherTheme.swift`, the Quest's
`colors.xml`, shared with [the installer app](#the-installer-app)): an opaque window with a sidebar (the app's name, the primary
Retro Rewind licence's card, the pages under General, and a bottom bar with the
info menu, Settings and the version) beside the open page. The pages are Home
(`HomeView`), My profiles when the app carries Retro Rewind, My Miis and
Settings. Home is the Quest's: the wheel trails behind a tall card with the
game switch when the app carries both games, the game's title and one main
button that is always the next step (Check again while `DATA` is missing or
incomplete, Download or Update Retro Rewind while the pack is not playable, Play,
Show game while the game runs), and a banner over the page for what is missing
or went wrong. visionOS never tells an app where the eyes rest, so the
controls' hover colours are custom hover effects the system draws
(`hoverFill`).

Play starts the game thread at once and opens the game window, an ordinary
window in the Shared Space, so the player's other apps stay usable beside it
and the Digital Crown leaves the game running. The window hosts Aurora's
display layer, letterboxed at the game's aspect, and keeps 16:9 as it is
resized (UIKit's uniform resizing). Its plain style shows black rather than
glass around the picture and clips nothing, so the picture is clipped to the
corners of visionOS's own windows (a continuous 46 pt radius, measured against a
default window in the simulator). It is a window group keyed by one value, so
opening it again brings the same window forward: the layer can only be in one
view, and the view last put in a window takes it. Its ornament holds Settings
(the settings bar, pushed as the desktop's F10) and Quit game. Once it is on
screen it closes the launcher, which visionOS would not let go while it was the
app's last window. With no game behind it (visionOS restores it when the app
is launched again, or the game ended) the window shows the launcher itself, and
Play turns it back into the game. Home offers Show game for a game
window the player closed. The game's audio is anchored to the listener rather
than to a window.

A pinch on the window's picture is the game's Wii Remote, with the headset's
look-and-pinch semantics: the pointer goes where the pinch lands and follows it,
and the pinch ending presses A for 120 ms (`mkw_visionos_window_pointer`,
`wii_remote::HostPointer`, merged into the Wii Remote sample while the headset
supplies no pointer). It is also pushed as SDL mouse events for the settings
bar. Hands are not tracked outside an immersive space, so racing in the window
needs a game controller. visionOS turns a controller's buttons into pinches on
the window the player looks at; a `GCEventInteraction` for gamepads on the
game's view keeps them for the Game Controller framework, which SDL and so the
game read.

The immersive space follows the game. `MkwVRPolicyImmersiveWanted` asks for it
during a race shown immersively (VR on, not Flat Screen) that a player on this
console takes part in: the race scene's first screen has a local human racer
(`RaceHasLocalHuman`, `mkw_vr_player.h`), so the title screen's demo race and
replays stay in the window. With race intros on the virtual screen
(`flat_race_intro`, the default) the course preview stays in the window too,
and the space opens at the countdown. `ImmersionRequest`
(`vr/immersion_request.h`) opens at once. A race past its course preview
leaves its scene only when it is over (results and the pause menu are drawn
over the race scene and count as the race), so the request lets go as soon as
the wish ends: the menus, the next course's preview and the online vote get
the window back without a wait, and each race of a cup opens its own space.
Each race restarts its scene once early in its course preview (run logs:
"exited RaceScene", "Scene Restart", then "race intro over"), two or three
frames without a race scene; a preview shown immersively (`flat_race_intro`
off) is held 0.5 s past the wish, which outlasts that.
`mkw_visionos_presentation_state` reports that, the session's state and the
count of race scenes entered (`MkwVRPolicyNoteRaceEntered`); the app's
watchdog polls it ten times a second and opens or dismisses the space with the
game window's environment actions, one request at a time
(`GameModel.followImmersion`). A space the player closes with the Digital
Crown, or one visionOS refused to open, stays closed for that race: the race
goes on in the window, whose ornament then offers **Enter immersive**, and the
next race opens it again.

The game window stays open while the race is in the headset, empty and without
hit testing, for two reasons: the app keeps a scene when the space closes
(visionOS ends an app with none, and the Digital Crown would send the game to
the background), and a controller's buttons reach the game only through a
window. A `CompositorLayer` is no view and cannot ask for controller events, so
the game window does it for the race too
(`handlesGameControllerEvents(matching: .gamepad)` on its root while the game
runs); without a window visionOS turns the buttons into pinches and only the
stick clicks get through. The window sits where the player left it, often over
the kart, so its scene hides the window bar and close button meanwhile
(`Scene.persistentSystemOverlays`; the view modifier of that name leaves a
window's controls alone). visionOS still shows them while the player looks at
the window, and a pinch or a controller button can then close it. A window
closed during the race only goes to the background, as the app's last
nonimmersive scene, without disappearing, so its scene phase is what reports
it: the app opens it again after 0.3 s (`GameModel.gameWindowLeft`), a wait
the whole app's brief trip to the background on a Crown press does not
outlast. When the race is over the app opens the window again as well, should
it be gone, and waits for it to be on screen before it dismisses the space
(`GameModel.showGameWindow`). If it does not come, the space stays, with the
menus on the virtual screen, and the next poll tries again. The actions that
open scenes belong to a scene's content, so the game window hands them to the
model when it appears and, on visionOS 26, so does the space (`GameSpace`, a
`CompositorContent` with an environment): the scene that appeared last is the
one alive.

When the Digital Crown closes the space, the app also asks for the game window
at once, from the space's `onDisappear` on visionOS 26 and from the watchdog's
poll, which only brings it forward when it is there. If visionOS has already
sent the app to the background, the window is back when the player opens the
app again: visionOS restores the app's last window, and the launcher, should it
be the one that opens, opens the game window while a game runs.

Each space starts a new ARKit session, whose first poses can still move as
tracking settles, so the app recenters (`mkw_visionos_recenter`, which is
`OpenXRRequestRecenter`) one second after the headset starts presenting, and the
cockpit seat is measured from settled poses. On visionOS 26 the space's
`onWorldRecenter` also recenters when the player holds the Digital Crown; a
`CompositorContent` builder takes nothing conditional, so earlier systems open
a second space declaration (`GameModel.legacyImmersiveSpaceID`) without that
hook.

SDL marks its window minimized when the app resigns active (the Digital Crown's
Home View) and restores it on `UIApplicationDidBecomeActive`. With several
scenes that notification can arrive before the leaving scene resigns, which left
the window minimized while the player looked at it: Aurora refused every frame
and the game froze. The app therefore reports every scene that becomes active
(`mkw_visionos_scene_active`: the app's aggregate scene phase and the game
window's) and an immersive space's layer renderer arriving, and the bridge runs
SDL's own `SDL_OnApplicationDidEnterForeground` when the window is still
minimized, logging that it did. A backgrounded app still stops its frames,
since it may not use the GPU.

The provider's session follows each space: STOPPING and IDLE when it
closes, READY on the next one's layer renderer, with a new ARKit session for it
(`Compositor::EnsureTracking`). The compositor holds the renderer a frame came
from until that frame ends (`m_frameRenderer`), since the app sets the next
space's renderer from the main thread. A frame whose layer went away has no
drawable and is only dropped: ending its submission is a CompositorServices
assertion, which aborted the game when the Crown closed the space mid-race. In
frame-first pacing (VR interpolation) a session that stops while the pacing
thread repeats the retained frame ends that frame through the usual cancel or
submission instead of failing (`OpenXRMetalBackend::RepeatFrame`).

The Settings page mirrors the Quest launcher's (`android/.../launcher/SettingsPage.kt`)
for what the Vision Pro supports, in the same tabs: VR (race view, headset render
scale, foveated rendering, frame interpolation, virtual screen), Camera,
Graphics, Controls (with what each hand gesture is), Audio, Other (the folders,
the Retro Rewind pack's state, diagnostics) and About (the version, how to play,
credits, licence); the Quest's Voice tab has no counterpart. It edits `Config.toml` with
`visionos/App/TomlConfig.swift`, a port of the Quest's `TomlConfig.kt` that
follows `RuntimeConfigFile::WriteSetting` line for line, so comments and keys it
does not know survive. Every change is saved at once and applies at Play. A
watchdog polls the bridge: when the runtime returns, the launcher says so.
**A second run needs a relaunch of the app**:
the runtime keeps process-wide state (the fixed guest reservation, HLE
singletons) a second start would trip over.

My Miis is the Quest launcher's My Miis (`docs/quest-port.md`, "My Miis"),
ported to Swift, so a player can go online under their own Mii instead of a
guest. `MiisView` lists the Miis of the Wii's Mii database in the game's NAND,
`shared2/menu/FaceLib/RFL_DB.dat`, favourites first, and makes, edits,
duplicates, imports, exports and deletes them; `MiiEditorView` is the editor,
with the same ten pages, ranges and value displays as the Quest's and the PC's.
The game's own Mii library reads that file, so a Mii made here is offered in
the game when a licence is created and in License Settings > Change Mii, in
both games: Retro Rewind's Riivolution save redirect covers only the title's
data folder. The NAND is found as the runtime finds it: `[paths] nand_root`
resolved against `Config.toml`'s folder, else `Documents/WiiCompiled/NAND`
(`GameStorage.nandDirectory`, `RuntimeNandPath` in `nand_path.h`).
`MiiDatabase.swift` is `MiiDatabase.kt`: a new NAND has no database, so the page
creates the Wii's empty one the first time it opens (the hidden database's
10,000 entries linked to nothing, `0x7FFF`); every change checks the file's
CRC-16/XMODEM first and refuses a corrupt file, and writes through a temporary
file. A Mii is the 74-byte block of the PC's `MiiSerializer` (`Mii.swift`),
which, like the PC's and the Quest's, writes zeros in the bits the format leaves
unused, where a Wii may have stored something.

A Mii made or duplicated here gets a new ID and this console's system ID, from
the MAC address the runtime derives from `setting.txt`'s serial
(`RuntimeConsoleIdentity::FromSerial`). The Quest asks the player to start the
game once so that the runtime writes that file; here, where each game run needs
the app relaunched, the launcher writes it the first time a Mii is made, as
`RuntimeNandSettings::Ensure` would (the serial from the clock, Dolphin's PAL
fields, the same encryption, `MiiIds.ensureConsoleMac`), and never replaces an
existing file, even a damaged one. The runtime then finds a valid file and
keeps it. An imported `.mii` gets the PC's import address and, like any Mii from
another console, a globe. A tap selects one Mii; after **Select** in the title bar,
taps add and remove Miis, where the Quest uses a long press. Each Mii also has
a context menu with its actions. Export writes the `.mii` files to a temporary
folder and moves them where the player chooses (SwiftUI's `fileMover`); Import
takes any number of files. Changes are refused while the game runs.

The pictures come from the Quest's Kotlin renderer ported to Swift
(`MiiRenderer`, `FflResource`, `MiiBodies`), framed as the PC's `face`
pictures, with the Quest's one deliberate fix (a beard in the facial hair
colour). `MiiRenderResource` downloads FFL's Mii parts once from the Internet
Archive's copy of Miitomo's `AFLResHigh_2_3.dat` (a 4.4 MB zip, unpacked with
`ZipArchive`) and the 3DS body models (29 KB) from WheelWizard's repository,
checks each against its SHA-256, and keeps them in the app's Application
Support folder, out of the Files app and of backups: they are Nintendo's and
never in the app. Until then Miis show as silhouettes and the editor's choices
as numbers. `MiiImages` draws on two threads and caches by look; the editor's
face is drawn one request at a time, so a burst of changes costs one render.

My profiles is the Quest launcher's My profiles (`docs/quest-port.md`), the
PC's UserProfilePage. It shows only when the app carries Retro Rewind, whose save
it reads: online play is Retro Rewind's, on Retro WFC, and the unmodded game has
no server to reach. `ProfilesView` shows the four licences of the save the pack's
Riivolution XML redirects to, `riivolution/save/RetroWFC/RMCP/rksys.dat` in the
virtual SD card around the pack (`RiivoFindXmls`, `GameStorage.retroRewindSave`),
one at a time. Each has its Mii turned three-quarters, its name, its friend code
(derived from the profile ID as `FriendCodeGenerator` does) with Copy, Make
Primary (the licence the page opens on) and WheelWizard's badges, beside a VR
History page and a Stats page (VR, BR, games won and played). The VR and BR come
from Pulsar's `RRRating.pul` in the NAND when it knows the profile
(`RksysProfiles.swift`, the PC's `RRratingReader`). Retro WFC's public API gives
the rest (`RetroWfc.swift`, `ProfileStore`):
- A licence is Online, with a glow, while its friend code is in one of
  `/api/roomstatus`'s rooms, asked every 40 s while the page is on screen.
- `VrHistoryView` draws `/api/leaderboard/player/<fc>/history?days=N` with Swift
  Charts, by time or by match, over the PC's periods, and reloads whenever the
  page reads the save again.
- `/api/leaderboard/player/<fc>` gives the Mii the licence last played with and
  Retro WFC's 64-pixel picture of it, kept in the app's caches.

The Mii shown is the one of the Mii database with the licence's ID, as the PC
looks it up, so a Mii made in My Miis shows once a licence takes it; else
Retro WFC's, while its ID is still the licence's; and Retro WFC's picture until
the Mii parts are downloaded. Renaming a licence and changing its Mii are the
game's License Settings. The sidebar's card shows the primary licence (else
the first) the same way, as the Quest's and the PC's do, and opens My profiles;
the launcher reads the save for it when it opens, when the app comes back to
the front and when the game starts or ends.

The page's **Import** and **Export** move a whole profile between devices, which
neither the PC nor the Quest does (`ProfileTransfer`). Retro WFC ties a profile
to its console. Each licence keeps its own login IDs in `rksys.dat`, but the
login also sends the console's serial (`csnum`, `setting.txt`'s CODE and SERNO;
Retro WFC answers error 22005 to a serial the profile does not know), and this
runtime derives the console's MAC address from that serial too. An export is
therefore one zip of:
- Retro Rewind's save folder, and the unmodded game's;
- the Mii database;
- `setting.txt`, `DWC_AUTHDATA` (the console's Nintendo WFC user ID) and
  `keys.bin` when the NAND has one (the device certificate; without it the
  runtime uses Dolphin's default);
- Pulsar's `RetroRewind6` folder: `RRRating.pul`'s VR and BR by profile ID, the
  settings and the ghosts.

The zip mirrors the app's folders (`riivolution/…`, `NAND/…`, which the Quest's
match) and carries a README; `ZipWriter` writes it with the Compression
framework's DEFLATE. Import finds each part by its NAND or SD card path wherever
it sits in an archive, so a zipped Dolphin `Wii` folder and Riivolution folder
read too, and checks each part as the game would: a save's size and CRC-32, the
Mii database's CRC-16, the fields `RuntimeNandSettings::HasIdentity` requires of
`setting.txt`, and `DWC_AUTHDATA`'s 32 bytes. A sheet shows the licences, what
each part does, and the console the headset becomes. It warns that a profile
goes online from one device at a time, or, without a `setting.txt`, that Retro
WFC may refuse it. The current profile is first exported into
`Documents/WiiCompiled/Backups`, and importing that file goes back. Import writes
files over the headset's and never deletes any, so files the archive lacks stay.
The Miis are merged block for block, a Mii with the same ID taking its slot, so
no bit a Wii wrote is lost. Both are refused while the game runs. A profile from
Dolphin keeps its serial but not its MAC address, which Dolphin takes from
Dolphin.ini.

## Building

Players: follow [`visionos-getting-started.md`](visionos-getting-started.md);
`visionos/Make-VisionOS-App.command` runs every step below from the disc image
to the app on the headset, skipping what is already done, and
[the installer app](#the-installer-app) runs that script behind a window. There is no
distributable build and there cannot be one: visionOS runs only code signed
by Apple or by the device's own developer, an app may not load code it did not
ship with (so the Quest's on-device compilation has no equivalent), and a
TestFlight build would have to carry the translated game. Each player
therefore makes the app from their own disc, as the Quest and PC launchers
build from the user's disc.

The steps by hand, for development:

Prerequisites: an Apple Silicon Mac, Xcode 26 or later with the visionOS
platform installed (the provider calls `cp_frame_query_drawables`, which only
the visionOS 26 SDK declares), CMake 3.28+, Ninja, Python 3, git, and a .NET SDK, 8 or later,
for the translator (built for .NET 8, it rolls forward to a newer runtime when 8
is absent). An Apple ID (a free personal team suffices for a headset paired
with the Mac) for signing.

1. **Translate the game** exactly as for the desktop:
   `docs/building-macos.md`, steps 1 to 5 (extract the disc, build the
   translator, translate, `generate-data-init`, `emit-build-shards`). The
   translation is platform-neutral; `generated/build_shards/shards.cmake` must
   exist. For Retro Rewind, include step C: download the pack
   (`RetroRewindInstall.txt` on `update.rwfc.net` names the current full zip;
   only its `RetroRewind6/` folder matters), stage its `Code.pul`, translate
   the base *with it staged* (the translator refuses to reuse a base
   translation made without the mod's `Code.pul`), then `translate-mod` and
   `emit-build-shards` with `--resolved-profile`/`--retro-cpp-dir`.
2. **Build Dawn for the visionOS SDK** (once, cached under
   `.scratch/visionos-dawn/`; compiles all of Dawn and Tint, Metal only). The
   script applies Aurora's Metal patch first (`aurora-main/patches/dawn/apply_metal.py`,
   the rate maps of foveated eyes and a queue wait on a shared event),
   restoring the files it edits from the
   source archive so an older patch never stays underneath; the patch's
   sources are part of the cache key, and `aurora-dawn.json` records its ABI
   version (`AuroraRrmAbi`), which `AuroraDawnProvider.cmake` turns into
   `AURORA_DAWN_RRM`:

   ```bash
   visionos/Build-VisionOSDawn.sh            # device
   visionos/Build-VisionOSDawn.sh --simulator
   ```

3. **Build the app**:

   ```bash
   visionos/Build-VisionOS.sh --team <TEAMID> [--bundle-id <ID>] [--retro-rewind-dir <RetroRewind6>] [--simulator] [--install]
   ```

   This configures `visionos/CMakeLists.txt` with the Xcode generator (the
   runtime tree is a subdirectory of that project), builds
   `WiiCompiledVision.app` under `build-visionos/Release-xros/`, and with
   `--install` puts it on the paired headset with `devicectl`. `--open` opens
   the generated Xcode project instead, for signing setup or debugging. The
   Dawn package goes in by URL with its SHA-256, so a rebuilt package (a new
   patch) replaces the copy FetchContent unpacked into the build folder.
   After an Xcode update the CMake cache still names the old SDK's folder, which
   is gone; the script notices, cuts the cache down to its `MKW_VISIONOS_*`
   values (the team, the bundle identifier) and configures again.
   Retro Rewind is embedded whenever the translation has it;
   `--retro-rewind-dir` names the pack folder the mod was translated from, so
   the app knows which pack version to install on the headset
   (`--without-retro-rewind` leaves the mod out).

   The bundle identifier is `org.wiicompiled.vision.<team id>` (lowercase),
   or `org.wiicompiled.vision` without a team: that one is registered to the
   project's team, and an App ID belongs to one team only, so every other team
   needs its own. `--bundle-id` sets `MKW_VISIONOS_BUNDLE_ID` to choose
   another; CMake keeps it in the cache, and a cache from before the team-made
   default keeps the identifier it holds. `Make-VisionOS-App.command` reads the
   built app's `CFBundleIdentifier` back for the disc copy and the launch. When
   it does not find exactly one team (from the valid Apple Development
   certificates, then Xcode's `IDEProvisioningTeamByIdentifier` and older
   `IDEProvisioningTeams`), it asks in the Terminal for a number from the list
   or a pasted Team ID; the installer app offers the same teams, starting from the one that
   signed the last build.

   By hand:

   ```bash
   cmake -S visionos -B build-visionos -G Xcode \
       -DCMAKE_SYSTEM_NAME=visionOS -DCMAKE_OSX_SYSROOT=xros \
       -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=2.0 \
       -DAURORA_DAWN_PACKAGE_URL=file://$PWD/.scratch/visionos-dawn/dawn-visionos-arm64.tar.gz \
       -DMKW_VISIONOS_TEAM=<TEAMID> \
       -DMKW_VISIONOS_RETRO_REWIND_ROOT=/path/to/RetroRewind6
   cmake --build build-visionos --config Release --target WiiCompiledVision -- -allowProvisioningUpdates
   ```

4. **Game files.** Launch the app once so it creates `Documents/WiiCompiled`
   with a first `Config.toml` (VR on, `dvd_root = "DATA"`), then copy the
   extracted PAL disc (the folder holding `sys/` and `files/`) into `DATA` with
   the Files app or Finder file sharing. For Retro Rewind, pick it in the Play
   tab and press **Download Retro Rewind**: the launcher fetches the pack
   (about 2 GB) from Retro Rewind's server into `RetroRewind6` beside `DATA`,
   at the version the app was built for, and offers updates up to that version
   later. The pack is needed on top of the disc, as on the other platforms.

Sideloading with a free Apple ID re-signs weekly and allows three apps on the
device; the capabilities used here (Extended Virtual Addressing, Increased
Memory Limit) are ordinary Xcode capabilities.

### The installer app

`visionos/Installer/` is WiiCompiled Vision Installer, a SwiftUI Mac app (macOS 14 or later)
laid out as Wheel Wizard is: the sidebar with the headset in place of the profile, Home with the
wheel trails, the game switch and one main button that is always the next step, This Mac, Build and
Settings. It compiles the headset launcher's `LauncherTheme.swift` and `WheelTrails.swift`, which
is where the look lives; `LauncherMetrics` holds the sizes that differ.

It knows nothing about building. `Make-VisionOS-App.command` stays the one place that does, and
the app starts it in two ways:

- `--check` reports what the Mac has and lacks, and what earlier runs left: the teams, the
  headsets, the extracted disc, the pack, the translation, and the built app with its signature's
  expiry and team. Step 1 of a build uses the same functions but stops at the first thing missing.
- a build, with the player's choices as the script's options and no Terminal for it to ask
  questions in.

With `MKW_BUILD_EVENTS=1` the scripts print a `MKWCBUILD:<KIND>:<fields>` line beside each
message meant for people; `ScriptOutput.swift` parses them and `BuildProgress.swift` turns them
into steps, progress and failures. `MKWCBUILD:STEP:` lines are printed with or without it, as the
other platforms' build scripts do. `xcodebuild` never says how much is left, so the app counts the
sources of `WiiCompiledVision` and its dependencies in the generated Xcode project and compares
the files compiled so far; once nine tenths of them have objects the build is an update, and only
the number of compiled files is shown (unless the SDK changed, which compiles them all again).

`Build-Installer.sh` compiles the app with `swiftc`, signs it ad hoc and writes the project's
place into its `Info.plist`. It needs Xcode, since the Command Line Tools do not carry SwiftUI's macros;
without it, a double-clicked script says so and asks its questions in the Terminal. The logs of
the last ten runs are in `~/Library/Logs/WiiCompiled Vision Installer`.

## Validation status

Done on an Apple Silicon Mac with Xcode 27 (visionOS 27 SDK):

- `visionos/Build-VisionOSDawn.sh` builds the pinned Dawn revision for
  `CMAKE_SYSTEM_NAME=visionOS` with Aurora's Metal patch (Metal only, 19 MB
  static archive, Mach-O platform `xros`, `SharedTextureMemoryIOSurface`
  present, `AuroraDawnRrmBind`, `AuroraDawnRrmVersion` and
  `AuroraDawnMetalQueueWaitForEvent` exported); the patch applies to pristine
  files and a second run changes nothing.
- `cmake -S runtime -G Xcode -DCMAKE_SYSTEM_NAME=visionOS ...` with that
  package configures (`MKW_BUILD_PRODUCTS=OFF`, no translation at hand), and
  `aurora_core` (including `metal_interop.cpp`, `gpu.cpp`, `MetalBinding.mm`,
  `window.cpp`, `aurora.cpp`), `mkw_openxr_visionos` (all 49 exported `xr*`
  symbols) and `mkw_platform` build without warnings from the new sources.
- Syntax-checked against the same SDK (`clang++ -fsyntax-only`, target
  `arm64-apple-xros2.0`): `openxr_metal.mm`, `openxr_integration.cpp`,
  `openxr_input.cpp`, `visionos_host.mm`, `host_platform.cpp`,
  `guest_flat_memory_macos.cpp`, `main.cpp`, `settings_overlay.cpp`.
- The Swift sources type-check with `swiftc -typecheck` against the SDK.
- The translator, built for .NET 8 with `RollForward` set to `Major`, builds
  with the .NET 10 SDK and runs where the .NET 10 runtime is the only one
  installed, as with Homebrew's current `dotnet-sdk` cask alone. There, the
  base game's `translate-recursive` output (source bundle, metadata,
  mod-awareness file) is byte-identical to the one made on .NET 8.
- With a base-game translation (29,637 functions, 72 shards),
  `visionos/Build-VisionOS.sh --team <id>` produces a 119 MB
  `WiiCompiledVision.app` that passes `codesign --verify --deep --strict`, with
  the two kernel entitlements and the bundled resources in place. Two Xcode
  facts shaped `visionos/CMakeLists.txt`: every Mach-O in the project would be
  signed (so signing is disabled for the library targets and enabled for the
  app alone), and a post-build copy lands after the seal (so the resources are
  bundle resources, the bootstrap folder as a folder reference).

- **Simulator** (visionOS 27, Apple M1 Max): the app installs with `simctl`,
  the disc copied into its container, and with `simctl launch ... --autoplay`
  the game boots into the immersive space and renders the title sequence on
  the virtual screen (3840 x 2160 per simulated eye). ARKit reports hand
  tracking unsupported there, so the provider runs head tracking only.
- **Device** (Apple Vision Pro, visionOS 26.6.1, wired): installed and
  launched with `devicectl`, the disc pushed into the app's data container
  with `devicectl device copy to`. The OpenXR session reached FOCUSED, eyes are
  1888 x 1792, hand tracking was granted, the Wii Remote pointer (hand aim pose)
  reached the menu screen, the settings panel got its quad layer, and a race
  started with the stereo GX replay prepared for both eyes and submitted as a
  projection layer.

Two runtime facts surfaced on the way and are now handled: globals in the
settings overlay load the config during static initialisation, before any Swift
runs, so the bridge fills `dvd_root` into the cached config as well as the file
(`visionos_host.mm`); and SDL ties its virtual-joystick driver, which relays
OpenXR input to the game, to HIDAPI, which it turns off on visionOS, so
`aurora-main/cmake/AuroraSDL3Patches.cmake` loosens that dependency.

- Frame timing (`--fpslog` launch argument, Aurora's five-second frame log with
  GPU pass timings and the GX thread's costliest records): with flat guest
  memory the cup-select menu went from 28.5 FPS (game thread bound, GPU idle at
  4.4 ms) to a locked 60, and a Ghost Valley 2 race holds 60 FPS in stereo with
  a 5 to 6.5 ms GPU span per frame.

- My Miis: the Swift renderer draws what the Quest's Kotlin one draws,
  pixel for pixel. On the real Mii parts, 555 of 555 pictures were identical to
  the Kotlin sources' own output: 164 Miis covering every part and colour, with
  and without bodies, turned three-quarters and whole, and every flat part's
  choice icons. The Quest's `MiiDataTest`, `MiiDatabaseTest`, `MiiIdsTest`,
  `MiiRendererTest` and `MiiBodiesTest` pass on the Swift port.
  `MiiIds.encodeSettings` writes the same bytes as `RuntimeNandSettings::EncodeNew`
  on 3,005 serials, and the runtime's `Read`, `HasIdentity` and `Ensure` accept
  the launcher's `setting.txt` and leave it as it is. In the visionOS simulator
  the page created the database, drew the list and the editor's pages, and made,
  renamed and saved Miis; the new Mii carried the system ID the runtime derives.
  On an Apple M1 Max a list picture takes 4.5 ms to draw and the editor's
  600-pixel face 14 ms. On the device, Miis made there were offered in the
  game.
- My profiles: the Quest's `RksysProfilesTest` and `RetroWfcTest` pass on
  the Swift port. On a Quest's Retro Rewind save it read the licence, its
  friend code, `RRRating.pul`'s VR and its Mii from the Mii database. In the
  simulator it showed them with Retro WFC's live VR history, and with faked
  data the online glow and every badge.
- Profile Import and Export, on copies of a Quest's data and of the headset's:
  - The Quest's export (14 files, 262 KB) imported onto the headset moved its
    save, identity, Wi-Fi login and ratings. The headset's own ghost and Mii
    stayed, and the Quest's Mii replaced the one with its ID block for block.
  - The backup restored the headset's identity and save.
  - A zipped Dolphin layout read; a path leaving the archive was ignored, and
    damaged parts were refused.
  - In the simulator the confirmation sheet, the import and Export's
    destination picker ran.
  - Neither My profiles nor its Import and Export has run on a headset yet.
- The launcher's Wheel Wizard layout, in the simulator (the launcher alone, its
  games not embedded): Home with no disc, with an incomplete `DATA`, ready to
  play, and on Retro Rewind without its pack; the sidebar's card and My profiles
  on a synthetic save; My Miis; every Settings tab. On the Vision Pro the
  layout, its colours and the window's size look right, hover colours included
  (custom hover effects, which visionOS draws where the eyes rest, so the
  simulator, run without a pointer, never showed them).
- The `openxr-work` merge (upstream v0.9.3 and v0.9.4, voice chat, the Quest
  work), on the device: `Make-VisionOS-App.command --retranslate` translates
  both games and builds, signs and installs the app, and both games start
  from Play. The Bullet Bill held in the cockpit is opaque, and "Show my real
  arms" shows the wearer's arms when on and the character body when off.
  With the space always in mixed immersion, `[vr] passthrough` alone shows
  the room around the menu screen, or black all around it when off.
- The game window and the immersive space, on the device: a race shown
  immersively opens the space once its course preview is over and stays in it
  through the countdown; a controller drives the race from its first frame in
  the space, through the empty game window kept open behind it; and that
  window, closed mid-race, comes back on its own while the race carries on.
  Next Race returns to the window at once, without the loading screen in the
  space; a Grand Prix goes back to the window between races and into the space
  again at each countdown; and the Digital Crown mid-race leaves the race
  playing in the window, with no glimpse of the Home View. Online, with the app
  rebuilt for Retro Rewind 6.13.5 and the headset's pack updated to it, a few
  Retro WFC races went from the window to the space and back without a fault.
- The foveated layer, on the device (2026-11-29, two Retro Rewind races at
  render scale 75%, `resolution_multiplier` 1): visionOS granted it, the player
  saw nothing wrong with the picture, and the maps kept their sizes through the
  run (OPENXR.md, "Foveated rendering"). A test pass in that build, since
  removed, showed that viewports and scissors count logical pixels under a map
  and fragment positions physical ones. visionOS ran these races at 100 Hz, so their
  late frames (7 in 1000, nearly all under 1 ms past the deadline, the worst
  7.7 ms) do not compare with the 90 Hz uniform lap's (2 in 1000).
- The foveated eyes, on the device (2026-11-29, Retro Rewind races): the eyes
  drawn through the maps (a 4493x3604 logical screen in 1856x1792 of an
  1888x1792 texture at the default quality), the picture whole, without
  flicker or glitches at race start and end, and much sharper where the player
  looks. The render scale moved the render quality live (0.25 gave 0.109 and
  eyes of 1536x1440). Late frames, per 1000: 7.3 with the foveated layer and
  uniform eyes at 75% (100 Hz), 17.2 with foveated eyes at the default quality
  (100 Hz), 31.7 at the lowest quality (a short lap, 100 Hz), 10.8 once frames
  started a third of a period early, 4.5 with the geometry cache on as well,
  and 5.9 at the default quality again (a lap visionOS ran at 90 Hz). The
  player found lurches rare in the last two.
- Frame pacing in races at the default quality, `--fpslog` sessions
  (2026-11-29): 3.5 late frames in 1000 with the fixed lead (538 s, mostly
  90 Hz), 3.0 once the eyes waited for the previous composite (239 s, mostly
  100 Hz; the late ones now missed by 0.1 to 0.9 ms instead of 6 to 7), and 0.2
  with the adaptive lead as well (8 in 431 s, with minutes at a time without
  one). The player noticed no lurch in that last session.

- The installer app (2026-12-27, Apple M1 Max, Xcode 27.3):
  - `Make-VisionOS-App.command` without arguments builds and opens it, and with the
    Command Line Tools in Xcode's place goes on to its Terminal questions.
  - A whole build with Retro Rewind and *Install on the headset* off, from Dawn to the
    signed app, on an extracted disc and an existing translation. It was the first since Xcode
    went from the visionOS 27.2 SDK to 27.3, which stopped it until `Build-VisionOS.sh`
    handled that; the 1,002 files counted from the Xcode project were the 1,002 compiled, and
    the app kept its team and bundle identifier.
  - A Mac without tools, team or headset, the downloads, the wait for the headset, failures
    and Cancel, with a stand-in script playing them.
  - *Build and install* on a Vision Pro that already had the disc: the app was built,
    installed and launched, in 1 min 42 s.
  - Not run from the app yet: the disc copy and Sign again on a real headset, extracting a
    disc and translating, and its buttons that install the build tools and the visionOS
    platform.

Not done: comfort tuning of the projection quad depth, the gesture thresholds,
`render_scale`. Things to expect to tune first on hardware: the constant depth the
projection quads are drawn at (3 m in `xr_visionos_compositor.mm`, which sets
how the compositor reprojects late frames), the gesture thresholds in
`xr_visionos_input.mm`, and the default `render_scale` (1.0; the M2 is far
stronger than the Quest's XR2 but drives two 1920 x 1824 eyes at 90 Hz).

## Known gaps and next steps

- Bare-hand driving is untuned on this headset: the grasp thresholds
  (`kGraspOpenRadians`, `kGraspClosedRadians` in `openxr_hand_tracking.h`) and
  the flick speeds were set on a Quest 3; ARKit's skeleton may want different
  ones. Manual drift has no gesture. With the option off, racing needs a
  Bluetooth controller.
- Foveated rendering (`[vr] foveation`, on by default since 2026-11-29) covers
  the immersive race's eyes only: in a foveated space the immersive window and the
  virtual screen are drawn uniform at the drawables' full size, whatever
  `render_scale`. The render quality has a floor somewhere between render
  scale 0.25 and 1.0, not measured, and before visionOS 26 the scale does
  nothing for foveated eyes. Without VR interpolation an eye is drawn through
  the newest map at the time, a frame or two behind the gaze. GX fog range
  adjustment reads the fragment's physical position under a map
  (OPENXR.md, "Foveated rendering").
- The provider composites projection layers as quads at a fixed depth, so the
  compositor's late reprojection is planar. Writing the game's real depth
  would need Aurora to export its depth buffers through the same IOSurface
  bridge.
- Opening the space needs visionOS's consent: with the player in another app
  when a race begins, it can be refused, and the race then plays in the window
  with Enter immersive offered.
- One freeze after the Crown closed the space at the start of a race was seen
  once (frame-first pacing) and not again in 38 later round trips. The stall
  detector below reports where the threads wait if it recurs.
- A frame that finishes after visionOS's rendering deadline is shown a
  refresh late, the previous image reprojected for the head alone, so the whole
  view lurches and head tracking does not. With the adaptive lead and the
  composite gate (see "GPU deadlines") 0.2 frames in 1000 were late in races
  (2026-11-29, "Validation status"); a stall of more than half a period, such
  as a shader compile, still makes one. The headset images that take 9 to 10 ms
  of GPU instead of 5 run while the GPU is at its lowest performance state: in a
  30 s Metal System Trace of a race (`xctrace record --template 'Metal System
  Trace' --all-processes`, which reached the headset only through the Developer
  Strap with Xcode running) the GPU spent 52% of the time at Minimum, 40% at
  Medium and 7% at Maximum; the slowest 1% of images (10.45 ms on average) ran
  96% of their time at Minimum, the fastest 20% (3.19 ms) never. Every pass
  slowed alike (an eye's fragment work 2 to 4 ms, the copy into its surface 0.5
  to 3.5 ms), while visionOS's own processes (`wakeboardd`, `arkitd`) used 1 to
  2 ms of GPU inside those images, and the thermal state stayed nominal. visionOS
  picks the state from the load, about half the GPU at the default quality, and
  offers apps no control over it (its SDK has no Game Mode key either), so the
  adaptive lead absorbs it. The lead costs up to a period more pose prediction. Before these changes,
  waiting until the optimal input time left no margin at all: at render scale
  99% and `resolution_multiplier` 2 (100 Hz) 1 to 4 frames a second were late,
  and only a lower resolution helped.
  visionOS chooses the refresh rate (CompositorServices offers a frame repeat
  count and a render quality, no rate); at 100 Hz a frame has 10 ms instead of
  11.1 and a 60 Hz game fits worse (2-2-1 refreshes per frame without
  interpolation).
- VR interpolation leaves small steps of its own. On a 90 Hz display a 60 Hz
  game gives scene playback at most 2.8 ms of room for a late seal (1.7 ms at
  100 Hz). With the geometry cache on, game frames were sealed within 2.5 ms
  of each other in a second on average, about 12.5 ms before their boundary,
  and the scene stepped by 9.8 to 10.2 ms at 100 Hz; before it, steps of 8.3 and
  11.7 ms alternated in many seconds. Earlier, in a lap every 4 to 5 s one
  image found the next game frame not yet sealed and showed the newest held,
  2.8 ms short (once 8.5 ms). Stalls of about
  10 ms in the pacing thread (`xrBeginFrame` up to 20 ms) or the frame worker
  (pickup up to 10 ms) come and go between runs; scene playback rides them out
  unless the late image sees a new seal. The game, GX, pacing and frame-worker
  threads run in the default QoS class: raising all four to user-interactive made
  those stalls four to six times as frequent (pickup over 5 ms in 22 of 109 s,
  against 1 of 79 s), so it was taken out; the GX thread and the game thread
  busy-wait for their last moments, which may be what then crowded the others.
- The window shows the game's 854x480 image (the SDL window size), scaled.
- One game run per app launch.
- No launcher-side disc extraction: the disc is extracted on a computer and
  copied over.
- The launcher has the Quest's General pages but not its Patches page (mods
  from GameBanana) or its Online pages (Rooms, Leaderboard, Friends), nor the
  Wheel Wizard team's status in the sidebar.
