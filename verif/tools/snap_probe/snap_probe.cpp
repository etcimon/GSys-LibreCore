// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// snap_probe — restore a --savable Verilator snapshot into a fresh process
// and probe the post-restore state of the debug/DTM transport.
//
// Motivation: a DTM transaction can be in flight when a snapshot is taken.
// The resumed process builds a new dtm_t that never issued that transaction,
// so stale request/response state left in the design corrupts the DMI stream.
// Observed failure: fesvr dtm_t::producer_thread() assert
// "DM_HARTINFO_NSCRATCH > 0" ~15 cycles after restore, because the HARTINFO
// read returns another register's data (nscratch field reads as 0).
//
// This tool reproduces the crash deterministically and can optionally drop
// the in-flight transport state (--reset-dmi) to validate a fix before it
// lands in the testbench.
//
// Targets the g6lc_testharness model family (hyp8 MC/smt2 --savable builds).
// The probed leaf names follow corev_apu/riscv-dbg: dm_top ->
// spill_register -> dm_csrs -> fifo_v2 -> fifo_v3. Adapt the SNAP_* macros
// below for other tops or flat (non-partitioned) emissions.

#include <cstdio>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <csignal>

// The generated model headers are public, but verilated_save.h keeps its
// stream position members protected; the hack is scoped to these includes.
#define private public
#define protected public
#include "verilated.h"
#include "verilated_save.h"
#ifndef SNAP_MODEL_HDR
#define SNAP_MODEL_HDR "Vg6lc_testharness.h"
#endif
#ifndef SNAP_SYMS_HDR
#define SNAP_SYMS_HDR "Vg6lc_testharness__Syms.h"
#endif
#include SNAP_MODEL_HDR
#include SNAP_SYMS_HDR
#undef private
#undef protected

// ---------------------------------------------------------------------------
// Model adaptation knobs. Defaults match the partitioned hyp8 build where the
// top module is emitted as its own class and dm_top state is reachable through
// top->g6lc_testharness->__PVT__i_dm_top__DOT__*.
//
// Flat builds instead expose the same leaves on top->rootp as
// g6lc_testharness__DOT__i_dm_top__DOT__* (no __PVT__ prefix). Compile with
// -DSNAP_FLAT and, if the generated spelling differs, override
// SNAP_ROOT_EXPR / SNAP_DM_PREFIX.
// ---------------------------------------------------------------------------
#ifndef SNAP_MODEL
#define SNAP_MODEL Vg6lc_testharness
#endif
#ifndef SNAP_FLAT
#define SNAP_ROOT_EXPR (top->g6lc_testharness)
#define SNAP_DM_PREFIX __PVT__i_dm_top__DOT__
#define SNAP_TOP_PREFIX __PVT__
#else
#define SNAP_ROOT_EXPR (top->rootp)
#define SNAP_DM_PREFIX g6lc_testharness__DOT__i_dm_top__DOT__
#define SNAP_TOP_PREFIX g6lc_testharness__DOT__
#endif

#define SNAP_CAT_I(a, b) a##b
#define SNAP_CAT(a, b) SNAP_CAT_I(a, b)
// DM(): state inside the dm_top instance. TOP(): members at g6lc_testharness
// scope (SimDTM DPI registers, debug_resp_* ports) that carry no i_dm_top
// prefix.
#define DM(root, leaf) ((root)->SNAP_CAT(SNAP_DM_PREFIX, leaf))
#define TOP(root, leaf) ((root)->SNAP_CAT(SNAP_TOP_PREFIX, leaf))

