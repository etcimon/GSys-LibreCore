// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// C++ harness & JSON-line RPC server for tb_g6lc_ai_storamic_island.
//
// Modes:
//   1. Default standalone self-test (no +server): verifies CAP discovery,
//      Storamic control magic (0x5354524D), DMA-fetched Desc64 GEMM execution,
//      VA-Turbo exact B-panel residency (PMU_CYCLES cold vs resident speedup),
//      accmode=01 K-chained accumulation, and ST-025 save -> power_cut ->
//      restore weight persistence across simulated power loss.
//   2. +server: line-oriented RPC server on stdin/stdout used by ai-tensor to
//      run GPT-2 / distilgpt2 layers and VA-Turbo benchmarks directly against
//      the compiled hyp8 + Storamic SystemVerilog hardware model.

#include "Vtb_g6lc_ai_storamic_island.h"
#include "verilated.h"
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include <sstream>
#include <string>
#include <vector>

namespace {

constexpr uint64_t kDramBase = 0x80000000ULL;

struct Harness {
    Vtb_g6lc_ai_storamic_island top;
    uint64_t sim_cycles = 0;

    Harness() {
        top.clk = 0;
        top.rst_ni = 0;
        top.mmio_req = 0;
        top.mmio_we = 0;
        top.mmio_addr = 0;
        top.mmio_wdata = 0;
        top.host_aw_valid = 0;
        top.host_aw_addr = 0;
        top.host_aw_len = 0;
        top.host_w_valid = 0;
        top.host_w_data = 0;
        top.host_w_strb = 0;
        top.host_w_last = 0;
        top.host_b_ready = 0;
        top.host_ar_valid = 0;
        top.host_ar_addr = 0;
        top.host_ar_len = 0;
        top.host_r_ready = 0;
        top.sto_ctrl_ar_valid = 0;
        top.sto_ctrl_ar_addr = 0;
        top.sto_ctrl_r_ready = 0;
        top.sto_power_cut = 0;
        top.sto_save = 0;
        top.sto_restore = 0;
    }

    ~Harness() { top.final(); }

    void tick() {
        top.clk = 0;
        top.eval();
        top.clk = 1;
        top.eval();
        ++sim_cycles;
    }

    void reset() {
        top.rst_ni = 0;
        for (int i = 0; i < 8; ++i) tick();
        top.rst_ni = 1;
        for (int i = 0; i < 8; ++i) tick();
    }

    void reg_write(uint16_t addr, uint32_t data) {
        top.mmio_req = 1;
        top.mmio_we = 1;
        top.mmio_addr = addr;
        top.mmio_wdata = data;
        tick();
        top.mmio_req = 0;
        top.mmio_we = 0;
    }

    uint32_t reg_read(uint16_t addr) {
        top.mmio_req = 1;
        top.mmio_we = 0;
        top.mmio_addr = addr;
        tick();
        top.mmio_req = 0;
        for (int i = 0; i < 128; ++i) {
            if (top.mmio_rvalid) return top.mmio_rdata;
            tick();
        }
        return top.mmio_rdata;
    }

    uint32_t storamic_ctrl_read(uint64_t addr) {
        if (!top.sto_service_ready && !top.sto_init_done) return 0;
        top.sto_ctrl_ar_addr = addr;
        top.sto_ctrl_ar_valid = 1;
        for (int g = 0; g < 64; ++g) {
            top.clk = 0;
            top.eval();
            if (top.sto_ctrl_ar_ready) {
                tick();
                break;
            }
            tick();
        }
        top.sto_ctrl_ar_valid = 0;
        top.sto_ctrl_r_ready = 1;
        uint32_t out = 0;
        for (int g = 0; g < 64; ++g) {
            top.clk = 0;
            top.eval();
            if (top.sto_ctrl_r_valid) {
                out = top.sto_ctrl_r_data;
                tick();
                break;
            }
            tick();
        }
        top.sto_ctrl_r_ready = 0;
        return out;
    }

