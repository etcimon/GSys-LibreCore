// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Independent single-bit oracle for the optional three-word left shift.
#include "verilated.h"
#include <cstdint>
#include <cstdio>

int main() {
    uint32_t state = 1;
    unsigned tests = 0;
    for (int bits = 65; bits <= 96; ++bits) {
        for (int sample = 0; sample < 128; ++sample) {
            EData src[3];
            for (auto& w : src) w = state = state * 1664525U + 1013904223U;
            if (sample < 96) {
                src[0] = src[1] = src[2] = 0;
                src[sample / 32] = 1U << (sample % 32);
            }
            for (unsigned i = 0; i <= 129; ++i) {
                const unsigned shift = i == 129 ? 0xffffffffU : i;
                EData out[5] = {42, ~0U, ~0U, ~0U, 83};
                EData expected[3] = {};
                const unsigned limit = shift % 32 ? bits : 96;
                if (shift < static_cast<unsigned>(bits)) {
                    for (unsigned j = shift; j < limit; ++j) {
                        const unsigned k = j - shift;
                        expected[j / 32] |= ((src[k / 32] >> (k % 32)) & 1U) << (j % 32);
                    }
                }
                VL_SHIFTL_WWI(bits, bits, 32, out + 1, src, shift);
                if (out[0] != 42 || out[4] != 83) return 1;
                for (unsigned w = 0; w < 3; ++w) {
                    if (out[w + 1] != expected[w]) {
                        std::printf("FAIL width=%d shift=%u sample=%d word=%u got=%x expected=%x\n",
                                    bits, shift, sample, w, out[w + 1], expected[w]);
                        return 1;
                    }
                }
                ++tests;
            }
        }
    }
    std::printf("PASS short shift checks=%u\n", tests);
}