// ---------------------------------------------------------------------------
// DMI address decode (corev_apu/riscv-dbg/src/dm_pkg.sv dm_csr_e).
// ---------------------------------------------------------------------------
static const char* dmi_name(unsigned a) {
  static char buf[16];
  if (a >= 0x04 && a <= 0x0f) { std::snprintf(buf, sizeof buf, "Data%u", a - 0x04); return buf; }
  if (a >= 0x20 && a <= 0x2f) { std::snprintf(buf, sizeof buf, "ProgBuf%u", a - 0x20); return buf; }
  if (a >= 0x39 && a <= 0x3f) { std::snprintf(buf, sizeof buf, "SB%u", a - 0x39); return buf; }
  switch (a) {
    case 0x10: return "DMControl";
    case 0x11: return "DMStatus";
    case 0x12: return "Hartinfo";
    case 0x13: return "HaltSum1";
    case 0x14: return "HAWindowSel";
    case 0x15: return "HAWindow";
    case 0x16: return "AbstractCS";
    case 0x17: return "Command";
    case 0x18: return "AbstractAuto";
    case 0x19: case 0x1a: case 0x1b: case 0x1c: return "DevTreeAddr";
    case 0x1d: return "NextDM";
    case 0x30: return "AuthData";
    case 0x34: return "HaltSum2";
    case 0x35: return "HaltSum3";
    case 0x37: return "SBAddress3";
    case 0x38: return "SBCS";
    case 0x40: return "HaltSum0";
    default:   { std::snprintf(buf, sizeof buf, "?0x%02x", a); return buf; }
  }
}

static const char* dmi_op_name(unsigned op) {
  switch (op) { case 0: return "NOP"; case 1: return "R"; case 2: return "W"; default: return "?"; }
}

// ---------------------------------------------------------------------------
// DMI transport state. req_q is the 41-bit packed dmi_req_t
// {addr[6:0], op[1:0], data[31:0]} accepted one cycle before its response is
// pushed into the resp FIFO; the spills are the rank-4 cut registers between
// dm_top and dm_csrs.
// ---------------------------------------------------------------------------
struct DmiSnap {
  uint64_t reqq, rspq;
  uint64_t rq_a, rq_b, rs_a, rs_b;
  uint64_t rq_af, rq_bf, rs_af, rs_bf;
  unsigned rp, wp, cnt;
  uint64_t fifo;
  uint32_t dmctl;
  unsigned reqv, dmc, drv, drdy, dresv, dresrdy, sresrdy;
  unsigned hartsel;
  // Comb/next-state members. --savable serializes every class member, so
  // these hold save-time values until the first eval recomputes them; a
  // stale *_n committed by the first posedge is the suspected corruption
  // vector for the phantom FIFO entry.
  unsigned pop, gate, wpn, rpn, cntn;
  uint64_t memn;
  uint32_t rbits_addr, rbits_op, rbits_data;
};