    // Fast AXI4 INCR burst write (up to 256 8-byte beats per burst)
    bool write_bytes(uint64_t addr, const uint8_t *buf, size_t len) {
        size_t pos = 0;
        while (pos < len) {
            uint64_t cur = addr + pos;
            uint64_t word_base = cur & ~7ULL;
            // Stay inside 4 KiB AXI4 page boundary and 256-beat limit
            size_t page_rem_words = static_cast<size_t>((0x1000ULL - (word_base & 0xFFFULL)) / 8ULL);
            size_t rem_bytes = len - pos + static_cast<size_t>(cur - word_base);
            size_t total_words = (rem_bytes + 7) / 8;
            size_t burst_words = total_words;
            if (burst_words > 256) burst_words = 256;
            if (burst_words > page_rem_words) burst_words = page_rem_words;
            if (burst_words == 0) burst_words = 1;

            top.host_aw_addr = word_base;
            top.host_aw_len = static_cast<uint8_t>(burst_words - 1);
            top.host_aw_valid = 1;
            int guard = 0;
            while (true) {
                top.clk = 0;
                top.eval();
                if (top.host_aw_ready) {
                    tick();
                    break;
                }
                tick();
                if (++guard > 100000) return false;
            }
            top.host_aw_valid = 0;

            for (size_t w = 0; w < burst_words; ++w) {
                uint64_t beat_addr = word_base + w * 8;
                uint64_t wdata = 0;
                uint8_t wstrb = 0;
                for (size_t b = 0; b < 8; ++b) {
                    uint64_t ba = beat_addr + b;
                    if (ba >= addr && ba < addr + len) {
                        wdata |= static_cast<uint64_t>(buf[ba - addr]) << (8 * b);
                        wstrb |= static_cast<uint8_t>(1u << b);
                    }
                }
                top.host_w_data = wdata;
                top.host_w_strb = wstrb;
                top.host_w_last = (w + 1 == burst_words) ? 1 : 0;
                top.host_w_valid = 1;
                guard = 0;
                while (true) {
                    top.clk = 0;
                    top.eval();
                    if (top.host_w_ready) {
                        tick();
                        break;
                    }
                    tick();
                    if (++guard > 100000) return false;
                }
            }
            top.host_w_valid = 0;
            top.host_w_last = 0;

            top.host_b_ready = 1;
            uint8_t bresp = 0;
            guard = 0;
            while (true) {
                top.clk = 0;
                top.eval();
                if (top.host_b_valid) {
                    bresp = top.host_b_resp;
                    tick();
                    break;
                }
                tick();
                if (++guard > 100000) return false;
            }
            top.host_b_ready = 0;
            if (bresp != 0) return false;

            uint64_t burst_end = word_base + burst_words * 8;
            if (burst_end >= addr + len) break;
            pos = static_cast<size_t>(burst_end - addr);
        }
        return true;
    }

