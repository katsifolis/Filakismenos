// SPDX-License-Identifier: GPL-2.0-or-later
// Link in place of ps4_gnm_metal.o to inspect the packet walkers' private register files.
#include "ps4_gnm_metal.mm"

#include <sys/mman.h>

int main() {
    g_gnm_stats = 0;
    const uint32_t next[] = {
        0xffff1000, 0xc0017600, 0x4c, 1, 0xc0016900, 0x10, 0, 0xc0027600, 0x4e, 2, 3,
    };
    const uint32_t read[] = {0xc0017600, 0x4c, 1, 0xc0012d00, 3, 0, 0xc0017600, 0x4f, 4};
    const uint32_t clear[] = {0xc0001200, 0};
    // A vertex program at 0x1000 of a small guest memory, where the packets below look for it.
    alignas(256) static uint8_t memory[0x2000];
    static GuestContext guest;
    guest.mem_base = memory;
    guest.mem_size = sizeof(memory);
    const auto program = [&](std::vector<uint32_t> code) {
        code.resize(16, 0xbf810000);
        memcpy(memory + 0x1000, code.data(), 64);
    };
    const auto Overwritten = [&](const uint32_t* p, uint32_t left, uint32_t bv, uint32_t si, uint32_t rsrc2) {
        const uint32_t pgm[4] = {0x1000 >> 8, 0, 0, rsrc2};
        return IndirectOffsetsOverwritten(&guest, p, left, bv, si, pgm);
    };
    program({0x7e000203}); // v_mov_b32 v0, s3
    if (Overwritten(clear, 2, 0x4c, 0x4f, 0) ||
        !Overwritten(next, 11, 0x4c, 0x4f, 0) || !Overwritten(next, 4, 0x4c, 0, 0) ||
        Overwritten(next, 10, 0x4c, 0x4f, 0) || Overwritten(next, 11, 0x4d, 0x4f, 0) ||
        Overwritten(read, 9, 0x4c, 0x4f, 4 << 1)) {
        fprintf(stderr, "FAIL: indirect user register lifetime\n");
        return 1;
    }
    // Offsets in user SGPRs 14 and 15 (0x5a, 0x5b), as The Last Guardian draws.
    program({0x7e00020e, 0x7e02020f}); // v_mov_b32 v0, s14; v_mov_b32 v1, s15
    constexpr uint32_t kLoads14 = 14 << 1, kLoads15 = 15 << 1, kLoads16 = 16 << 1;
    struct Life {
        const char* what;
        bool overwritten;
        uint32_t rsrc2;
        std::vector<uint32_t> packets;
    };
    const std::vector<uint32_t> indirect = {0xc0032500, 0x40, 0x5a, 0x5b, 0};
    const auto then = [&](std::vector<uint32_t> packets) {
        packets.insert(packets.end(), indirect.begin(), indirect.end());
        return packets;
    };
    const Life lives[] = {
        {"next indirect draw", true, kLoads16, then({0xc0004200, 0, 0xc0017600, 0x4c, 1})},
        {"non-indexed indirect draw", true, kLoads16, {0xc0032400, 0x40, 0x5a, 0x5b, 0}},
        {"indirect draw with swapped registers", true, kLoads16, {0xc0032500, 0x40, 0x5b, 0x5a, 0}},
        {"indirect draw replacing one, reading the other", false, kLoads16, {0xc0032500, 0x40, 0x5a, 0, 0}},
        {"predicated indirect draw", false, kLoads16, {0xc0032501, 0x40, 0x5a, 0x5b, 0}},
        {"truncated indirect draw", false, kLoads16, {0xc0032500, 0x40, 0x5a, 0x5b}},
        {"direct draw loading 14 registers", true, kLoads14, then({0xc0033500, 9, 0, 9, 0})},
        {"direct draw loading register 14", false, kLoads15, then({0xc0033500, 9, 0, 9, 0})},
        {"direct draw loading both", false, kLoads16, then({0xc0012d00, 3, 0})},
        {"program loading fewer set in between", true, kLoads16, then({0xc0027600, 0x4a, 0, kLoads14, 0xc0012d00, 3, 0})},
        {"program loading more set in between", false, kLoads14, then({0xc0027600, 0x4a, 0, kLoads16, 0xc0012d00, 3, 0})},
        {"fence, wait and dispatch", true, kLoads16, then({0xc0044700, 0, 0, 0, 0, 0, 0xc0053c00, 0x13, 0, 0, 1, 1, 10,
                                                          0xc0031500, 1, 1, 1, 1})},
        {"nested command buffer", false, kLoads14, then({0xc0023f00, 0, 0, 0})},
        {"end of the buffer", false, kLoads14, {0xc0012d00, 3, 0}},
    };
    for (const Life& l : lives)
        if (Overwritten(l.packets.data(), (uint32_t)l.packets.size(), 0x5a, 0x5b, l.rsrc2) != l.overwritten) {
            fprintf(stderr, "FAIL: indirect user register lifetime: %s\n", l.what);
            return 1;
        }
    // A direct draw that loads both registers: whether its program replaces them before reading.
    struct Opening {
        const char* what;
        bool overwritten;
        std::vector<uint32_t> code;
    };
    constexpr uint32_t kLoad = 0xc0860d00; // s_load_dwordx4 s[12:15], s[12:13]
    const Opening openings[] = {
        // s_mov_b32 vcc_hi, lit; v_mov_b32 v1, 0; s_load_dwordx4 s[12:15], s[12:13]; s_waitcnt
        {"load over both through s[12:13]", true, {0xbeeb03ff, 8, 0x7e020280, 0xc0860d00, 0xbf8c0000}},
        {"16 dword buffer load over both", true, {0xc3065134}}, // s_buffer_load_dwordx16 s[12:27], s[80:83]
        {"load over one", false, {0xc0070d00}},                 // s_load_dword s14, s[12:13]
        {"load over one, then the end", true, {0xc0070d00, 0xbf810000}},
        {"scalar moves over both", true, {0xbe8e0380, 0xbe8f0380}},
        {"load through s[14:15]", false, {0xc0860f00}},
        {"buffer load through s[12:15]", false, {0xc2860d00}},
        {"load at offset s14", false, {0xc0860c0e}},
        {"load at a literal offset", true, {0xc0860cff, 0x100}},
        {"scalar move of s14", false, {0xbe80030e, 0xc0860d00}},
        {"vector move of s15", false, {0x7e00020f, 0xc0860d00}},
        {"literal that looks like a load", false, {0xbeeb03ff, 0xc0860d00}},
        {"unknown instruction first", false, {0xbe8020c0, 0xc0860d00}},
        {"end of the program first", true, {0xbf810000}},
        {"branch first", false, {0xbf840001, kLoad}},
        {"scalar add into both", true, {0x800e8081, 0x800f8081}},
        {"scalar add of s15", false, {0x8000810f, kLoad}},
        {"scalar compare of s14", false, {0xbf060e80, kLoad}},
        {"vector instructions may be skipped", false, {0xbf100200, 0x7e1c0500, 0x7e1e0501}}, // s_setvskip s0, s2
        {"scalar constants over both", true, {0xb00e0001, 0xb00f0001}},
        {"scalar add to s14 in place", false, {0xb78e0001, kLoad}},
        {"64-bit move over both", true, {0xbe8e0480}},
        {"64-bit move over s[13:14]", false, {0xbe8d0480}},
        {"first lanes over both", true, {0x7e1c0500, 0x7e1e0501}},
        {"lane into s14, first lane into s15", true, {0x021d0100, 0x7e1e0501}},
        {"lane chosen by s14", false, {0x021c1d00, kLoad}},
        {"vector add of s15", false, {0x4a00000f, kLoad}},
        {"vector compare of s14", false, {0x7c02000e, kLoad}},
        {"vector literal that looks like a move of s14", true, {0x7c0200ff, 0xbe80030e, kLoad}},
        {"multiply-add literal that looks like a move of s14", true, {0x40000080, 0xbe80030e, kLoad}},
        {"three operands", true, {0xd2820000, 0x02022080, kLoad}},
        {"three operands, one s15", false, {0xd2820000, 0x02001e80, kLoad}},
        {"vertex buffer s[16:19]", true, {0xe0342000, 0x80040b00, kLoad}},
        {"vertex buffer s[12:15]", false, {0xe0342000, 0x80030b00, kLoad}},
        {"vertex buffer at offset s14", false, {0xe0342000, 0x0e040b00, kLoad}},
        {"typed vertex buffer s[12:15]", false, {0xe8000000, 0x80030b00, kLoad}},
        {"image and sampler above s15", true, {0xf0800f00, 0x00840000, kLoad}},
        {"image s[8:15]", false, {0xf0800f00, 0x00820000, kLoad}},
        {"sampler s[12:15]", false, {0xf0800f00, 0x00640000, kLoad}},
        {"data share, export and interpolation", true, {0xd8d80000, 0, 0xf8000001, 0, 0xc8000000, kLoad}},
    };
    const std::vector<uint32_t> direct = then({0xc0012d00, 3, 0});
    for (const Opening& o : openings) {
        std::vector<uint32_t> code = o.code;
        code.insert(code.end(), {0x7e00020e, 0x7e02020f}); // then v_mov_b32 v0, s14; v_mov_b32 v1, s15
        program(code);
        if (Overwritten(direct.data(), (uint32_t)direct.size(), 0x5a, 0x5b, kLoads16) != o.overwritten) {
            fprintf(stderr, "FAIL: vertex program opening: %s\n", o.what);
            return 1;
        }
    }
    // Programs that read s14: whether they read s15 with it, as one 64-bit operand.
    const Opening pairs[] = {
        {"vector move of s14", true, {0x7e00020e}},
        {"vector add of s14", true, {0x4a00000e}},
        {"lane written from s14", true, {0x0401000e}}, // v_writelane_b32 v0, s14, 0
        {"unsigned compare with s14", true, {0x7d821e0e}},
        {"class of the float s14", true, {0x7d10000e}},
        {"signed 64-bit compare with s[14:15]", false, {0x7d44000e}},
        {"unsigned 64-bit compare with s[14:15]", false, {0x7dc4000e}},
        {"double compare with s[14:15]", false, {0x7c44000e}},
        {"class of the double s[14:15]", false, {0x7d50000e}},
        {"integer to double from s14", true, {0x7e00080e}},
        {"double to integer from s[14:15]", false, {0x7e00060e}},
        {"double to float from s[14:15]", false, {0x7e001e0e}},
        {"double floor of s[14:15]", false, {0x7e00340e}},
        {"double reciprocal of s[14:15]", false, {0x7e005e0e}},
        {"double square root of s[14:15]", false, {0x7e00680e}},
        {"double fraction of s[14:15]", false, {0x7e007c0e}},
        {"reciprocal of the float s14", true, {0x7e00540e}},
    };
    const uint32_t at1000[] = {0x1000 >> 8, 0, 0, kLoads16};
    for (const Opening& o : pairs) {
        program(o.code);
        if (VsMayReadUserSgpr(&guest, at1000, 0x5b) == o.overwritten || !VsMayReadUserSgpr(&guest, at1000, 0x5a)) {
            fprintf(stderr, "FAIL: operand width: %s\n", o.what);
            return 1;
        }
    }
    // Packets that access no VS register, in front of a program that replaces both.
    program(openings[0].code);
    const Life between[] = {
        {"copy", true, kLoads16, then({0xc0055000, 0x60000000, 0x40, 0, 0x1000, 0, 64, 0xc0012d00, 3, 0})},
        {"wait", true, kLoads16, then({0xc0053c00, 0x13, 0, 0, 1, 1, 10, 0xc0012d00, 3, 0})},
        {"dispatch", true, kLoads16, then({0xc0031500, 1, 1, 1, 1, 0xc0012d00, 3, 0})},
        {"indirect dispatch", true, kLoads16, then({0xc0011600, 0x40, 1, 0xc0012d00, 3, 0})},
        {"constant engine counters", true, kLoads16, then({0xc0008600, 1, 0xc0012d00, 3, 0, 0xc0008500, 0})},
        {"program outside guest memory", false, kLoads16, then({0xc0017600, 0x48, 0x20, 0xc0012d00, 3, 0})},
    };
    for (const Life& l : between)
        if (Overwritten(l.packets.data(), (uint32_t)l.packets.size(), 0x5a, 0x5b, l.rsrc2) != l.overwritten) {
            fprintf(stderr, "FAIL: vertex program lifetime: %s\n", l.what);
            return 1;
        }
    // A program that does not end in its page: the scan must not touch the next one.
    auto* const pages = (uint8_t*)mmap(nullptr, 0x8000, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    mprotect(pages + 0x4000, 0x4000, PROT_NONE);
    std::fill_n((uint32_t*)(pages + 0x3f00), 64, 0xbf800000); // s_nop
    static GuestContext paged;
    paged.mem_base = pages;
    paged.mem_size = 0x8000;
    const uint32_t last[] = {0x3f00 >> 8, 0, 0, kLoads16};
    if (!VsMayReadUserSgpr(&paged, last, 0x5a)) {
        fprintf(stderr, "FAIL: vertex program at the end of its page\n");
        return 1;
    }
    // The same with the next page mapped: the program is followed to its end there, or to a read.
    mprotect(pages + 0x4000, 0x4000, PROT_READ | PROT_WRITE);
    std::fill_n((uint32_t*)(pages + 0x4000), 300, 0xbf800000);
    ((uint32_t*)(pages + 0x4000))[300] = 0xbf810000;
    const bool ends = !VsMayReadUserSgpr(&paged, last, 0x5a);
    ((uint32_t*)(pages + 0x4000))[299] = 0x7e00020e; // v_mov_b32 v0, s14
    if (!ends || !VsMayReadUserSgpr(&paged, last, 0x5a) || VsMayReadUserSgpr(&paged, last, 0x5b)) {
        fprintf(stderr, "FAIL: vertex program over two pages\n");
        return 1;
    }
    // Skipped offsets are read at a draw only if the program there may use them by then.
    const uint32_t record[] = {3, 1, 0, 77, 88};
    memcpy(memory + 0x800, record, sizeof(record));
    const uint32_t pgm[] = {0x48, 0x1000 >> 8, 0, 0, kLoads16};
    ApplySetReg(0x2C00, pgm, 5);
    uint32_t* const ud = &g_liverpool_regs[0x2C4C];
    const auto skip = [&] {
        ud[14] = 1, ud[15] = 2;
        g_offset_source[14] = 0x80c, g_offset_source[15] = 0x810;
        g_offsets_skipped = true;
    };
    skip();
    ReadSkippedOffsets(&guest);
    const bool kept = ud[14] == 1 && ud[15] == 2 && g_offsets_skipped;
    program({0x7e00020e, 0xc0070f0c}); // the guest replaced it: v_mov_b32 v0, s14; s_load through s[14:15]
    ReadSkippedOffsets(&guest);
    const bool late = ud[14] == 77 && ud[15] == 88 && !g_offsets_skipped;
    skip();
    const uint32_t set14[] = {0x5a, 5};
    ApplySetReg(0x2C00, set14, 2);
    ReadSkippedOffsets(&guest);
    const bool written = ud[14] == 5 && ud[15] == 88 && !g_offsets_skipped;
    if (!kept || !late || !written) {
        fprintf(stderr, "FAIL: skipped offsets kept=%d late=%d written=%d\n", kept, late, written);
        return 1;
    }

    const uint32_t gfx[] = {
        0xc0037900, 0x13ffe, 11, 12, 13, // clip at the end of the register file
        0xc0017900, 0x4000, 14,          // entirely outside
        0xc0046900, 0x31f + 7 * 15, 1, 2, 3, 4,
        0xc0001000, 0x021c03c0,          // extent hint for color target 7
        0xc0016900, 0x318 + 8 * 15, 15,  // beyond the last color target
        0xc0027600, 0, 16,               // truncated
    };
    memset(g_liverpool_regs, 0, sizeof(g_liverpool_regs));
    GfxStream stream;
    stream.frames.push_back({gfx, sizeof(gfx) / 4, 0});
    if (!ProcessGfxPackets(nullptr, stream) || g_liverpool_regs[0xfffe] != 11 ||
        g_liverpool_regs[0xffff] != 12 || g_liverpool_regs[0x2c00] != 0 ||
        g_cb_extent[7] != 0x021c03c0 || g_liverpool_regs[0xa390] != 15) {
        fprintf(stderr, "FAIL: graphics register range or extent hint\n");
        return 1;
    }

    const uint32_t ring[] = {
        0xc0027600, 0x1ff, 21, 22, // shared to queue-local
        0xc0027600, 0x27e, 23, 24, // exactly fits
        0xc0027600, 0x27f, 25, 26, // queue-local to shared
        0xc0027600, 0x200, 27,     // truncated
    };
    uint32_t progress = 0;
    ComputeSubmit sub;
    sub.slot = 1;
    sub.read_ptr = &progress;
    sub.ring_size_dw = 32;
    sub.frames.push_back({ring, sizeof(ring) / 4, 0});
    if (!ProcessComputePackets(sub, false) || progress != 12 || g_liverpool_regs[0x2dff] != 21 ||
        g_cs_regs[1][0] != 22 || g_cs_regs[1][126] != 23 || g_cs_regs[1][127] != 25 ||
        g_liverpool_regs[0x2e80] != 26 || g_liverpool_regs[0x2e00] || g_cs_regs[0][0]) {
        fprintf(stderr, "FAIL: compute register range or ring progress\n");
        return 1;
    }
    puts("PASS PM4 register packets");
}