static DmiSnap read_dmi(SNAP_MODEL* top) {
  auto& r = *SNAP_ROOT_EXPR;
  DmiSnap s{};
  s.reqq  = (uint64_t)DM(&r, i_dm_csrs__DOT__req_q);
  s.rspq  = (uint64_t)DM(&r, i_dm_csrs__DOT__resp_queue_data);
  s.rq_a  = (uint64_t)DM(&r, i_dmi_req_spill__DOT__spill_register_flushable_i__DOT__gen_spill_reg__DOT__a_data_q);
  s.rq_b  = (uint64_t)DM(&r, i_dmi_req_spill__DOT__spill_register_flushable_i__DOT__gen_spill_reg__DOT__b_data_q);
  s.rs_a  = (uint64_t)DM(&r, i_dmi_resp_spill__DOT__spill_register_flushable_i__DOT__gen_spill_reg__DOT__a_data_q);
  s.rs_b  = (uint64_t)DM(&r, i_dmi_resp_spill__DOT__spill_register_flushable_i__DOT__gen_spill_reg__DOT__b_data_q);
  s.rq_af = (uint64_t)DM(&r, i_dmi_req_spill__DOT__spill_register_flushable_i__DOT__gen_spill_reg__DOT__a_full_q);
  s.rq_bf = (uint64_t)DM(&r, i_dmi_req_spill__DOT__spill_register_flushable_i__DOT__gen_spill_reg__DOT__b_full_q);
  s.rs_af = (uint64_t)DM(&r, i_dmi_resp_spill__DOT__spill_register_flushable_i__DOT__gen_spill_reg__DOT__a_full_q);
  s.rs_bf = (uint64_t)DM(&r, i_dmi_resp_spill__DOT__spill_register_flushable_i__DOT__gen_spill_reg__DOT__b_full_q);
  s.rp    = (unsigned)DM(&r, i_dm_csrs__DOT__i_fifo__DOT__i_fifo_v3__DOT__read_pointer_q);
  s.wp    = (unsigned)DM(&r, i_dm_csrs__DOT__i_fifo__DOT__i_fifo_v3__DOT__write_pointer_q);
  s.cnt   = (unsigned)DM(&r, i_dm_csrs__DOT__i_fifo__DOT__i_fifo_v3__DOT__status_cnt_q);
  s.fifo  = (uint64_t)DM(&r, i_dm_csrs__DOT__i_fifo__DOT__i_fifo_v3__DOT__mem_q);
  s.dmctl = (uint32_t)DM(&r, i_dm_csrs__DOT__dmcontrol_q);
  s.reqv  = (unsigned)DM(&r, i_dm_csrs__DOT__req_v_q);
  s.dmc   = (unsigned)DM(&r, dmi_req_valid_c);
  s.drv   = (unsigned)TOP(&r, genblk3__DOT__i_SimDTM__DOT_____05Fdebug_req_valid);
  s.drdy  = (unsigned)TOP(&r, genblk3__DOT__i_SimDTM__DOT_____05Fdebug_req_ready);
  s.dresv = (unsigned)TOP(&r, debug_resp_valid);
  s.dresrdy = (unsigned)TOP(&r, debug_resp_ready);
  s.sresrdy = (unsigned)TOP(&r, genblk3__DOT__i_SimDTM__DOT_____05Fdebug_resp_ready);
  s.hartsel = (unsigned)DM(&r, hartsel);
  s.pop   = (unsigned)DM(&r, i_dm_csrs__DOT__resp_queue_pop);
  s.gate  = (unsigned)DM(&r, i_dm_csrs__DOT__i_fifo__DOT__i_fifo_v3__DOT__gate_clock);
  s.wpn   = (unsigned)DM(&r, i_dm_csrs__DOT__i_fifo__DOT__i_fifo_v3__DOT__write_pointer_n);
  s.rpn   = (unsigned)DM(&r, i_dm_csrs__DOT__i_fifo__DOT__i_fifo_v3__DOT__read_pointer_n);
  s.cntn  = (unsigned)DM(&r, i_dm_csrs__DOT__i_fifo__DOT__i_fifo_v3__DOT__status_cnt_n);
  s.memn  = (uint64_t)DM(&r, i_dm_csrs__DOT__i_fifo__DOT__i_fifo_v3__DOT__mem_n);
  s.rbits_addr = (uint32_t)TOP(&r, genblk3__DOT__i_SimDTM__DOT_____05Fdebug_req_bits_addr);
  s.rbits_op   = (uint32_t)TOP(&r, genblk3__DOT__i_SimDTM__DOT_____05Fdebug_req_bits_op);
  s.rbits_data = (uint32_t)TOP(&r, genblk3__DOT__i_SimDTM__DOT_____05Fdebug_req_bits_data);
  return s;
}

static void print_dmi(const char* tag, uint64_t mt, int half, const DmiSnap& s) {
  const unsigned a = (unsigned)((s.reqq >> 34) & 0x7f);
  const unsigned o = (unsigned)((s.reqq >> 32) & 3);
  std::fprintf(stderr,
      "[dm %s t=%llu.%d] dmctl=0x%08x hs=%u reqv=%u dmc=%u drv=%u drdy=%u "
      "dresv=%u dresrdy=%u sresrdy=%u reqq=0x%llx(%s %s 0x%08llx) rspq=0x%llx "
      "rqA=0x%llx rqB=0x%llx rsA=0x%llx rsB=0x%llx "
      "rqAf%llu rqBf%llu rsAf%llu rsBf%llu fifo{rp%u wp%u c%u m%llx} "
      "n{rp%u wp%u c%u m%llx} pop%u gate%u rbits{a%02x o%x d%08x}\n",
      tag, (unsigned long long)mt, half, s.dmctl, s.hartsel, s.reqv, s.dmc,
      s.drv, s.drdy, s.dresv, s.dresrdy, s.sresrdy,
      (unsigned long long)s.reqq, dmi_name(a), dmi_op_name(o),
      (unsigned long long)(s.reqq & 0xffffffffULL),
      (unsigned long long)s.rspq,
      (unsigned long long)s.rq_a, (unsigned long long)s.rq_b,
      (unsigned long long)s.rs_a, (unsigned long long)s.rs_b,
      (unsigned long long)s.rq_af, (unsigned long long)s.rq_bf,
      (unsigned long long)s.rs_af, (unsigned long long)s.rs_bf,
      s.rp, s.wp, s.cnt, (unsigned long long)s.fifo,
      s.rpn, s.wpn, s.cntn, (unsigned long long)s.memn, s.pop, s.gate,
      s.rbits_addr & 0xff, s.rbits_op, s.rbits_data);
  std::fflush(stderr);
}