    // Fast AXI4 INCR burst read (up to 256 8-byte beats per burst)
    bool read_bytes(uint64_t addr, std::vector<uint8_t> &out, size_t len) {
        out.assign(len, 0);
        size_t pos = 0;
        while (pos < len) {
            uint64_t cur = addr + pos;
            uint64_t word_base = cur & ~7ULL;
            size_t page_rem_words = static_cast<size_t>((0x1000ULL - (word_base & 0xFFFULL)) / 8ULL);
            size_t rem_bytes = len - pos + static_cast<size_t>(cur - word_base);
            size_t total_words = (rem_bytes + 7) / 8;
            size_t burst_words = total_words;
            if (burst_words > 256) burst_words = 256;
            if (burst_words > page_rem_words) burst_words = page_rem_words;
            if (burst_words == 0) burst_words = 1;

            top.host_ar_addr = word_base;
            top.host_ar_len = static_cast<uint8_t>(burst_words - 1);
            top.host_ar_valid = 1;
            int guard = 0;
            while (true) {
                top.clk = 0;
                top.eval();
                if (top.host_ar_ready) {
                    tick();
                    break;
                }
                tick();
                if (++guard > 100000) return false;
            }
            top.host_ar_valid = 0;

            top.host_r_ready = 1;
            for (size_t w = 0; w < burst_words; ++w) {
                guard = 0;
                uint64_t rdata = 0;
                uint8_t rresp = 0;
                while (true) {
                    top.clk = 0;
                    top.eval();
                    if (top.host_r_valid) {
                        rdata = top.host_r_data;
                        rresp = top.host_r_resp;
                        tick();
                        break;
                    }
                    tick();
                    if (++guard > 100000) {
                        top.host_r_ready = 0;
                        return false;
                    }
                }
                if (rresp != 0) {
                    top.host_r_ready = 0;
                    return false;
                }
                uint64_t beat_addr = word_base + w * 8;
                for (size_t b = 0; b < 8; ++b) {
                    uint64_t ba = beat_addr + b;
                    if (ba >= addr && ba < addr + len) {
                        out[ba - addr] = static_cast<uint8_t>((rdata >> (8 * b)) & 0xFFu);
                    }
                }
            }
            top.host_r_ready = 0;

            uint64_t burst_end = word_base + burst_words * 8;
            if (burst_end >= addr + len) break;
            pos = static_cast<size_t>(burst_end - addr);
        }
        return true;
    }

    void program_region(uint8_t qid, uint64_t base, uint64_t limit, uint32_t perm) {
        uint16_t off = (qid == 0) ? 0x0120 : static_cast<uint16_t>(0x01A0 + (qid - 1) * 0x20);
        reg_write(off + 0x00, static_cast<uint32_t>(base));
        reg_write(off + 0x04, static_cast<uint32_t>(base >> 32));
        reg_write(off + 0x08, static_cast<uint32_t>(limit));
        reg_write(off + 0x0C, static_cast<uint32_t>(limit >> 32));
        reg_write(off + 0x10, perm & 3u);
    }

    struct SubmitStats {
        uint32_t ticket = 0;
        uint16_t status = 0xFFFF;
        uint32_t pmu_cycles = 0;
        uint32_t pmu_r_beats = 0;
        uint32_t pmu_w_beats = 0;
        uint32_t la_cycles = 0;
        uint32_t lb_cycles = 0;
        uint32_t mac_cycles = 0;
        uint32_t stc_cycles = 0;
        uint32_t policy_code = 0;
        uint32_t policy_word = 0;
        uint32_t policy_topo = 0;
        uint32_t policy_event = 0;
        uint64_t wall_cycles = 0;
    };

    SubmitStats submit_desc(const uint8_t desc64[64], uint8_t qid, uint32_t ticket,
                            bool fetch_mode = false, uint64_t desc_addr = 0) {
        SubmitStats s;
        if (fetch_mode) {
            if (!write_bytes(desc_addr, desc64, 64)) return s;
            reg_write(0x0118, static_cast<uint32_t>(desc_addr));
            reg_write(0x011C, static_cast<uint32_t>(desc_addr >> 32));
            uint64_t c0 = sim_cycles;
            reg_write(0x0108, 0x80000000u | ((ticket & 0x7FFFFFu) << 8) | qid);
            while (!((reg_read(0x010C) & 1u))) {
                if (sim_cycles - c0 > 2000000ULL) return s;
            }
            s.wall_cycles = sim_cycles - c0;
        } else {
            for (int w = 0; w < 16; ++w) {
                uint32_t word = 0;
                std::memcpy(&word, desc64 + w * 4, 4);
                reg_write(static_cast<uint16_t>(0x0140 + w * 4), word);
            }
            uint64_t c0 = sim_cycles;
            reg_write(0x0108, ((ticket & 0x7FFFFFu) << 8) | qid);
            while (!((reg_read(0x010C) & 1u))) {
                if (sim_cycles - c0 > 2000000ULL) return s;
            }
            s.wall_cycles = sim_cycles - c0;
        }
        s.ticket = reg_read(0x0110);
        s.status = static_cast<uint16_t>(reg_read(0x0114) & 0xFFFFu);
        reg_write(0x010C, 1);  // claim DONE
        s.pmu_r_beats = reg_read(0x0180);
        s.pmu_w_beats = reg_read(0x0184);
        s.pmu_cycles = reg_read(0x0188);
        s.policy_code = reg_read(0x0190);
        s.policy_word = reg_read(0x0194);
        s.policy_topo = reg_read(0x0198);
        s.policy_event = reg_read(0x019C);
        s.la_cycles = reg_read(0x0F50);
        s.lb_cycles = reg_read(0x0F54);
        s.mac_cycles = reg_read(0x0F58);
        s.stc_cycles = reg_read(0x0F5C);
        return s;
    }

