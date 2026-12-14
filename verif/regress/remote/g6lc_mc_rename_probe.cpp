// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Hyp8 MC rename-read replay: eight lanes, two banks, 224 INT / 200 FP entries.
#include "Vg6lc_rename_read.h"
#include <cstdint>
#include <cstdio>
#include <cstring>

static uint64_t state = 0x919a26b8fd716fc1ULL;
static uint64_t draw() {
    state ^= state << 13;
    state ^= state >> 7;
    state ^= state << 17;
    return state;
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    Vg6lc_rename_read m;
    if (argc == 2 && !std::strcmp(argv[1], "--pair")) {
        // Use the MC recipe's zero initialization. Lane 2 must skip lane 0's pick.
        m.rd_i = 1U | (2U << 10);
        m.free_q_i[0] = 0x14;
        for (unsigned step = 0; step < 4; ++step) {
            m.valid_i = m.need_rd_i = step ? 5 : 0;
            m.eval();
            if (m.stall_o || m.res_pick_mask_o[0] != (step ? 0x14U : 0U)) {
                std::fprintf(stderr, "step %u: stall=%u mask=%x\n", step, unsigned(m.stall_o),
                             m.res_pick_mask_o[0]);
                return 2;
            }
        }
        m.final();
        return 0;
    }
    for (unsigned trial = 0; trial < 32768; ++trial) {
        m.valid_i = draw();
        m.need_rd_i = draw();
        m.is_fpr_rd_i = draw();
        m.hart_i = draw();
        m.is_fpr_rs1_i = draw();
        m.is_fpr_rs2_i = draw();
        m.is_fpr_rs3_i = draw();
        m.is_branch_i = draw();
        m.ckpt_cnt_q_i = draw() & 0x0f0f;
        m.ckpt_head_q_i = draw() & 0x3f3f;
        m.rs1_i = draw() & 0xffffffffffULL;
        m.rs2_i = draw() & 0xffffffffffULL;
        m.rs3_i = draw() & 0xffffffffffULL;
        m.rd_i = draw() & 0xffffffffffULL;
        for (unsigned w = 0; w < 16; ++w) {
            m.map_q_i[w] = draw();
            m.fmap_q_i[w] = draw();
        }
        for (unsigned w = 0; w < 7; ++w) {
            m.busy_q_i[w] = draw();
            m.fbusy_q_i[w] = draw();
            m.free_q_i[w] = draw();
            m.ffree_q_i[w] = draw();
            if (trial % 8 < 4) {
                // Empty, singleton per bank, one bank exhausted, both full.
                const uint32_t masks[] = {0, w ? 0U : 6U, 0x55555555U, 0xffffffffU};
                m.free_q_i[w] = m.ffree_q_i[w] = masks[trial % 8];
                m.valid_i = m.need_rd_i = 255;
            }
        }
        m.ffree_q_i[6] &= 255;
        m.fbusy_q_i[6] &= 255;
        m.eval();
        // Independent sequential allocator, not the generated parallel prefix equations.
        uint32_t taken[2][7] = {};
        bool stall = false;
        for (unsigned lane = 0; lane < 8; ++lane) {
            if (!((m.valid_i & m.need_rd_i) >> lane & 1)) continue;
            const unsigned fp = m.is_fpr_rd_i >> lane & 1;
            const unsigned count = fp ? 200 : 224;
            bool found = false;
            for (unsigned j = 0; j < count; ++j) {
                const unsigned k = lane == 1 ? count - 1 - j : j;
                if ((k ^ lane) & 1 || (!fp && !k)) continue;
                const unsigned w = k / 32;
                const uint32_t bit = 1U << (k % 32);
                if ((fp ? m.ffree_q_i[w] : m.free_q_i[w]) & ~taken[fp][w] & bit) {
                    taken[fp][w] |= bit;
                    found = true;
                    break;
                }
            }
            stall |= !found;
        }
        if (m.stall_o != stall) {
            std::fprintf(stderr, "trial %u: stall=%u expected=%u\n", trial, unsigned(m.stall_o), unsigned(stall));
            return 1;
        }
        uint32_t record[45] = {m.stall_o, m.res_br_inc_o};
        for (unsigned w = 0; w < 7; ++w) {
            if (m.res_pick_mask_o[w] != taken[0][w] || m.res_fpick_mask_o[w] != taken[1][w]) {
                std::fprintf(stderr, "trial %u word %u: INT/FP %x/%x expected %x/%x\n",
                             trial, w, m.res_pick_mask_o[w], m.res_fpick_mask_o[w],
                             taken[0][w], taken[1][w]);
                return 2;
            }
            record[2+w] = m.res_pick_mask_o[w];
            record[9+w] = m.res_fpick_mask_o[w];
        }
        for (unsigned w = 0; w < 29; ++w) record[16+w] = m.lane_o[w];
        if (std::fwrite(record, sizeof record, 1, stdout) != 1) return 3;
    }
    m.final();
    return std::fflush(stdout) != 0;
}
