// SPDX-License-Identifier: GPL-3.0-or-later

#pragma once

// The bridge between the visionOS SwiftUI app (visionos/) and the game runtime.
//
// The runtime is a framework on this platform (WiiCompiledGame or
// RetroRewindGame, cmake/PublicProducts.cmake), which the app loads at Play and
// drives through these C functions. main() belongs to SwiftUI: the game runs on
// a thread of its own. It starts in the app's game window, which hosts the flat
// image (mkw_visionos_display_layer); the OpenXR session waits for an immersive
// space, whose CompositorLayer hands over its layer renderer.
//
// Every function is safe to call from the main thread.

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Where the runtime keeps and looks for things. `data_dir` is the parent of the
// WiiCompiled folder (Config.toml, DATA, NAND, Logs): the app's Documents
// directory, which file sharing exposes. `resources_dir` holds the bundled
// wii_bootstrap/, dsp_coef.bin and initial_pipeline_cache.db: the bundle's
// resource path. Call before mkw_visionos_start_game.
void mkw_visionos_set_directories(const char* data_dir, const char* resources_dir);

// The cp_layer_renderer_t of the immersive space's CompositorLayer, retained by
// the provider. Set it before starting the game; setting NULL detaches it.
void mkw_visionos_set_layer_renderer(void* layer_renderer);

// A spatial event of the immersive space (the CompositorLayer's onSpatialEvent):
// visionOS's look-and-pinch selection, which the provider turns into the
// game's pointer and select. `phase`: 0 active, 1 ended, 2 cancelled;
// `chirality`: 0 unknown, 1 left, 2 right; the ray (when `has_ray`) is the
// event's selectionRay and the pose (when `has_pose`) its inputDevicePose's
// position, both in the space's coordinates.
void mkw_visionos_spatial_event(uint64_t event_id, int phase, int chirality, bool has_ray, float origin_x,
                                float origin_y, float origin_z, float direction_x, float direction_y,
                                float direction_z, bool has_pose, float pose_x, float pose_y, float pose_z);

// True once the layer renderer was invalidated: an immersive space was
// dismissed. False while none was ever opened.
bool mkw_visionos_layer_invalidated(void);

// The CAMetalLayer (as a void*) Aurora presents the flat image to: menus and
// Flat Screen races. The app's game window hosts it. Its drawable size is the
// game's, so the window scales it.
void* mkw_visionos_display_layer(void);

// Whether the game window hosting the display layer is on screen. Aurora only
// presents to it while it is, since a layer nothing shows would keep its
// drawables.
void mkw_visionos_set_window_visible(bool visible);

// A scene of the app (the game window, the launcher or the immersive space) is
// active in front of the player. SDL stops the game's frames when the app resigns
// active and does not always see it come back; this restores them.
void mkw_visionos_scene_active(void);

// A pinch on the game window: `phase` 0 began, 1 moved, 2 ended, 3 cancelled;
// (u, v) where it is on the displayed image, 0..1 from its top left. It aims
// the game's Wii Remote pointer there, and the pinch ending presses A, as the
// headset's look-and-pinch does; it also clicks the settings bar.
void mkw_visionos_window_pointer(int phase, float u, float v);

// Shows or hides the in-game settings bar (the desktop's F10).
void mkw_visionos_toggle_settings(void);

// What the game wants of the immersive space, polled by the app (main thread).
// Bit 0: the space should be open: a race shown immersively (Immersive or
// Immersive window, not Flat Screen) that a player on this console takes part in,
// past its course preview, and no longer once it is over (vr/immersion_request.h).
// Bit 1: the headset presents the game (the session runs). `race_serial`
// (optional) counts race scenes entered, so the app can tell a new race from the
// one whose space the player closed.
uint32_t mkw_visionos_presentation_state(uint32_t* race_serial);

// Seats the player again where they are now (OpenXRRequestRecenter): the Digital
// Crown's long press, and the app once a new space's tracking has settled.
void mkw_visionos_recenter(void);

// Starts the runtime on the game thread. False when it is already running or
// the thread could not be created (see mkw_visionos_last_error).
bool mkw_visionos_start_game(void);

bool mkw_visionos_game_running(void);

// The runtime's exit code once it returned; 0 before.
int mkw_visionos_exit_code(void);

// The [vr] real_arms preference ("Show my real arms" in the settings panel): whether
// the immersive space shows the wearer's own arms (upperLimbVisibility). Read from
// the loaded config, so valid once the framework is loaded; the app polls it to
// follow the panel live.
bool mkw_visionos_real_arms(void);

// The [vr] foveation preference, read here as off or on (any level): whether the
// immersive space's layer is foveated, so that CompositorServices hands out rasterization
// rate maps with its drawables. The app reads it when a space opens (each race).
bool mkw_visionos_foveation(void);

// The [vr] render_scale, which the app reads when it configures a foveated
// space's layer: above 1 it allocates the layer for a render quality above the
// system's default (visionos/App/ImmersiveGameView.swift).
float mkw_visionos_render_scale(void);

// The system's default render quality (visionOS 26 and later), from the layer
// capabilities of a foveated space: the render scale multiplies it into the
// layer's render quality (xr_visionos_set_render_scale).
void mkw_visionos_set_default_render_quality(float quality);

// Asks the runtime to quit the way closing its window would. Returns once the
// request is posted, not once the game stopped.
void mkw_visionos_request_quit(void);

// Blocks until the game thread returned, or `timeout_ms` elapsed (false).
bool mkw_visionos_wait_for_exit(uint32_t timeout_ms);

// The game folder under data_dir (mkw_visionos_set_directories), Config.toml
// inside it and the extracted disc folder (DATA) the first config names.
// Pointers into static storage, valid until the next call of the same function.
const char* mkw_visionos_game_directory(void);
const char* mkw_visionos_config_path(void);
const char* mkw_visionos_disc_directory(void);

// Creates the game folder and, when there is none, a first Config.toml with VR
// on and dvd_root pointing at the disc folder. False with the error recorded.
bool mkw_visionos_prepare_game_directory(void);

// Whether DATA holds an extracted disc the runtime's DVD layer accepts: a
// files/ folder and sys/fst.bin (see android/.../GameStorage.kt).
bool mkw_visionos_disc_present(void);

// The last error any of these functions recorded, or "".
const char* mkw_visionos_last_error(void);

#ifdef __cplusplus
}
#endif
