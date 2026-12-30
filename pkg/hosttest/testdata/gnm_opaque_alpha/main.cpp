// SPDX-License-Identifier: GPL-2.0-or-later
#include "ps4_gnm_opaque_alpha.h"

#include <stdio.h>
#include <string.h>

static std::string Msl(const std::string& body) {
    return "struct main0_out\n{\n    float4 frag_color0 [[color(0)]];\n    float4 frag_color1 [[color(1)]];\n};\n\n"
           "fragment main0_out main0(main0_in in [[stage_in]])\n{\n    main0_out out = {};\n" +
           body + "    return out;\n}\n";
}

int main(int argc, char** argv) {
    const std::string rgb0 = "    out.frag_color0.x = _1;\n    out.frag_color0.y = _2;\n    out.frag_color0.z = _3;\n";
    const std::string one0 = rgb0 + "    out.frag_color0.w = 1.0;\n";
    const struct {
        const char* name;
        std::string msl;
        uint32_t want;
    } cases[] = {
        {"one", Msl(one0), 1},
        {"second-target", Msl(rgb0 + "    out.frag_color0.w = _4;\n    out.frag_color1.w = 1.0;\n"), 2},
        {"variable", Msl(rgb0 + "    out.frag_color0.w = _4;\n"), 0},
        {"expression", Msl(rgb0 + "    out.frag_color0.w = 1.0 - _4;\n"), 0},
        {"no-alpha", Msl(rgb0), 0},
        {"branch", Msl("    if (_9)\n    {\n        out.frag_color0.w = 1.0;\n    }\n"), 0},
        {"changed-in-branch", Msl(one0 + "    if (_9)\n    {\n        out.frag_color0.w = 0.5;\n    }\n"), 0},
        {"early-exit", Msl("    if (_9)\n    {\n        return out;\n    }\n" + one0), 0},
        {"whole-vector", Msl("    out.frag_color0 = float4(_1, _2, _3, 1.0);\n"), 0},
        {"no-target", "vertex main0_out main0()\n{\n    return out;\n}\n", 0},
    };
    for (const auto& c : cases) {
        if (argc < 2 || strcmp(argv[1], c.name) != 0) continue;
        const uint32_t got = ps4gnm::OpaqueAlphaTargets(c.msl);
        if (got == c.want) {
            printf("PASS %s\n", c.name);
            return 0;
        }
        fprintf(stderr, "%s: got %#x, want %#x\n", c.name, got, c.want);
        return 1;
    }
    fprintf(stderr, "unknown case\n");
    return 2;
}