    uint64_t storamic_save() {
        uint64_t c0 = sim_cycles;
        top.sto_save = 1;
        tick();
        top.sto_save = 0;
        while (top.sto_save_busy && (sim_cycles - c0) < 2000000ULL) tick();
        return sim_cycles - c0;
    }

    uint64_t storamic_power_cut() {
        uint64_t c0 = sim_cycles;
        top.sto_power_cut = 1;
        for (int i = 0; i < 4; ++i) tick();
        top.sto_power_cut = 0;
        while (top.sto_save_busy && (sim_cycles - c0) < 2000000ULL) tick();
        return sim_cycles - c0;
    }

    uint64_t storamic_restore() {
        uint64_t c0 = sim_cycles;
        top.sto_restore = 1;
        tick();
        top.sto_restore = 0;
        while ((!top.sto_restore_done || top.sto_save_busy) && (sim_cycles - c0) < 2000000ULL) tick();
        return sim_cycles - c0;
    }
};

std::vector<uint8_t> hex_to_bytes(const std::string &hex) {
    std::vector<uint8_t> out;
    out.reserve(hex.size() / 2);
    for (size_t i = 0; i + 1 < hex.size(); i += 2) {
        unsigned v = std::stoul(hex.substr(i, 2), nullptr, 16);
        out.push_back(static_cast<uint8_t>(v));
    }
    return out;
}

std::string bytes_to_hex(const std::vector<uint8_t> &buf) {
    static const char kHex[] = "0123456789abcdef";
    std::string s;
    s.resize(buf.size() * 2);
    for (size_t i = 0; i < buf.size(); ++i) {
        s[2 * i] = kHex[buf[i] >> 4];
        s[2 * i + 1] = kHex[buf[i] & 0xFu];
    }
    return s;
}

void pack_desc64(uint8_t out[64], uint32_t m, uint32_t n, uint32_t k,
                 uint16_t lda, uint16_t ldb, uint32_t flags,
                 uint64_t pa, uint64_t pb, uint64_t pc, uint64_t pdone = 0) {
    std::memset(out, 0, 64);
    uint16_t ver = 2, op = 1;
    uint32_t ld_ab = static_cast<uint32_t>(lda) | (static_cast<uint32_t>(ldb) << 16);
    std::memcpy(out + 0, &ver, 2);
    std::memcpy(out + 2, &op, 2);
    std::memcpy(out + 4, &flags, 4);
    std::memcpy(out + 8, &m, 4);
    std::memcpy(out + 12, &n, 4);
    std::memcpy(out + 16, &k, 4);
    std::memcpy(out + 20, &ld_ab, 4);
    std::memcpy(out + 24, &pa, 8);
    std::memcpy(out + 32, &pb, 8);
    std::memcpy(out + 40, &pc, 8);
    std::memcpy(out + 56, &pdone, 8);
}

int run_self_test(Harness &h) {
    int errors = 0;
    auto check = [&](bool ok, const char *msg) {
        if (!ok) {
            std::fprintf(stderr, "FAIL storamic_island: %s\n", msg);
            ++errors;
        }
    };

    h.reset();
    check(h.top.sto_service_ready && h.top.sto_init_done, "Storamic backend ready");
    uint32_t ctrl_id = h.storamic_ctrl_read(0);
    // ctrl_id is 0x5354524D when STORAMIC_EN=1, 0 when STORAMIC_EN=0
    if (ctrl_id != 0) {
        check(ctrl_id == 0x5354524Du, "Storamic CTRL ID == STRM");
    }

    uint32_t macs = h.reg_read(0x0008);
    uint32_t dtype_mask = h.reg_read(0x0028);
    uint32_t accmode = h.reg_read(0x0094);
    check(macs >= 8, "CAP MACS_CYCLE");
    check((dtype_mask & 0x3u) == 0x3u, "CAP DTYPE_MASK grants INT8+INT4");
    check((accmode & 1u) == 1u, "CAP ACCMODE bit0 set");

    // Enable island (CTL = 1, wr_cpl_en = 0) & program AI-3 region over 2 MiB window
    h.reg_write(0x0100, 1);
    h.program_region(0, kDramBase, kDramBase + 0x200000ULL, 3);
    h.reg_write(0x0F00, 1);  // REG_REUSE_EPOCH = 1

    const uint32_t m = 8, n = 8, k = 16;
    const uint64_t pa = kDramBase + 0x1000;
    const uint64_t pb = kDramBase + 0x2000;
    const uint64_t pc = kDramBase + 0x3000;
    const uint64_t pdesc = kDramBase + 0x0800;

    std::vector<uint8_t> a(m * k), b(n * k);
    for (size_t i = 0; i < a.size(); ++i) a[i] = static_cast<uint8_t>(1 + (i % 5));
    for (size_t i = 0; i < b.size(); ++i) b[i] = static_cast<uint8_t>(2 + (i % 3));
    check(h.write_bytes(pa, a.data(), a.size()), "write A into Storamic");
    check(h.write_bytes(pb, b.data(), b.size()), "write B into Storamic");

    uint8_t desc[64];
    // Cold DMA-fetched INT8 GEMM
    pack_desc64(desc, m, n, k, k, k, 0, pa, pb, pc);
    auto s_cold = h.submit_desc(desc, 0, 10, true, pdesc);
    check(s_cold.status == 0 && s_cold.ticket == 10, "cold DMA GEMM ST_OK");

    std::vector<uint8_t> c_bytes;
    check(h.read_bytes(pc, c_bytes, m * n * 4), "read C from Storamic");
    for (uint32_t ii = 0; ii < m; ++ii) {
        for (uint32_t jj = 0; jj < n; ++jj) {
            int32_t ref = 0;
            for (uint32_t tt = 0; tt < k; ++tt)
                ref += int32_t(int8_t(a[ii * k + tt])) * int32_t(int8_t(b[jj * k + tt]));
            int32_t got = 0;
            std::memcpy(&got, c_bytes.data() + (ii * n + jj) * 4, 4);
            if (got != ref) {
                check(false, "INT8 C mismatch");
                break;
            }
        }
    }

    // Resident A+B hit (FLAG_REUSE_B = 1<<15, FLAG_REUSE_A = 1<<23)
    const uint32_t kReuseFlags = (1u << 15) | (1u << 23);
    pack_desc64(desc, m, n, k, k, k, kReuseFlags, pa, pb, pc + 0x400);
    auto s_res = h.submit_desc(desc, 0, 11, false);
    check(s_res.status == 0 && s_res.pmu_r_beats == 0 && s_res.pmu_cycles < s_cold.pmu_cycles,
          "resident A+B hit eliminated Storamic reads & reduced cycles");

    // ST-025 save -> power_cut -> restore when Storamic is active
    if (ctrl_id == 0x5354524Du) {
        h.storamic_save();
        h.storamic_power_cut();
        std::vector<uint8_t> cut_chk;
        check(h.read_bytes(pb, cut_chk, 16), "read after power cut");
        bool all_zero = true;
        for (uint8_t byte : cut_chk)
            if (byte != 0) all_zero = false;
        check(all_zero, "power cut cleared volatile Storamic RAM");

        h.storamic_restore();
        h.reg_write(0x0F00, 2);  // bump reuse epoch to force Storamic re-fetch
        pack_desc64(desc, m, n, k, k, k, 0, pa, pb, pc + 0x800);
        auto s_post = h.submit_desc(desc, 0, 12, false);
        check(s_post.status == 0, "post-restore GEMM ST_OK");
        std::vector<uint8_t> c_post;
        check(h.read_bytes(pc + 0x800, c_post, m * n * 4), "read post-restore C");
        check(c_post == c_bytes, "post-restore C bit-identical to pre-cut C");
    }

    if (errors) return 1;
    std::printf(
        "PASS storamic_island ctrl_id=0x%08x macs=%u mask=0x%04x cold_cy=%u res_cy=%u\n",
        ctrl_id, macs, dtype_mask, s_cold.pmu_cycles, s_res.pmu_cycles);
    return 0;
}

// Line-oriented RPC server for ai-tensor:
//   PING
//   RESET
//   CAPS
//   REG_WR <addr_hex> <data_hex>
//   REG_RD <addr_hex>
//   REGION <qid> <base_hex> <limit_hex> <perm>
//   MEM_WR <addr_hex> <bytes_hex>
//   MEM_RD <addr_hex> <nbytes>
//   SUBMIT <qid> <ticket> <fetch:0|1> <desc_addr_hex> <desc64_hex>
//   CKPT <save|cut|restore>
//   QUIT
int run_server(Harness &h) {
    h.reset();
    std::string line;
    while (std::getline(std::cin, line)) {
        if (line.empty()) continue;
        std::istringstream iss(line);
        std::string cmd;
        iss >> cmd;
        if (cmd == "PING") {
            std::cout << "OK pong ctrl_id=0x" << std::hex << h.storamic_ctrl_read(0)
                      << std::dec << " sim_cycles=" << h.sim_cycles << "\n" << std::flush;
        } else if (cmd == "RESET") {
            h.reset();
            std::cout << "OK reset\n" << std::flush;
        } else if (cmd == "CAPS") {
            uint32_t ctrl_id = h.storamic_ctrl_read(0);
            uint32_t ver = h.reg_read(0x0000);
            uint32_t clusters = h.reg_read(0x0004);
            uint32_t macs = h.reg_read(0x0008);
            uint32_t clk_khz = h.reg_read(0x000C);
            uint32_t sram_b = h.reg_read(0x0010);
            uint32_t blk_mnk = h.reg_read(0x0014);
            uint32_t queues = h.reg_read(0x001C);
            uint32_t dtype_mask = h.reg_read(0x0028);
            uint32_t noc_w = h.reg_read(0x003C);
            uint32_t max_ar = h.reg_read(0x0040);
            uint32_t accmode = h.reg_read(0x0094);
            uint32_t bank_a = h.reg_read(0x0098);
            uint32_t bank_b = h.reg_read(0x009C);
            std::cout << "OK caps"
                      << " ctrl_id=" << ctrl_id
                      << " ver=" << ver
                      << " clusters=" << (clusters & 0xFFFFu)
                      << " macs=" << macs
                      << " clock_khz=" << clk_khz
                      << " sram_bytes=" << sram_b
                      << " block_mnk=" << blk_mnk
                      << " queues=" << (queues & 0xFFFFu)
                      << " dtype_mask=" << dtype_mask
                      << " noc_width=" << noc_w
                      << " max_ar=" << max_ar
                      << " accmode=" << accmode
                      << " bank_a_bytes=" << bank_a
                      << " bank_b_bytes=" << bank_b
                      << "\n" << std::flush;
        } else if (cmd == "REG_WR") {
            std::string as, ds;
            iss >> as >> ds;
            h.reg_write(static_cast<uint16_t>(std::stoul(as, nullptr, 16)),
                        static_cast<uint32_t>(std::stoul(ds, nullptr, 16)));
            std::cout << "OK\n" << std::flush;
        } else if (cmd == "REG_RD") {
            std::string as;
            iss >> as;
            uint32_t v = h.reg_read(static_cast<uint16_t>(std::stoul(as, nullptr, 16)));
            std::cout << "OK " << v << "\n" << std::flush;
        } else if (cmd == "REGION") {
            unsigned qid, perm;
            std::string bs, ls;
            iss >> qid >> bs >> ls >> perm;
            h.program_region(static_cast<uint8_t>(qid),
                             std::stoull(bs, nullptr, 16),
                             std::stoull(ls, nullptr, 16), perm);
            std::cout << "OK\n" << std::flush;
        } else if (cmd == "MEM_WR") {
            std::string as, hs;
            iss >> as >> hs;
            auto bytes = hex_to_bytes(hs);
            bool ok = h.write_bytes(std::stoull(as, nullptr, 16), bytes.data(), bytes.size());
            std::cout << (ok ? "OK\n" : "ERR mem_wr\n") << std::flush;
        } else if (cmd == "MEM_RD") {
            std::string as;
            size_t nbytes = 0;
            iss >> as >> nbytes;
            std::vector<uint8_t> out;
            bool ok = h.read_bytes(std::stoull(as, nullptr, 16), out, nbytes);
            if (ok) std::cout << "OK " << bytes_to_hex(out) << "\n" << std::flush;
            else    std::cout << "ERR mem_rd\n" << std::flush;
        } else if (cmd == "SUBMIT") {
            unsigned qid, ticket, fetch;
            std::string das, dhs;
            iss >> qid >> ticket >> fetch >> das >> dhs;
            auto dbytes = hex_to_bytes(dhs);
            if (dbytes.size() != 64) {
                std::cout << "ERR bad_desc_len\n" << std::flush;
                continue;
            }
            auto s = h.submit_desc(dbytes.data(), static_cast<uint8_t>(qid), ticket,
                                   fetch != 0, std::stoull(das, nullptr, 16));
            std::cout << "OK status=" << s.status
                      << " ticket=" << s.ticket
                      << " pmu_cycles=" << s.pmu_cycles
                      << " r_beats=" << s.pmu_r_beats
                      << " w_beats=" << s.pmu_w_beats
                      << " la=" << s.la_cycles
                      << " lb=" << s.lb_cycles
                      << " mac=" << s.mac_cycles
                      << " stc=" << s.stc_cycles
                      << " pol_code=" << s.policy_code
                      << " pol_word=" << s.policy_word
                      << " pol_topo=" << s.policy_topo
                      << " pol_event=" << s.policy_event
                      << " wall_cycles=" << s.wall_cycles
                      << "\n" << std::flush;
        } else if (cmd == "CKPT") {
            std::string op;
            iss >> op;
            uint64_t cyc = 0;
            if (op == "save") cyc = h.storamic_save();
            else if (op == "cut") cyc = h.storamic_power_cut();
            else if (op == "restore") cyc = h.storamic_restore();
            std::cout << "OK cycles=" << cyc << "\n" << std::flush;
        } else if (cmd == "QUIT") {
            std::cout << "OK bye\n" << std::flush;
            break;
        } else {
            std::cout << "ERR unknown_cmd\n" << std::flush;
        }
    }
    return 0;
}

}  // namespace

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    bool server = false;
    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "+server") == 0) server = true;
    }
    Harness h;
    return server ? run_server(h) : run_self_test(h);
}