// Drop every piece of in-flight DMI transport state so the resumed dtm_t
// starts from the same empty-transport condition as a cold boot. CSR storage
// that the host rewrites anyway (dmcontrol session bits, progbuf, data,
// sb*) is preserved; only handshake/queue state is cleared.
static void reset_dmi_transport(SNAP_MODEL* top) {
  auto& r = *SNAP_ROOT_EXPR;
  // Pending accepted request and its decode (stops resp_queue_push).
  DM(&r, i_dm_csrs__DOT__req_v_q) = 0;
  DM(&r, i_dm_csrs__DOT__req_q) = 0;
  // Pending abstract command (would otherwise execute post-restore).
  DM(&r, i_dm_csrs__DOT__command_q) = 0;
  DM(&r, i_dm_csrs__DOT__cmd_valid_q) = 0;
  DM(&r, i_dm_csrs__DOT__abstractauto_q) = 0;
  DM(&r, i_dm_csrs__DOT__cmderr_q) = 0;
  // Response FIFO (fifo_v2 wraps fifo_v3): empty it, including the comb
  // next-state members that --savable serialized with save-time values.
  DM(&r, i_dm_csrs__DOT__i_fifo__DOT__i_fifo_v3__DOT__mem_q) = 0;
  DM(&r, i_dm_csrs__DOT__i_fifo__DOT__i_fifo_v3__DOT__read_pointer_q) = 0;
  DM(&r, i_dm_csrs__DOT__i_fifo__DOT__i_fifo_v3__DOT__write_pointer_q) = 0;
  DM(&r, i_dm_csrs__DOT__i_fifo__DOT__i_fifo_v3__DOT__status_cnt_q) = 0;
  DM(&r, i_dm_csrs__DOT__i_fifo__DOT__i_fifo_v3__DOT__status_cnt_n) = 0;
  DM(&r, i_dm_csrs__DOT__i_fifo__DOT__i_fifo_v3__DOT__read_pointer_n) = 0;
  DM(&r, i_dm_csrs__DOT__i_fifo__DOT__i_fifo_v3__DOT__write_pointer_n) = 0;
  DM(&r, i_dm_csrs__DOT__i_fifo__DOT__i_fifo_v3__DOT__mem_n) = 0;
  DM(&r, i_dm_csrs__DOT__i_fifo__DOT__i_fifo_v3__DOT__gate_clock) = 1;
  DM(&r, i_dm_csrs__DOT__resp_queue_pop) = 0;
  DM(&r, i_dm_csrs__DOT__resp_queue_data) = 0;
  // Rank-4 cut spill registers: mark both halves empty (data is don't-care
  // once full_q is clear, but zero it anyway for a clean dump).
  DM(&r, i_dmi_req_spill__DOT__spill_register_flushable_i__DOT__gen_spill_reg__DOT__a_full_q) = 0;
  DM(&r, i_dmi_req_spill__DOT__spill_register_flushable_i__DOT__gen_spill_reg__DOT__b_full_q) = 0;
  DM(&r, i_dmi_req_spill__DOT__spill_register_flushable_i__DOT__gen_spill_reg__DOT__a_data_q) = 0;
  DM(&r, i_dmi_req_spill__DOT__spill_register_flushable_i__DOT__gen_spill_reg__DOT__b_data_q) = 0;
  DM(&r, i_dmi_resp_spill__DOT__spill_register_flushable_i__DOT__gen_spill_reg__DOT__a_full_q) = 0;
  DM(&r, i_dmi_resp_spill__DOT__spill_register_flushable_i__DOT__gen_spill_reg__DOT__b_full_q) = 0;
  DM(&r, i_dmi_resp_spill__DOT__spill_register_flushable_i__DOT__gen_spill_reg__DOT__a_data_q) = 0;
  DM(&r, i_dmi_resp_spill__DOT__spill_register_flushable_i__DOT__gen_spill_reg__DOT__b_data_q) = 0;
  DM(&r, dmi_req_valid_c) = 0;
  // Top-level serialized comb DMI wires + SimDTM DPI holding regs.
  TOP(&r, debug_resp_valid) = 0;
  TOP(&r, debug_resp_ready) = 0;
  TOP(&r, genblk3__DOT__i_SimDTM__DOT_____05Fdebug_req_valid) = 0;
  TOP(&r, genblk3__DOT__i_SimDTM__DOT_____05Fdebug_resp_ready) = 0;
  TOP(&r, genblk3__DOT__i_SimDTM__DOT_____05Fdebug_req_bits_addr) = 0;
  TOP(&r, genblk3__DOT__i_SimDTM__DOT_____05Fdebug_req_bits_op) = 0;
  TOP(&r, genblk3__DOT__i_SimDTM__DOT_____05Fdebug_req_bits_data) = 0;
  // dm_top registered system-bus slave side (defensive; idle without an
  // abstract command, but a stale entry would issue a bogus bus transaction).
  DM(&r, slave_req_q) = 0;
  DM(&r, slave_we_q) = 0;
  DM(&r, slave_addr_q) = 0;
  DM(&r, slave_wdata_q) = 0;
  DM(&r, slave_be_q) = 0;
  DM(&r, slave_rdata_q) = 0;
}

