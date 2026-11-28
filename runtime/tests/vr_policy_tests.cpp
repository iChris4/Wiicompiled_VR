// SPDX-License-Identifier: GPL-3.0-or-later
#include "vr/immersion_request.h"
#include "vr/mkw_vr_policy.h"

#include <cstring>
#include <iostream>

using namespace mkw::vr;

int main() {
    int failures = 0;
    const auto check = [&](bool condition, const char* message) {
        if (!condition) {
            std::cerr << message << '\n';
            ++failures;
        }
    };
    MkwVRPolicyReset();
    MkwVRPolicyConfig config{};
    config.enabled = true;
    MkwVRPolicyConfigure(config);
    MkwVRPolicySetSessionActive(true);
    MkwVRPolicySetAvailableBindings(kMkwVRRequiredImmersiveBindings);
    MkwVRSceneObservation scene{VRSceneMode::Race, 1, 10};
    MkwVRCameraObservation camera{};
    camera.view_from_world = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0};
    camera.guest_camera_address = 0x81000000;
    camera.guest_frame_index = 10;
    camera.valid = true;
    MkwVRPolicyPublishScene(scene);
    MkwVRPolicyPublishRaceCamera(camera);
    uint64_t previous_tag = 0;
    for (uint32_t players : {1u, 2u, 3u, 4u, 2u, 1u}) {
        scene.local_player_count = players;
        MkwVRPolicyPublishScene(scene);
        const auto snapshot = MkwVRPolicyGetSnapshot();
        check(snapshot.presentation == VRPresentationMode::ImmersiveRace, "1-4 players should be immersive");
        check(snapshot.content_tag != previous_tag, "layout changes must invalidate retained packets");
        previous_tag = snapshot.content_tag;
        MkwVRPolicyPublishScene(scene);
        MkwVRPolicyPublishRaceCamera(camera);
        check(MkwVRPolicyGetSnapshot().content_tag == previous_tag, "steady frames must keep the same tag");
    }
    camera.guest_frame_index = 11;
    MkwVRPolicyPublishRaceCamera(camera);
    check(MkwVRPolicyGetSnapshot().presentation == VRPresentationMode::ImmersiveRace,
          "adjacent camera publication is coherent");
    camera.guest_frame_index = 12;
    MkwVRPolicyPublishRaceCamera(camera);
    check(MkwVRPolicyGetSnapshot().presentation == VRPresentationMode::VirtualScreen, "stale camera fails safe");
    camera.guest_frame_index = 10;
    MkwVRPolicyPublishRaceCamera(camera);
    for (uint32_t players : {0u, 5u, UINT32_MAX}) {
        scene.local_player_count = players;
        MkwVRPolicyPublishScene(scene);
        check(MkwVRPolicyGetSnapshot().presentation == VRPresentationMode::VirtualScreen, "invalid counts fail safe");
    }
    scene.local_player_count = 4;
    MkwVRPolicyPublishScene(scene);
    const uint32_t nan_bits = 0x7fc00000;
    std::memcpy(&camera.view_from_world[0], &nan_bits, sizeof(nan_bits));
    MkwVRPolicyPublishRaceCamera(camera);
    check(MkwVRPolicyGetSnapshot().presentation == VRPresentationMode::VirtualScreen, "NaN camera fails under fast math");
    camera.view_from_world[0] = 1;
    MkwVRPolicyPublishRaceCamera(camera);
    MkwVRPolicySetAvailableBindings(MkwVRBindingRaceCamera);
    check(MkwVRPolicyGetSnapshot().presentation == VRPresentationMode::VirtualScreen, "partial hooks fail safe");
    MkwVRPolicySetAvailableBindings(kMkwVRRequiredImmersiveBindings);
    scene.mode = VRSceneMode::FrontEnd;
    MkwVRPolicyPublishScene(scene);
    check(MkwVRPolicyGetSnapshot().presentation == VRPresentationMode::VirtualScreen, "menus use virtual screen");
    scene.mode = VRSceneMode::Race;
    MkwVRPolicyPublishScene(scene);
    check(MkwVRPolicyGetSnapshot().presentation == VRPresentationMode::VirtualScreen, "race entry needs fresh camera");
    MkwVRPolicyPublishRaceCamera(camera);
    check(MkwVRPolicyGetSnapshot().presentation == VRPresentationMode::ImmersiveRace, "race resumes with fresh camera");
    {
        const uint64_t immersive_tag = MkwVRPolicyGetSnapshot().content_tag;
        MkwVRPolicySetFirstPersonEngaged(true);
        MkwVRPolicySetImmersiveRaces(false);
        const auto flat = MkwVRPolicyGetSnapshot();
        check(flat.presentation == VRPresentationMode::VirtualScreen, "Flat Screen mode keeps races on the screen");
        check(flat.content_tag != immersive_tag, "Flat Screen mode must invalidate immersive packets");
        check(!flat.first_person_engaged, "Flat Screen mode never engages first person");
        check(MkwVRPolicyRouteDraw(VRDrawClass::PerspectiveWorld, flat) == VRDrawRoute::VirtualScreen,
              "Flat Screen mode routes the race world to the screen");
        MkwVRPolicySetFirstPersonEngaged(false);
        MkwVRPolicySetImmersiveRaces(true);
        const auto resumed = MkwVRPolicyGetSnapshot();
        check(resumed.presentation == VRPresentationMode::ImmersiveRace, "leaving Flat Screen mode resumes the race");
        check(resumed.content_tag != flat.content_tag, "leaving Flat Screen mode must invalidate screen packets");
    }
    {
        // [vr] flat_race_intro: the intro stays on the screen until the countdown.
        const auto before = MkwVRPolicyGetSnapshot();
        check(before.race_intro_pending, "a race starts in its intro");
        check(before.presentation == VRPresentationMode::ImmersiveRace,
              "without flat_race_intro the intro is immersive");
        MkwVRPolicySetRaceIntroOnScreen(true);
        const auto intro = MkwVRPolicyGetSnapshot();
        check(intro.presentation == VRPresentationMode::VirtualScreen, "flat_race_intro keeps the intro on the screen");
        check(intro.content_tag != before.content_tag, "flat_race_intro must invalidate immersive packets");
        check(MkwVRPolicyRouteDraw(VRDrawClass::PerspectiveWorld, intro) == VRDrawRoute::VirtualScreen,
              "flat_race_intro routes the intro's world to the screen");
        MkwVRPolicyPublishScene(scene);
        MkwVRPolicyPublishRaceCamera(camera);
        check(MkwVRPolicyGetSnapshot().content_tag == intro.content_tag, "steady intro frames keep the same tag");
        MkwVRPolicySetRaceIntroPending(false);
        const auto countdown = MkwVRPolicyGetSnapshot();
        check(countdown.presentation == VRPresentationMode::ImmersiveRace, "the race turns immersive at the countdown");
        check(countdown.content_tag != intro.content_tag, "the countdown must invalidate screen packets");
        MkwVRPolicySetRaceIntroPending(false);
        check(MkwVRPolicyGetSnapshot().content_tag == countdown.content_tag, "a repeated intro end changes nothing");
        MkwVRPolicySetImmersiveRaces(false);
        check(MkwVRPolicyGetSnapshot().presentation == VRPresentationMode::VirtualScreen,
              "Flat Screen mode still keeps the race on the screen after the intro");
        MkwVRPolicySetImmersiveRaces(true);
        MkwVRPolicySetRaceIntroPending(true);
        check(MkwVRPolicyGetSnapshot().presentation == VRPresentationMode::VirtualScreen,
              "the next race's intro is on the screen again");
        MkwVRPolicySetRaceIntroOnScreen(false);
        const auto live = MkwVRPolicyGetSnapshot();
        check(live.presentation == VRPresentationMode::ImmersiveRace, "turning flat_race_intro off mid-intro is live");
        MkwVRPolicySetRaceIntroPending(false);
        check(MkwVRPolicyGetSnapshot().content_tag == live.content_tag,
              "without flat_race_intro the countdown changes nothing");
    }
    check(MkwVRPolicySessionActive(), "the running session reads as active");
    MkwVRPolicySetSessionActive(false);
    check(MkwVRPolicyGetSnapshot().presentation == VRPresentationMode::Desktop, "inactive session uses desktop");
    // First person (mkw_vr_first_person.cpp) reads this to leave the flat image alone.
    check(!MkwVRPolicySessionActive(), "a stopped session reads as inactive");
    // The Vision Pro's immersive space: wanted for a race a local player takes part in,
    // shown immersively, whether or not a session runs.
    {
        MkwVRPolicySnapshot wanted{};
        wanted.config.enabled = true;
        wanted.config.immersive_races = true;
        wanted.scene.mode = VRSceneMode::Race;
        wanted.scene.local_player_count = 1;
        wanted.scene.local_human = true;
        wanted.config.race_intro_on_screen = true;
        wanted.race_intro_pending = false;
        check(MkwVRPolicyImmersiveWanted(wanted), "a local player's race wants the space");
        auto intro = wanted;
        intro.race_intro_pending = true;
        check(!MkwVRPolicyImmersiveWanted(intro), "its course preview stays in the window");
        intro.config.race_intro_on_screen = false;
        check(MkwVRPolicyImmersiveWanted(intro), "unless flat_race_intro is off");
        auto demo = wanted;
        demo.scene.local_human = false;
        check(!MkwVRPolicyImmersiveWanted(demo), "the demo race does not");
        auto flat = wanted;
        flat.config.immersive_races = false;
        check(!MkwVRPolicyImmersiveWanted(flat), "Flat Screen races stay in the window");
        auto menus = wanted;
        menus.scene.mode = VRSceneMode::Other;
        check(!MkwVRPolicyImmersiveWanted(menus), "menus stay in the window");
        auto entering = wanted;
        entering.scene.local_player_count = 0;
        check(!MkwVRPolicyImmersiveWanted(entering), "a race scene before its screens is not yet one");
        auto off = wanted;
        off.config.enabled = false;
        check(!MkwVRPolicyImmersiveWanted(off), "VR off wants nothing");
        const uint32_t before = MkwVRPolicyGetSnapshot().race_serial;
        MkwVRPolicyNoteRaceEntered();
        check(MkwVRPolicyGetSnapshot().race_serial == before + 1, "each race scene entered is counted");
    }
    // Its release: at once when a race is over, after a grace inside a course preview
    // shown immersively, whose scene restarts once.
    {
        using mkw::vr::ImmersionRequest;
        using mkw::vr::kImmersionReleaseNanos;
        ImmersionRequest request;
        check(!request.Update(false, false, 0), "nothing wanted, nothing open");
        check(request.Update(true, true, 1'000'000), "a race opens the space at once");
        check(!request.Update(false, false, 1'000'001), "the race over gives the window back at once");
        const int64_t intro = 2'000'000'000;
        check(request.Update(true, false, intro), "a course preview shown immersively opens it too");
        check(request.Update(false, false, intro + 33'000'000), "the preview's scene restart keeps it");
        check(request.Update(true, false, intro + 50'000'000), "the race back keeps it");
        check(request.Update(true, true, intro + 2'000'000'000), "the countdown keeps it");
        check(!request.Update(false, false, intro + 2'000'000'001), "and its race over gives the window back at once");
        const int64_t left = intro + 4'000'000'000;
        check(request.Update(true, false, left), "another immersive preview");
        check(request.Update(false, false, left + kImmersionReleaseNanos - 1'000'000),
              "left during its preview: held through the grace");
        check(!request.Update(false, false, left + kImmersionReleaseNanos), "then let go");
    }
    return failures == 0 ? 0 : 1;
}
