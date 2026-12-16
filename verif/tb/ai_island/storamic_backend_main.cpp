// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// C++ driver for tb_g6lc_ai_storamic_backend:
//   - Verifies StoramicEn=1 vs gate-off StoramicEn=0 bit-exact C parity across
//     INT8, INT4, FP8-E4M3, FP16 (+ accmode=01 K-chain), BF16, and FP32.
//   - Verifies Storamic CTRL ID (0x5354524D), STORAMIC_SOC_FALSE_CAPABILITY
//     (zero ch_r/w_beats on Storamic vs live beats on gate-off), and VA-Turbo
//     exact residency hit eliminating operand reads on Storamic.
//   - Verifies ST-025 save -> power_cut (volatile clear) -> restore weight
//     survival and out-of-window AXI SLVERR refusal.

#include "Vtb_g6lc_ai_storamic_backend.h"
#include "verilated.h"
#include <cstdint>
#include <cstdio>

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    Vtb_g6lc_ai_storamic_backend top;

    constexpr uint64_t kBase  = 0x80000000ULL;
    constexpr uint64_t kBytes = 4096ULL * 8ULL;
    constexpr uint64_t kPA    = kBase + 0x0000ULL;
    constexpr uint64_t kPB    = kBase + 0x1000ULL;
    constexpr uint64_t kPC    = kBase + 0x2000ULL;

    unsigned checks = 0, errors = 0;
    auto ck = [&](bool ok, const char *what) {
        ++checks;
        if (!ok) {
            ++errors;
            std::fprintf(stderr, "FAIL %s\n", what);
        }
    };

    auto tick = [&]() {
        top.clk = 0;
        top.eval();
        top.clk = 1;
        top.eval();
    };

    // Zero all inputs
    top.clk = 0; top.rst_ni = 0;
    top.start_0 = 0; top.start_1 = 0;
    top.gemm_m = 0; top.gemm_n = 0; top.gemm_k = 0;
    top.gemm_lda = 0; top.gemm_ldb = 0; top.gemm_fmt = 0; top.gemm_acc = 0;
    top.gemm_pa = kPA; top.gemm_pb = kPB; top.gemm_pc = kPC;
    top.reuse_a_req = 0; top.reuse_b_req = 0; top.reuse_epoch = 1;
    top.h0_aw_valid = 0; top.h0_aw_addr = 0; top.h0_w_valid = 0; top.h0_w_data = 0;
    top.h0_b_ready = 0;  top.h0_ar_valid = 0; top.h0_ar_addr = 0; top.h0_r_ready = 0;
    top.h1_aw_valid = 0; top.h1_aw_addr = 0; top.h1_w_valid = 0; top.h1_w_data = 0;
    top.h1_b_ready = 0;  top.h1_ar_valid = 0; top.h1_ar_addr = 0; top.h1_r_ready = 0;
    top.sto_ctrl_ar_valid = 0; top.sto_ctrl_ar_addr = 0; top.sto_ctrl_r_ready = 0;
    top.sto_power_cut = 0; top.sto_save = 0; top.sto_restore = 0;

    for (int i = 0; i < 6; ++i) tick();
    ck(!top.init_done_1 && !top.service_ready_1, "storamic not ready in reset");
    top.rst_ni = 1;
    for (int i = 0; i < 6; ++i) tick();

    ck(top.init_done_0 && top.service_ready_0, "gate-off leg ready");
    ck(top.init_done_1 && top.service_ready_1, "storamic model leg ready");
    ck(!top.leg0_ctrl_nonzero, "gate-off storamic outputs zero");

    // Read Storamic control ID
    top.sto_ctrl_ar_addr = 0;
    top.sto_ctrl_ar_valid = 1;
    for (int g = 0; g < 32; ++g) {
        top.clk = 0; top.eval();
        if (top.sto_ctrl_ar_ready) { tick(); break; }
        tick();
    }
    top.sto_ctrl_ar_valid = 0;
    top.sto_ctrl_r_ready = 1;
    uint32_t ctrl_id = 0;
    uint8_t ctrl_resp = 3;
    for (int g = 0; g < 32; ++g) {
        top.clk = 0; top.eval();
        if (top.sto_ctrl_r_valid) {
            ctrl_id = top.sto_ctrl_r_data;
            ctrl_resp = top.sto_ctrl_r_resp;
            tick();
            break;
        }
        tick();
    }
    top.sto_ctrl_r_ready = 0;
    ck(ctrl_resp == 0 && ctrl_id == 0x5354524Du, "storamic ctrl magic STRM (0x5354524d)");

    auto wr0 = [&](uint64_t addr, uint64_t data) -> uint8_t {
        top.h0_aw_addr = addr; top.h0_w_data = data;
        top.h0_aw_valid = 1;   top.h0_w_valid = 1;
        bool aw_ok = false, w_ok = false;
        for (int g = 0; g < 64 && !(aw_ok && w_ok); ++g) {
            top.clk = 0; top.eval();
            bool aw_hs = top.h0_aw_valid && top.h0_aw_ready;
            bool w_hs  = top.h0_w_valid  && top.h0_w_ready;
            tick();
            if (aw_hs) { aw_ok = true; top.h0_aw_valid = 0; }
            if (w_hs)  { w_ok  = true; top.h0_w_valid  = 0; }
        }
        top.h0_b_ready = 1;
        uint8_t resp = 3;
        for (int g = 0; g < 64; ++g) {
            top.clk = 0; top.eval();
            if (top.h0_b_valid) { resp = top.h0_b_resp; tick(); break; }
            tick();
        }
        top.h0_b_ready = 0;
        return resp;
    };

    auto wr1 = [&](uint64_t addr, uint64_t data) -> uint8_t {
        top.h1_aw_addr = addr; top.h1_aw_valid = 1;
        for (int g = 0; g < 64; ++g) {
            top.clk = 0; top.eval();
            if (top.h1_aw_ready) { tick(); break; }
            tick();
        }
        top.h1_aw_valid = 0;
        top.h1_w_data = data; top.h1_w_valid = 1;
        for (int g = 0; g < 64; ++g) {
            top.clk = 0; top.eval();
            if (top.h1_w_ready) { tick(); break; }
            tick();
        }
        top.h1_w_valid = 0;
        top.h1_b_ready = 1;
        uint8_t resp = 3;
        for (int g = 0; g < 64; ++g) {
            top.clk = 0; top.eval();
            if (top.h1_b_valid) { resp = top.h1_b_resp; tick(); break; }
            tick();
        }
        top.h1_b_ready = 0;
        return resp;
    };

    auto rd0 = [&](uint64_t addr, uint8_t &resp) -> uint64_t {
        top.h0_ar_addr = addr; top.h0_ar_valid = 1;
        for (int g = 0; g < 64; ++g) {
            top.clk = 0; top.eval();
            if (top.h0_ar_ready) { tick(); break; }
            tick();
        }
        top.h0_ar_valid = 0;
        top.h0_r_ready = 1;
        uint64_t d = 0; resp = 3;
        for (int g = 0; g < 64; ++g) {
            top.clk = 0; top.eval();
            if (top.h0_r_valid) { d = top.h0_r_data; resp = top.h0_r_resp; tick(); break; }
            tick();
        }
        top.h0_r_ready = 0;
        return d;
    };

    auto rd1 = [&](uint64_t addr, uint8_t &resp) -> uint64_t {
        top.h1_ar_addr = addr; top.h1_ar_valid = 1;
        for (int g = 0; g < 64; ++g) {
            top.clk = 0; top.eval();
            if (top.h1_ar_ready) { tick(); break; }
            tick();
        }
        top.h1_ar_valid = 0;
        top.h1_r_ready = 1;
        uint64_t d = 0; resp = 3;
        for (int g = 0; g < 64; ++g) {
            top.clk = 0; top.eval();
            if (top.h1_r_valid) { d = top.h1_r_data; resp = top.h1_r_resp; tick(); break; }
            tick();
        }
        top.h1_r_ready = 0;
        return d;
    };

    auto preload_both = [&](uint64_t addr, uint64_t val) {
        uint8_t r0 = wr0(addr, val);
        uint8_t r1 = wr1(addr, val);
        ck(r0 == 0 && r1 == 0, "preload OKAY on both legs");
    };

    auto run_both = [&](uint32_t m, uint32_t n, uint32_t k, uint8_t fmt,
                        bool acc, bool ra, bool rb, const char *tag) {
        top.gemm_m = m; top.gemm_n = n; top.gemm_k = k;
        top.gemm_lda = static_cast<uint16_t>(k);
        top.gemm_ldb = static_cast<uint16_t>(k);
        top.gemm_fmt = fmt; top.gemm_acc = acc;
        top.gemm_pa = kPA; top.gemm_pb = kPB; top.gemm_pc = kPC;
        top.reuse_a_req = ra; top.reuse_b_req = rb;
        top.clk = 0; top.eval();
        ck(top.ready_0 && top.ready_1, tag);
        top.start_0 = 1; top.start_1 = 1;
        tick();
        top.start_0 = 0; top.start_1 = 0;
        bool d0 = false, d1 = false;
        for (int g = 0; g < 20000 && !(d0 && d1); ++g) {
            if (top.done_0) { d0 = true; ck(!top.err_0, tag); }
            if (top.done_1) { d1 = true; ck(!top.err_1, tag); }
            if (!(d0 && d1)) tick();
        }
        ck(d0 && d1, tag);
        tick();
        uint32_t words = (m * n + 1) / 2;
        for (uint32_t w = 0; w < words; ++w) {
            uint8_t rr0 = 0, rr1 = 0;
            uint64_t c0 = rd0(kPC + w * 8, rr0);
            uint64_t c1 = rd1(kPC + w * 8, rr1);
            ck(rr0 == 0 && rr1 == 0 && c0 == c1, tag);
        }
    };

    // Multi-format & residency parity
    for (uint32_t w = 0; w < 64; ++w) {
        preload_both(kPA + w * 8, 0x0201020102010201ULL + w);
        preload_both(kPB + w * 8, 0x0103010301030103ULL + w * 3);
        preload_both(kPC + w * 8, 0xDEADBEEFCAFEF00DULL);
    }
    run_both(8, 8, 16, 0, false, false, false, "int8_cold");
    uint32_t cy_cold = top.pmu_cy_1;

    preload_both(kPC, 0);
    run_both(8, 8, 16, 0, false, true, true, "int8_resident_ab");
    uint32_t cy_res = top.pmu_cy_1;
    ck(top.reuse_a_hit_1 && top.reuse_b_hit_1, "storamic A+B residency hit");
    ck(top.pmu_r_1 == 0 && cy_res < cy_cold, "storamic residency zero reads & fewer cycles");

    run_both(8, 8, 16, 1, false, false, false, "int4_cold");
    for (uint32_t w = 0; w < 32; ++w) {
        preload_both(kPA + w * 8, 0x3838383838383838ULL);
        preload_both(kPB + w * 8, 0x3c383c383c383c38ULL);
    }
    run_both(4, 4, 16, 3, false, false, false, "fp8_e4m3");

    for (uint32_t w = 0; w < 32; ++w) {
        preload_both(kPA + w * 8, 0x3c003c003c003c00ULL);
        preload_both(kPB + w * 8, 0x40003c0040003c00ULL);
        preload_both(kPC + w * 8, 0);
    }
    run_both(4, 4, 8, 5, false, false, false, "fp16_k0");
    run_both(4, 4, 8, 5, true,  false, false, "fp16_k1_accumulate");

    for (uint32_t w = 0; w < 32; ++w) {
        preload_both(kPA + w * 8, 0x3f803f803f803f80ULL);
        preload_both(kPB + w * 8, 0x40003f8040003f80ULL);
    }
    run_both(4, 4, 8, 6, false, false, false, "bf16");

    for (uint32_t w = 0; w < 32; ++w) {
        preload_both(kPA + w * 8, 0x3f8000003f800000ULL);
        preload_both(kPB + w * 8, 0x400000003f800000ULL);
    }
    run_both(4, 4, 4, 7, false, false, false, "fp32");

    ck(!top.leg1_ch_beats_nonzero, "storamic ch_r/w_beats stay zero");
    ck(top.leg0_ch0_r_beats > 0 && top.leg0_ch0_w_beats > 0, "gate-off ch_r/w_beats count beats");

    // ST-025 Save -> Power-Cut -> Restore of Weights in Storamic
    for (uint32_t w = 0; w < 16; ++w) {
        preload_both(kPA + w * 8, 0x0302010403020104ULL);
        preload_both(kPB + w * 8, 0x0506070805060708ULL);
        preload_both(kPC + w * 8, 0);
    }
    top.reuse_epoch = 2;
    run_both(4, 4, 16, 0, false, false, false, "pre_ckpt_int8");
    uint8_t rresp = 0;
    uint64_t saved_c0 = rd1(kPC, rresp);
    ck(rresp == 0 && saved_c0 != 0, "pre-ckpt C nonzero");

    top.sto_save = 1; tick(); top.sto_save = 0;
    for (int g = 0; g < 20000 && top.sto_save_busy; ++g) tick();
    ck(!top.sto_save_busy, "storamic save completed");

    top.sto_power_cut = 1;
    for (int i = 0; i < 4; ++i) tick();
    top.sto_power_cut = 0;
    for (int g = 0; g < 20000 && top.sto_save_busy; ++g) tick();
    uint64_t cut_val = rd1(kPB, rresp);
    ck(rresp == 0 && cut_val == 0, "power-cut cleared live Storamic RAM");

    wr1(kPC, 0xBAD0BAD0BAD0BAD0ULL);
    top.sto_restore = 1; tick(); top.sto_restore = 0;
    for (int g = 0; g < 20000 && (!top.sto_restore_done || top.sto_save_busy); ++g) tick();
    ck(top.sto_restore_done && !top.sto_save_busy, "storamic restore completed");

    top.reuse_epoch = 3;
    top.gemm_m = 4; top.gemm_n = 4; top.gemm_k = 16;
    top.gemm_lda = 16; top.gemm_ldb = 16; top.gemm_fmt = 0; top.gemm_acc = 0;
    top.reuse_a_req = 0; top.reuse_b_req = 0;
    top.start_1 = 1; tick(); top.start_1 = 0;
    for (int g = 0; g < 20000 && !top.done_1; ++g) tick();
    ck(top.done_1 && !top.err_1, "post-restore GEMM completed");
    tick();
    uint64_t post_c0 = rd1(kPC, rresp);
    ck(rresp == 0 && post_c0 == saved_c0, "post-restore C matches pre-cut C bit-for-bit");

    // Out-of-window SLVERR protection
    ck(wr1(kBase + kBytes, 0x123456789ABCDEF0ULL) == 2, "out-of-window write SLVERR");
    rd1(kBase + kBytes, rresp);
    ck(rresp == 2, "out-of-window read SLVERR");
    ck(rd1(kPC, rresp) == saved_c0 && rresp == 0, "in-window C preserved after SLVERR");

    top.final();
    if (errors) {
        std::fprintf(stderr, "FAIL tb_g6lc_ai_storamic_backend errors=%u checks=%u\n", errors, checks);
        return 1;
    }
    std::printf("PASS tb_g6lc_ai_storamic_backend checks=%u cold_cy=%u res_cy=%u\n",
                checks, cy_cold, cy_res);
    return 0;
}
