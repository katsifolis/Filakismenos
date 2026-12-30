// SPDX-License-Identifier: GPL-2.0-or-later
// PS4Recomp - iteration budget for the loops of translated guest shaders.
//
// A guest loop that never ends on the host (wrong data or a translation error) hangs the GPU,
// and with it the whole Mac. Every invocation of a translated shader therefore gets a budget of
// loop iterations; a loop that finds it used up is left, and the shader is named in the log.
#pragma once

#include <stdint.h>
#include <stdio.h>

#include <string>
#include <vector>

namespace ps4gnm {

// shortcut: one fixed budget per invocation, far above what the shaders seen so far need; a title
// that legitimately loops longer needs PS4_GNM_LOOP_BUDGET (0: no budget).
constexpr uint32_t kShaderLoopBudget = 1u << 16;

// A loop that counts: "for (;;) { if (!(V < LIMIT)) {.. break; }" where V is 0 before the loop and every
// assignment to it in the loop is V + 1. The exit test itself can then hold the budget, as
// min(LIMIT, budget): V counts the iterations, so the result is the same until the budget is used up,
// and no second counter has to be kept (9% of a The Last Guardian kernel that loops over spheres).
// lines[at] is the "for (;;)", lines[end] the end of its body. Returns the new test, empty for any
// other loop. next: the value "V + 1"; only a `continue` right after "V = next;" needs no check.
inline std::string CountedLoopTest(const std::vector<std::string>& lines, size_t at, size_t end, uint32_t budget,
                                   std::string* var, std::string* next) {
    const auto code = [&](size_t i) {
        const size_t p = lines[i].find_first_not_of(' ');
        return p == std::string::npos ? std::string() : lines[i].substr(p);
    };
    if (code(at) != "for (;;)" || at + 4 >= end) return {};
    const std::string test = code(at + 2);
    const size_t less = test.find(" < ");
    if (test.rfind("if (!(_", 0) != 0 || less == std::string::npos || test.compare(test.size() - 2, 2, "))") != 0) return {};
    const std::string v = test.substr(6, less - 6), limit = test.substr(less + 3, test.size() - 2 - less - 3);
    if (v.find_first_not_of("_0123456789") != std::string::npos) return {};
    int depth = 0; // LIMIT is one operand: no operator outside parentheses and brackets
    for (const char c : limit) {
        if (c == '(' || c == '[') ++depth;
        if (c == ')' || c == ']') --depth;
        if (depth < 0 || (!depth && c == ' ')) return {};
    }
    // the taken branch leaves the loop: phi copies, then the break
    if (code(at + 3) != "{") return {};
    size_t k = at + 4;
    while (k < end && code(k)[0] == '_' && code(k).find(" = ") != std::string::npos) ++k;
    if (code(k) != "break;" || code(k + 1) != "}") return {};
    // V = 0 among the declarations right before the loop
    bool zero = false;
    for (k = at; k-- > 0 && !zero && code(k).rfind("uint _", 0) == 0;) zero = code(k) == "uint " + v + " = 0u;";
    if (!zero) return {};
    std::string w;
    for (k = at + 3; k < end; ++k) {
        for (size_t p = 0; (p = lines[k].find(v, p)) != std::string::npos; p += v.size()) {
            const char after = lines[k][p + v.size()];
            if (after >= '0' && after <= '9') continue; // a longer name
            const std::string rest = lines[k].substr(p + v.size());
            const bool plain = rest.rfind(" = ", 0) == 0;
            if (plain && code(k).rfind(v, 0) == 0 && (w.empty() || rest == " = " + w + ";")) {
                w = rest.substr(3, rest.size() - 4);
                continue;
            }
            if (plain || rest.rfind("++", 0) == 0 || rest.rfind("--", 0) == 0 || (p && lines[k][p - 1] == '&') ||
                (p > 1 && (lines[k].compare(p - 2, 2, "++") == 0 || lines[k].compare(p - 2, 2, "--") == 0)) ||
                (rest.size() > 2 && rest[0] == ' ' && rest[2] == '=' && rest[1] != '=' && rest[1] != '<' && rest[1] != '>' &&
                 rest[1] != '!'))
                return {}; // written in another way
        }
    }
    if (w.empty() || w.find_first_not_of("_0123456789") != std::string::npos) return {};
    // one definition; a value is defined before every use in the same iteration (the source is SSA)
    int defs = 0;
    for (k = at + 3; k < end; ++k) {
        std::string c = code(k);
        if (c.rfind("uint ", 0) == 0) c = c.substr(5);
        if (c.rfind(w + " = ", 0) != 0) continue;
        if (c != w + " = " + v + " + 1u;" || ++defs > 1) return {};
    }
    if (!defs) return {};
    *var = v;
    *next = w;
    return "if (!(" + v + " < min(uint(" + limit + "), " + std::to_string(budget) + "u)))";
}

// msl (as SPIRV-Cross writes it: braces on their own lines) with the budget added to every loop.
// log: also report an exhausted budget with os_log (compile with enableLogging). Loops with a
// threadgroup barrier count on their own: all threads run them in step, so they leave together,
// and a loop the threads run differently must not change when that happens.
// The budget is spent on the back edge (before the loop's `continue`s and at the end of its body), so
// that the compiler still sees which loops run once (EXEC waterfalls on a uniform value) and drops
// their back edge with the check: at the head, the check made Hogwarts Legacy's tile lighting three
// times as slow. A `break` inside a switch would not leave the loop: such a loop is checked at its
// head.
inline std::string AddLoopBudget(const std::string& msl, uint32_t budget, bool log, uint64_t id) {
    if (!budget) return msl;
    std::vector<std::string> lines;
    for (size_t at = 0; at < msl.size();) {
        size_t end = msl.find('\n', at);
        if (end == std::string::npos) end = msl.size();
        lines.push_back(msl.substr(at, end - at));
        at = end + 1;
    }
    auto code = [&](size_t i) {
        const size_t p = lines[i].find_first_not_of(' ');
        return p == std::string::npos ? std::string() : lines[i].substr(p);
    };
    std::vector<std::string> add(lines.size()); // appended after line i
    std::vector<std::string> before(lines.size());
    unsigned loops = 0; // numbered in source order, to name the one that ran out
    size_t function_open = 0; // the "{" in column 0 of the current top-level block
    bool declared[2] = {};
    size_t outer_end = 0; // the end of the last loop that is in no other loop
    for (size_t i = 0; i + 1 < lines.size(); ++i) {
        if (lines[i] == "{") {
            function_open = i;
            declared[0] = declared[1] = false;
            continue;
        }
        const std::string head = code(i);
        if (head != "do" && head.rfind("for (", 0) != 0 && head.rfind("while (", 0) != 0) continue;
        if (code(i + 1) != "{") continue; // the "while (...);" closing a do loop
        const std::string close = lines[i + 1].substr(0, lines[i + 1].find('{')) + "}";
        // a do loop closes with "} while (...);"
        const auto closes = [&](size_t k) { return lines[k].compare(0, close.size(), close) == 0; };
        bool sync = false, has_switch = false;
        size_t end = i + 2;
        for (; end < lines.size() && !closes(end); ++end) {
            if (lines[end].find("threadgroup_barrier(") != std::string::npos) sync = true;
            if (code(end).rfind("switch (", 0) == 0) has_switch = true;
        }
        // Counting loops in other loops keep the shared budget: their own would start again each time.
        std::string counter, next;
        const bool outermost = i > outer_end;
        if (outermost) outer_end = end;
        if (outermost && !log && !sync && !has_switch && end < lines.size()) {
            const std::string test = CountedLoopTest(lines, i, end, budget, &counter, &next);
            if (!test.empty()) lines[i + 2].replace(lines[i + 2].find("if ("), std::string::npos, test);
        }
        const std::string var = sync ? "ps4SyncBudget" : "ps4LoopBudget";
        if (!declared[sync]) {
            add[function_open] += "    uint " + var + " = " + std::to_string(budget) + "u;\n";
            declared[sync] = true;
        }
        const unsigned loop = loops++;
        std::string check = "if (" + var + " <= 1u) { ";
        if (log) {
            char msg[112];
            snprintf(msg, sizeof(msg), "shader loop budget exhausted (msl %016llx loop %u)",
                     (unsigned long long)id, loop);
            check += "if (" + var + " == 1u) { os_log_default.log(\"" + msg + "\"); } ";
        }
        check += var + " = 0u; break; } " + var + "--;\n";
        if (has_switch || end == lines.size()) {
            add[i + 1] += check;
            continue;
        }
        before[end] = check + before[end];
        // a nested loop, later in the source, replaces the check of the continues in it
        for (size_t k = i + 2; k < end; ++k) {
            if (code(k) != "continue;") continue;
            bool counted = false;
            for (size_t p = k; !counter.empty() && !counted && code(p - 1)[0] == '_' && code(p - 1).find(" = ") != std::string::npos;)
                counted = code(--p) == counter + " = " + next + ";";
            before[k] = counted ? std::string() : check;
        }
    }
    if (!loops) return msl;
    std::string out;
    out.reserve(msl.size() + 512);
    for (size_t i = 0; i < lines.size(); ++i) {
        out += before[i];
        out += lines[i];
        out += '\n';
        out += add[i];
        if (log && lines[i] == "#include <metal_stdlib>") out += "#include <metal_logging>\n";
    }
    return out;
}

} // namespace ps4gnm
