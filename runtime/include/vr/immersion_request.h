// SPDX-License-Identifier: GPL-3.0-or-later

#pragma once

#include <cstdint>

namespace mkw::vr {

// Whether a headset that shows menus elsewhere (the Apple Vision Pro's game
// window) should have its immersive space open, from MkwVRPolicyImmersiveWanted
// sampled over time. Wanted opens at once. A race past its course preview leaves
// its scene only when it is over (results and the pause menu are drawn over the
// race scene and count as the race), so its end lets go at once: the menus, the
// next course's preview and the online vote get the window back without a wait.
// Each race restarts its scene once early in its course preview, which drops it
// for two or three frames; a preview shown immersively ([vr] flat_race_intro off)
// is therefore held kImmersionReleaseNanos past the wish, which outlasts that.
// Free of OpenXR and of the clock, for tests/vr_policy_tests.cpp.
inline constexpr int64_t kImmersionReleaseNanos = 500'000'000;

class ImmersionRequest {
public:
    // `past_intro`, read while `wanted`: the race is past its course preview
    // (MkwVRPolicySnapshot::race_intro_pending is false).
    bool Update(bool wanted, bool past_intro, int64_t now_ns) noexcept {
        if (wanted) {
            m_open = true;
            m_past_intro = past_intro;
            m_last_wanted_ns = now_ns;
        } else if (m_open && (m_past_intro || now_ns - m_last_wanted_ns >= kImmersionReleaseNanos)) {
            m_open = false;
        }
        return m_open;
    }

    void Reset() noexcept { *this = {}; }

private:
    bool m_open = false;
    bool m_past_intro = false;
    int64_t m_last_wanted_ns = 0;
};

} // namespace mkw::vr