// ---------------------------------------------------------------------------
// DPI glue the model imports. Provided here so the probe links without the
// testbench object; compile with -DSNAP_PROVIDE_DPI_GLUE=0 when linking
// hyp8_tb_probe.o (or the real TB) instead.
// ---------------------------------------------------------------------------
#ifndef SNAP_PROVIDE_DPI_GLUE
#define SNAP_PROVIDE_DPI_GLUE 1
#endif
#if SNAP_PROVIDE_DPI_GLUE
static FILE* g_console_in = nullptr;
static FILE* g_uart_out = nullptr;
extern "C" int g6lc_console_read() {
  if (!g_console_in) g_console_in = std::fopen("console.in", "rb");
  if (!g_console_in) return -1;
  std::clearerr(g_console_in);
  const int c = std::fgetc(g_console_in);
  return std::ferror(g_console_in) ? -1 : c;
}
extern "C" void g6lc_console_write(char ch) {
  if (!g_uart_out) g_uart_out = std::fopen("uart.txt", "wb");
  if (g_uart_out && std::fputc((unsigned char)ch, g_uart_out) != EOF)
    std::fflush(g_uart_out);
}
// DRAM peek is an on-demand inspection helper, not used by the simulation
// itself; the probe has no preloaded-image pointer, so report "no data".
extern "C" int g6lc_dram_peek64(long long, long long*) { return 0; }
#endif

// ---------------------------------------------------------------------------
// Crash dump: print the DMI transport state when the design asserts (the
// fesvr producer_thread assert calls abort -> SIGABRT).
// ---------------------------------------------------------------------------
static SNAP_MODEL* g_top = nullptr;
static uint64_t g_mt = 0;
static void on_crash(int) {
  if (g_top) {
    DmiSnap s = read_dmi(g_top);
    print_dmi("CRASH", g_mt, 0, s);
  }
  std::_Exit(128 + SIGABRT);
}

