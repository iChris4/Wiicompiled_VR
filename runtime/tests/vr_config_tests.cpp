// SPDX-License-Identifier: GPL-3.0-or-later
#include "runtime_config.h"
#include <cstdlib>
#include <sstream>
#include <string>
#include <string_view>

static void Require(bool condition) {
    if (!condition) std::abort();
}

static RuntimeUserConfig Parse(const std::string& text) {
    std::istringstream input(text);
    return RuntimeConfigFile::ParseConfig(input);
}

int main() {
    for (std::string_view hand : {"left", "right", "off"}) {
        Require(Parse("[vr]\ncockpit_item_hand = \"" + std::string(hand) + "\"\n")
                    .vrCockpitItemHand == std::string(hand));
    }
    Require(std::string_view(RuntimeConfigFile::kVrCockpitItemHandDefault) == "right");
    Require(!Parse("[vr]\n").vrCockpitItemHand.has_value());
    Require(!Parse("[vr]\ncockpit_item_hand = 1\n").vrCockpitItemHand.has_value());
    Require(RuntimeConfigFile::kVrCockpitItemThrowDefault);
    Require(Parse("[vr]\ncockpit_item_throw = false\n").vrCockpitItemThrow == false);
    Require(Parse("[vr]\ncockpit_item_throw = true\n").vrCockpitItemThrow == true);
    Require(!Parse("[vr]\n").vrCockpitItemThrow.has_value());
    // [vr] placeholder_steering_wheel: the separate VR wheel or handlebar is opt-in.
    Require(!RuntimeConfigFile::kVrPlaceholderSteeringWheelDefault);
    Require(Parse("[vr]\nplaceholder_steering_wheel = true\n").vrPlaceholderSteeringWheel == true);
    Require(Parse("[vr]\nplaceholder_steering_wheel = false\n").vrPlaceholderSteeringWheel == false);
    Require(!Parse("[vr]\n").vrPlaceholderSteeringWheel.has_value());
    // [vr] foveation: the Quest's foveated rendering level, index-matched to
    // aurora_set_stereo_foveation.
    for (std::string_view level : RuntimeConfigFile::kVrFoveationLevels) {
        Require(Parse("[vr]\nfoveation = \"" + std::string(level) + "\"\n").vrFoveation == std::string(level));
    }
    Require(!Parse("[vr]\nfoveation = \"ultra\"\n").vrFoveation.has_value());
    Require(!Parse("[vr]\nfoveation = 2\n").vrFoveation.has_value());
    Require(!Parse("[vr]\n").vrFoveation.has_value());
    // Off on the PC and the Quest since the Quest's defaults became its tester's settings
    // (2026-10-22); on, at any level, on the Vision Pro.
#if defined(MKW_PLATFORM_VISIONOS)
    Require(std::string_view(RuntimeConfigFile::kVrFoveationDefault) == "medium");
#else
    Require(std::string_view(RuntimeConfigFile::kVrFoveationDefault) == "off");
#endif
    Require(RuntimeConfigFile::VrFoveationLevelIndex("off") == 0);
    Require(RuntimeConfigFile::VrFoveationLevelIndex("low") == 1);
    Require(RuntimeConfigFile::VrFoveationLevelIndex("medium") == 2);
    Require(RuntimeConfigFile::VrFoveationLevelIndex("high") == 3);
    Require(RuntimeConfigFile::VrFoveationLevelIndex("ultra") == 0);

    // [vr] hand_tracking: the cockpit hands follow the headset's hand tracking.
    Require(Parse("[vr]\nhand_tracking = true\n").vrHandTracking == true);
    Require(Parse("[vr]\nhand_tracking = false\n").vrHandTracking == false);
    Require(!Parse("[vr]\n").vrHandTracking.has_value());
    Require(!Parse("[vr]\nhand_tracking = 1\n").vrHandTracking.has_value());
#if defined(__ANDROID__)
    Require(RuntimeConfigFile::kVrHandTrackingDefault);
#else
    Require(!RuntimeConfigFile::kVrHandTrackingDefault);
#endif

    // An absent [vr] frame_interpolation_fps reads as Auto on the desktop and the Quest 3, and
    // Off on the Quest 1 and 2, whose render scale also starts lower.
#if defined(__ANDROID__)
    Require(RuntimeConfigFile::VrFrameInterpolationFpsDefault() == (RuntimeConfigFile::IsEarlierQuest() ? 0u : 1u));
    Require(RuntimeConfigFile::VrRenderScaleDefault() == (RuntimeConfigFile::IsEarlierQuest() ? 0.8f : 1.0f));
#else
    Require(RuntimeConfigFile::VrFrameInterpolationFpsDefault() == 1);
    Require(RuntimeConfigFile::VrRenderScaleDefault() == 1.0f);
#endif

    // [vr] object_culling: false draws what the game camera culls. The PC
    // defaults to that; the Quest keeps the game's culling.
    Require(Parse("[vr]\nobject_culling = true\n").vrObjectCulling == true);
    Require(Parse("[vr]\nobject_culling = false\n").vrObjectCulling == false);
    Require(!Parse("[vr]\n").vrObjectCulling.has_value());
    Require(!Parse("[vr]\nobject_culling = 0\n").vrObjectCulling.has_value());
#if defined(__ANDROID__)
    Require(RuntimeConfigFile::kVrObjectCullingDefault);
    Require(std::string_view(MKW_VR_OBJECT_CULLING_DEFAULT_TOML) == "true");
#else
    Require(!RuntimeConfigFile::kVrObjectCullingDefault);
    Require(std::string_view(MKW_VR_OBJECT_CULLING_DEFAULT_TOML) == "false");
#endif

    // [vr] immersive_window and flat_screen: one race view in two keys, Flat
    // Screen mode winning, so a file that predates the window reads as before.
    using RuntimeConfigFile::VrRaceView;
    using RuntimeConfigFile::VrRaceViewOf;
    Require(Parse("[vr]\nimmersive_window = true\n").vrImmersiveWindow == true);
    Require(!Parse("[vr]\n").vrImmersiveWindow.has_value());
    Require(VrRaceViewOf(Parse("[vr]\n")) == VrRaceView::Immersive);
    Require(VrRaceViewOf(Parse("[vr]\nflat_screen = false\n")) == VrRaceView::Immersive);
    Require(VrRaceViewOf(Parse("[vr]\nflat_screen = true\n")) == VrRaceView::FlatScreen);
    Require(VrRaceViewOf(Parse("[vr]\nimmersive_window = true\n")) == VrRaceView::ImmersiveWindow);
    Require(VrRaceViewOf(Parse("[vr]\nflat_screen = true\nimmersive_window = true\n")) == VrRaceView::FlatScreen);
    Require(VrRaceViewOf(Parse("[vr]\nflat_screen = false\nimmersive_window = false\n")) == VrRaceView::Immersive);

    // [vr] flat_race_intro: each race's intro on the menu screen until the
    // countdown, the default.
    Require(RuntimeConfigFile::kVrFlatRaceIntroDefault);
    Require(Parse("[vr]\nflat_race_intro = true\n").vrFlatRaceIntro == true);
    Require(Parse("[vr]\nflat_race_intro = false\n").vrFlatRaceIntro == false);
    Require(!Parse("[vr]\n").vrFlatRaceIntro.has_value());
    Require(!Parse("[vr]\nflat_race_intro = 1\n").vrFlatRaceIntro.has_value());
    Require(Parse("[vr]\n").vrFlatRaceIntro.value_or(RuntimeConfigFile::kVrFlatRaceIntroDefault));

    // [vr] body_ik and body_ik_hands_only: the player's own character in the
    // cockpit seat, or only its hands. The getters read the user's file, so
    // their fallback is checked the way they apply it.
    Require(RuntimeConfigFile::kVrBodyIkDefault);
    Require(!RuntimeConfigFile::kVrBodyIkHandsOnlyDefault);
    Require(Parse("[vr]\nbody_ik = true\n").vrBodyIk == true);
    Require(Parse("[vr]\nbody_ik = false\n").vrBodyIk == false);
    Require(!Parse("[vr]\n").vrBodyIk.has_value());
    Require(!Parse("[vr]\nbody_ik = 1\n").vrBodyIk.has_value());
    Require(Parse("[vr]\n").vrBodyIk.value_or(RuntimeConfigFile::kVrBodyIkDefault));
    Require(Parse("[vr]\nbody_ik_hands_only = true\n").vrBodyIkHandsOnly == true);
    Require(Parse("[vr]\nbody_ik_hands_only = false\n").vrBodyIkHandsOnly == false);
    Require(!Parse("[vr]\n").vrBodyIkHandsOnly.has_value());
    Require(!Parse("[vr]\nbody_ik_hands_only = \"yes\"\n").vrBodyIkHandsOnly.has_value());
    Require(!Parse("[vr]\n").vrBodyIkHandsOnly.value_or(RuntimeConfigFile::kVrBodyIkHandsOnlyDefault));

    // [vr] real_arms: the Vision Pro shows the wearer's own arms, and the
    // character body gives way to them. Only that headset can, so on the hosts
    // these tests build for the setting is never in effect and the character
    // body is body_ik alone.
    Require(RuntimeConfigFile::kVrRealArmsDefault);
    Require(Parse("[vr]\nreal_arms = true\n").vrRealArms == true);
    Require(Parse("[vr]\nreal_arms = false\n").vrRealArms == false);
    Require(!Parse("[vr]\n").vrRealArms.has_value());
    Require(!Parse("[vr]\nreal_arms = \"on\"\n").vrRealArms.has_value());
    Require(Parse("[vr]\n").vrRealArms.value_or(RuntimeConfigFile::kVrRealArmsDefault));
    Require(!RuntimeConfigFile::VrRealArmsShown());
    Require(RuntimeConfigFile::VrCharacterBody() == RuntimeConfigFile::VrBodyIk());

    // [vr] bullet_bill_camera: ride inside the bullet, or show the game's camera.
    Require(std::string_view(RuntimeConfigFile::kVrBulletBillCameraDefault) == "game");
    for (std::string_view camera : {"inside", "game"}) {
        Require(Parse("[vr]\nbullet_bill_camera = \"" + std::string(camera) + "\"\n").vrBulletBillCamera ==
                std::string(camera));
    }
    Require(!Parse("[vr]\n").vrBulletBillCamera.has_value());
    Require(!Parse("[vr]\nbullet_bill_camera = \"chase\"\n").vrBulletBillCamera.has_value());
    Require(!Parse("[vr]\nbullet_bill_camera = \"Game\"\n").vrBulletBillCamera.has_value());
    Require(!Parse("[vr]\nbullet_bill_camera = 1\n").vrBulletBillCamera.has_value());
    Require(Parse("[vr]\nbullet_bill_camera = \"chase\"\n")
                .vrBulletBillCamera.value_or(RuntimeConfigFile::kVrBulletBillCameraDefault) == "game");
    return 0;
}
