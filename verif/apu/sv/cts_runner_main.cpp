// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Fast non---timing Verilated C++ driver for the 1,290-test CTS-0..CTS-5 isolated SV suite.
// Emits canonical per-subgroup + full-suite FNV-1a-64 digests & JSON matching verif/apu/rust/.

#include "Vtb_g6lc_apu_cts_runner.h"
#include "verilated.h"

#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <string>
#include <vector>

struct SubgroupRange {
    uint8_t id;
    const char* slug;
    uint16_t start;
    uint16_t count;
};

static constexpr uint64_t FNV_OFF = 0xCBF29CE484222325ULL;
static constexpr uint64_t FNV_PRM = 0x00000100000001B3ULL;

static inline uint64_t fnv64_u64le(uint64_t h, uint64_t v) {
    for (int i = 0; i < 8; ++i) {
        h ^= (v >> (8 * i)) & 0xFFULL;
        h *= FNV_PRM;
    }
    return h;
}

static inline void tick(Vtb_g6lc_apu_cts_runner* top) {
    top->clk_i = 0;
    top->eval();
    top->clk_i = 1;
    top->eval();
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);

    uint16_t start_id = 0;
    uint16_t end_id   = 1289;
    uint8_t  gmask    = 0x3F;
    uint8_t  pmask    = 0x07;
    int      repeat   = 1;
    std::string dump_json;

    for (int i = 1; i < argc; ++i) {
        if (!std::strcmp(argv[i], "--start") && i + 1 < argc) start_id = static_cast<uint16_t>(std::atoi(argv[++i]));
        else if (!std::strcmp(argv[i], "--end") && i + 1 < argc) end_id = static_cast<uint16_t>(std::atoi(argv[++i]));
        else if (!std::strcmp(argv[i], "--gate-mask") && i + 1 < argc) gmask = static_cast<uint8_t>(std::strtoul(argv[++i], nullptr, 0));
        else if (!std::strcmp(argv[i], "--plane-mask") && i + 1 < argc) pmask = static_cast<uint8_t>(std::strtoul(argv[++i], nullptr, 0));
        else if (!std::strcmp(argv[i], "--repeat") && i + 1 < argc) repeat = std::atoi(argv[++i]);
        else if (!std::strcmp(argv[i], "--dump-json") && i + 1 < argc) dump_json = argv[++i];
    }
    if (repeat < 1) repeat = 1;

    auto* top = new Vtb_g6lc_apu_cts_runner;
    top->clk_i        = 0;
    top->rst_ni       = 0;
    top->start_i      = 0;
    top->start_id_i   = start_id;
    top->end_id_i     = end_id;
    top->gate_mask_i  = gmask;
    top->plane_mask_i = pmask;

    for (int r = 0; r < 4; ++r) tick(top);
    top->rst_ni = 1;
    tick(top);

    uint64_t sg_digest[32];
    uint32_t sg_cnt[32];
    uint32_t sg_match[32];
    std::vector<uint64_t> test_fnv;
    test_fnv.reserve(1300);

    uint64_t total_cycles = 0;
    auto t0 = std::chrono::steady_clock::now();

    for (int rep = 0; rep < repeat; ++rep) {
        if (rep == 0) {
            for (int s = 0; s < 32; ++s) {
                sg_digest[s] = FNV_OFF;
                sg_cnt[s] = 0;
                sg_match[s] = 0;
            }
            test_fnv.clear();
        }
        top->start_id_i   = start_id;
        top->end_id_i     = end_id;
        top->gate_mask_i  = gmask;
        top->plane_mask_i = pmask;
        top->start_i      = 1;
        tick(top);
        top->start_i = 0;
        total_cycles += 1;

        while (!top->done_o) {
            tick(top);
            total_cycles += 1;
            if (top->tile_error_o) {
                std::fprintf(stderr, "Tile resolve mismatch: test=%u repeat=%d\n",
                             top->out_test_id_o, rep);
                delete top;
                return 1;
            }
            if (rep == 0 && top->out_valid_o) {
                uint8_t sg = static_cast<uint8_t>((top->out_meta_o >> 16) & 0xFFU);
                if (sg < 32) {
                    sg_digest[sg] = fnv64_u64le(sg_digest[sg], top->out_fnv64_o);
                    sg_cnt[sg] += 1;
                    if (top->out_match_o) sg_match[sg] += 1;
                }
                test_fnv.push_back(top->out_fnv64_o);
            }
        }
        if (!top->run_cnt_o || top->mismatch_cnt_o ||
            top->live_rtl_pass_o != top->live_rtl_checks_o) {
            std::fprintf(stderr, "Failed sweep %d: run=%u mismatch=%u live=%u/%u\n",
                         rep, top->run_cnt_o, top->mismatch_cnt_o,
                         top->live_rtl_pass_o, top->live_rtl_checks_o);
            delete top;
            return 1;
        }
    }
    auto t1 = std::chrono::steady_clock::now();
    double secs = std::chrono::duration<double>(t1 - t0).count();
    double kcps = (secs > 0.0) ? (static_cast<double>(total_cycles) / secs / 1000.0) : 0.0;

    std::printf(
        "APU_CTS_SV_RESULT run=%u match=%u mismatch=%u live_rtl=%u/%u not_supported=%u impl_gap=%u "
        "agg_fnv1a64=0x%016llx cycles=%llu repeat=%d wall_s=%.6f kcyc_per_s=%.1f\n",
        top->run_cnt_o, top->match_cnt_o, top->mismatch_cnt_o,
        top->live_rtl_pass_o, top->live_rtl_checks_o,
        top->ns_cnt_o, top->gap_cnt_o,
        static_cast<unsigned long long>(top->agg_digest_o),
        static_cast<unsigned long long>(total_cycles),
        repeat, secs, kcps);

    if (!dump_json.empty()) {
        std::ofstream ofs(dump_json);
        ofs << "{\n";
        ofs << "  \"run\": " << top->run_cnt_o << ",\n";
        ofs << "  \"match\": " << top->match_cnt_o << ",\n";
        ofs << "  \"mismatch\": " << top->mismatch_cnt_o << ",\n";
        ofs << "  \"live_rtl_pass\": " << top->live_rtl_pass_o << ",\n";
        ofs << "  \"live_rtl_checks\": " << top->live_rtl_checks_o << ",\n";
        ofs << "  \"not_supported\": " << top->ns_cnt_o << ",\n";
        ofs << "  \"impl_gap\": " << top->gap_cnt_o << ",\n";
        char buf[64];
        std::snprintf(buf, sizeof(buf), "0x%016llx", static_cast<unsigned long long>(top->agg_digest_o));
        ofs << "  \"suite_fnv1a64\": \"" << buf << "\",\n";
        ofs << "  \"total_cycles\": " << total_cycles << ",\n";
        ofs << "  \"wall_s\": " << secs << ",\n";
        ofs << "  \"kcyc_per_s\": " << kcps << ",\n";
        ofs << "  \"subgroups\": {\n";
        bool first = true;
        for (int s = 1; s <= 31; ++s) {
            if (sg_cnt[s] == 0) continue;
            if (!first) ofs << ",\n";
            first = false;
            std::snprintf(buf, sizeof(buf), "0x%016llx", static_cast<unsigned long long>(sg_digest[s]));
            ofs << "    \"" << s << "\": {\"count\": " << sg_cnt[s]
                << ", \"match\": " << sg_match[s]
                << ", \"fnv1a64\": \"" << buf << "\"}";
        }
        ofs << "\n  }\n}\n";
    }

    int rc = (top->mismatch_cnt_o == 0 && top->live_rtl_pass_o == top->live_rtl_checks_o) ? 0 : 1;
    delete top;
    return rc;
}