int main(int argc, char** argv) {
  // usage: snap_probe <snapshot> [--cycles N] [--expect C] [--elf PATH]
  //                    [--reset-dmi] [--quiet]
  if (argc < 2) {
    std::fprintf(stderr,
        "usage: %s <snapshot> [--cycles N] [--expect C] [--elf PATH] "
        "[--reset-dmi] [--quiet]\n", argv[0]);
    return 2;
  }
  const char* snap_path = argv[1];
  long ncycles = 3000;
  long expect = -1;
  const char* elf = nullptr;
  bool reset_dmi = false, quiet = false;
  for (int i = 2; i < argc; i++) {
    if (!std::strcmp(argv[i], "--cycles") && i + 1 < argc) ncycles = std::atol(argv[++i]);
    else if (!std::strcmp(argv[i], "--expect") && i + 1 < argc) expect = std::atol(argv[++i]);
    else if (!std::strcmp(argv[i], "--elf") && i + 1 < argc) elf = argv[++i];
    else if (!std::strcmp(argv[i], "--reset-dmi")) reset_dmi = true;
    else if (!std::strcmp(argv[i], "--quiet")) quiet = true;
    else { std::fprintf(stderr, "unknown arg: %s\n", argv[i]); return 2; }
  }

  // Give Verilator/DPI a clean arg vector: only an optional ELF positional.
  // debug_tick's sanitize_args() forwards commandArgs to dtm_t/htif_t, which
  // rejects unknown +plusargs — so keep it minimal.
  const char* cargs[3] = {"snap_probe", elf, nullptr};
  int cargc = elf ? 2 : 1;

  std::signal(SIGABRT, on_crash);
  std::signal(SIGSEGV, on_crash);

  VerilatedContext* contextp = new VerilatedContext;
  contextp->commandArgs(cargc, cargs);
  SNAP_MODEL* top = new SNAP_MODEL{contextp};
  g_top = top;

  VerilatedRestore os;
  os.open(snap_path);
  if (!os.isOpen()) { std::fprintf(stderr, "cannot open %s\n", snap_path); return 3; }
  uint64_t saved = 0;
  os >> saved;
  os >> *top;
  os.close();
  if (expect >= 0 && (long)saved != expect) {
    std::fprintf(stderr, "cycle mismatch: snapshot=%llu expect=%ld\n",
                 (unsigned long long)saved, expect);
    return 4;
  }
  std::fprintf(stderr, "[snap_probe] restored cycle=%llu%s\n",
               (unsigned long long)saved, reset_dmi ? " reset-dmi=1" : "");

  if (reset_dmi) {
    reset_dmi_transport(top);
    // Sentinel pokes to prove writes reach eval-live state. req_q only
    // changes on a DMI accept (none can occur before the first eval), so a
    // magic value surviving into the t=5000.0 dump proves pokes are live;
    // dmcontrol_q is actively recomputed by the !dmactive branch, so use a
    // value with dmactive=1 (bit31) to avoid triggering the clear path.
    DM(SNAP_ROOT_EXPR, i_dm_csrs__DOT__req_q) = 0x1abcdefULL;
    DM(SNAP_ROOT_EXPR, i_dm_csrs__DOT__dmcontrol_q) = 0x80000001;
    DmiSnap s = read_dmi(top);
    print_dmi("POST-RESET", saved, 0, s);
  } else {
    DmiSnap s = read_dmi(top);
    print_dmi("RESTORED", saved, 0, s);
  }

  // Replicate the hyp8 TB clock loop; dtm_t self-creates inside debug_tick
  // on the first debug_req handshake.
  uint64_t main_time = saved;
  top->rst_ni = 1;
  top->clk_i = 0;
  top->rtc_i = 0;
  const uint64_t dump_until = saved + 64;
  for (long c = 0; c < ncycles; c++) {
    top->clk_i = 0;
    top->net_xgmii_clk_i = ((main_time * 2) / 33) & 1;
    top->net_pma_clk_i = ((main_time * 2) / 8) & 1;
    top->net_serial_clk_i = (main_time * 2) & 1;
    top->eval();
    g_mt = main_time;
    if (!quiet) {
      DmiSnap s = read_dmi(top);
      const bool activity = s.reqv | s.dmc | s.drv | s.dresv;
      if (main_time < dump_until || activity || (main_time % 500) == 0)
        print_dmi("t", main_time, 0, s);
    }
    top->clk_i = 1;
    top->net_xgmii_clk_i = ((main_time * 2 + 1) / 33) & 1;
    top->net_pma_clk_i = ((main_time * 2 + 1) / 8) & 1;
    top->net_serial_clk_i = (main_time * 2 + 1) & 1;
    top->eval();
    g_mt = main_time;
    if (!quiet) {
      DmiSnap s = read_dmi(top);
      const bool activity = s.reqv | s.dmc | s.drv | s.dresv;
      if (main_time < dump_until || activity || (main_time % 500) == 0)
        print_dmi("t", main_time, 1, s);
    }
    if (main_time % 2 == 0) top->rtc_i ^= 1;
    main_time++;
    g_mt = main_time;
  }
  std::fprintf(stderr, "[snap_probe] completed %ld cycles without assert\n", ncycles);
  return 0;
}
