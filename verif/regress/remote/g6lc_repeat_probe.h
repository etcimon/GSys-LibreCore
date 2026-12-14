// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
#pragma once

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <map>
#include <vector>

// Diagnostic only. Compare entry N, exit N and entry N+1 for the same object.
// No generated statement is elided, even if all observed bytes agree.
struct G6lcRepeat {
    struct Field {
        const void* ptr;
        size_t bytes;
    };
    struct History {
        std::vector<unsigned char> data;
        uint64_t calls = 0;
        bool stable = false;
    };
    std::map<const void*, History> history;
    const char* name;
    uint64_t samples = 0, repeat = 0, unchanged = 0;
    explicit G6lcRepeat(const char* fn) : name{fn} {}
    ~G6lcRepeat() {
        std::fprintf(stderr, "REPEAT %s %llu %llu %llu\n", name,
                     static_cast<unsigned long long>(samples),
                     static_cast<unsigned long long>(repeat),
                     static_cast<unsigned long long>(unchanged));
    }
    static bool equal(const History& h, const Field* fields, size_t length) {
        size_t offset = 0;
        for (size_t i = 0; i < length; ++i) {
            const Field& f = fields[i];
            if (std::memcmp(h.data.data() + offset, f.ptr, f.bytes)) return false;
            offset += f.bytes;
        }
        return true;
    }
    template <typename F>
    void observe(const void* self, bool exiting, F visit) {
        History& h = history[self];
        // Prime interval avoids repeatedly measuring one phase of binary counters.
        const unsigned phase = (exiting ? h.calls - 1 : h.calls++) % 1009;
        if (phase > 1 || (exiting && phase)) return;
        visit(h, exiting ? 2 : phase);
    }
    template <size_t N>
    void sample(History& h, unsigned phase, const Field (&fields)[N]) {
        if (!phase) {
            h.data.clear();
            for (const Field& f : fields) {
                const auto* p = static_cast<const unsigned char*>(f.ptr);
                h.data.insert(h.data.end(), p, p + f.bytes);
            }
        } else if (phase == 2) {
            h.stable = equal(h, fields, N);
        } else {
            ++samples;
            if (equal(h, fields, N)) {
                ++repeat;
                if (h.stable) ++unchanged;
            }
        }
    }
};
