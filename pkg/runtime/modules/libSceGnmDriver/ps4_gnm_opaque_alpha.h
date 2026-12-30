// SPDX-License-Identifier: GPL-2.0-or-later
// PS4Recomp - color targets a pixel shader always writes with alpha 1.
//
// The console's color block does not read the old pixel when the source alpha of a
// "source alpha, one minus source alpha" blend is 1 (CB_COLOR_INFO.BLEND_OPT_DONT_RD_DST, automatic).
// Metal computes old * 0 instead, and that stays NaN where the old pixel is NaN. The Last Guardian
// draws its sky this way into a target it never clears.
#pragma once

#include <stdint.h>

#include <string>

namespace ps4gnm {

// Bit n: every pixel the shader does not discard gets alpha 1 in color target n. msl is the text
// SPIRV-Cross writes. Only stores at the top level of a function with one exit count: a store in a
// branch may be skipped. shortcut: an alpha that is 1 for some pixels only is not covered, such a
// target keeps its blending; covering it needs the blend equation in the shader.
inline uint32_t OpaqueAlphaTargets(const std::string& msl) {
    const std::string exit = "return out;";
    const size_t first = msl.find(exit);
    if (first == std::string::npos || msl.find(exit, first + 1) != std::string::npos) return 0;
    uint32_t targets = 0, other = 0;
    const std::string name = "out.frag_color";
    for (size_t at = 0; (at = msl.find(name, at)) != std::string::npos; at += name.size()) {
        const size_t digit = at + name.size();
        const uint32_t bit = 1u << ((msl[digit] - '0') & 7);
        const char part = msl[digit + 1] == '.' ? msl[digit + 2] : 0;
        if (part == 'x' || part == 'y' || part == 'z') {
            if (msl.compare(digit + 3, 3, " = ") != 0) other |= bit;
        } else if (part == 'w' && at >= 5 && msl.compare(at - 5, 5, "\n    ") == 0 &&
                   msl.compare(digit + 3, 8, " = 1.0;\n") == 0) {
            targets |= bit;
        } else {
            other |= bit;
        }
    }
    return targets & ~other;
}

} // namespace ps4gnm
