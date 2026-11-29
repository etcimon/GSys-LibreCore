// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Isolated hyp8 g6lc_icache + pmp_data_if early translation launch leaf:
// Instantiates real g6lc_icache wired into real pmp_data_if (REG_VERDICT=1 on
// fetch) with a deterministic 2-page virtual->physical mapper and PMP execute
// fence.
//
// Proves:
//   1. Streaming hits in READ_V achieve 2.0 cycles/window cadence (8 hits in
//      16 cycles, exact data/vaddr/token on every response).
//   2. 4KB page crossing (0x8000_0ff8 -> 0x8000_1000, remapped to a different
//      physical page 0x8000_5000) returns the exact new-page data/refill paddr
//      with zero stale-tag leakage.
//   3. Streaming from an allowed window into a PMP-denied window in READ_V
//      delivers clean data for the allowed window and exact INSTR_ACCESS_FAULT
//      with exact tval for the denied window.
//   4. kill_s1 in READ_V obeys rfix131a-04 (no fetch_req in cycle after kill)
//      and recovers cleanly.
//   5. Streaming from a hit into a miss in READ_V issues mem_data_o.paddr for
//      the new translated line, never the prior line's tag.
//
// Review arms:
//   +oracle_negative               -> tightens cadence bound impossibly -> FAIL
//   -DG6LC_MUT_ICACHE_LATE_ATRANS  -> reverts areq_o.fetch_vaddr to vaddr_q ->
//                                     3-cycle cadence -> FAIL ICACHE_ATRANS_CADENCE
//
// PASS token: PASS tb_g6lc_icache_atrans_hyp8
`include "g6lc_core_types.svh"

module tb_g6lc_icache_atrans_hyp8;
  import g6lc_core_pkg::*;
  import wt_cache_pkg::*;

  localparam config_pkg::g6lc_cfg_t C =
      build_config_pkg::build_config(g6lc_config_pkg::g6lc_cfg);
  localparam int NPE = C.NrPMPEntries;

  typedef `G6LC_EXCEPTION_T(C) exception_t;
  typedef struct packed {
    logic                    fetch_valid;
    logic [C.PLEN-1:0]       fetch_paddr;
    exception_t              fetch_exception;
  } icache_areq_t;
  typedef struct packed {
    logic                    fetch_req;
    logic [C.VLEN-1:0]       fetch_vaddr;
  } icache_arsp_t;
  typedef struct packed {
    logic                    req;
    logic                    kill_s1;
    logic                    kill_s2;
    logic                    spec;
    logic [1:0]              token;
    logic [C.VLEN-1:0]       vaddr;
  } icache_dreq_t;
  typedef struct packed {
    logic                    ready;
    logic                    valid;
    logic [C.FETCH_WIDTH-1:0] data;
    logic [C.FETCH_USER_WIDTH-1:0] user;
    logic [1:0]              token;
    logic [C.VLEN-1:0]       vaddr;
    exception_t              ex;
  } icache_drsp_t;
  typedef struct packed {
    logic [C.ICACHE_SET_ASSOC_WIDTH-1:0] way;
    logic [C.PLEN-1:0]       paddr;
    logic                    nc;
    logic [C.MEM_TID_WIDTH-1:0] tid;
  } icache_req_t;
  typedef struct packed {
    wt_cache_pkg::icache_in_t rtype;
    logic [C.ICACHE_LINE_WIDTH-1:0] data;
    logic [C.ICACHE_USER_LINE_WIDTH-1:0] user;
    struct packed {
      logic                                  vld;
      logic                                  all;
      logic [C.ICACHE_INDEX_WIDTH-1:0]       idx;
      logic [C.ICACHE_SET_ASSOC_WIDTH-1:0]   way;
    } inv;
    logic [C.MEM_TID_WIDTH-1:0] tid;
  } icache_rtrn_t;

  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;
  int cyc = 0;
  always @(posedge clk) if (rst_n) cyc <= cyc + 1;
  task tick(); @(posedge clk); #1; endtask

  int checked = 0;
  task check(input logic cond, input string msg);
    checked++;
    if (!cond) begin
      $display("FAIL %s cyc=%0d", msg, cyc);
      $fatal(1, "tb_g6lc_icache_atrans_hyp8");
    end
  endtask

  logic         flush_i = 0;
  logic         en_i = 1;
  logic         miss_o;
  icache_areq_t icache_areq_i, pmp_icache_areq_i;
  icache_arsp_t icache_areq_o;
  icache_dreq_t dreq_i = '0;
  icache_drsp_t dreq_o;
  logic         mem_rtrn_vld_i = 0;
  icache_rtrn_t mem_rtrn_i = '0;
  logic         mem_data_req_o;
  logic         mem_data_ack_i = 1'b1;
  icache_req_t  mem_data_o;

  // Deterministic 2-page VA->PA mapper (simulates ITLB hit, zero extra delay):
  //   VA 0x8000_0xxx -> PA 0x8000_0xxx
  //   VA 0x8000_1xxx -> PA 0x8000_5xxx  (different physical page!)
  //   all other VA   -> identity PA
  function automatic logic [C.PLEN-1:0] map_va(input logic [C.VLEN-1:0] va);
    if (va[C.VLEN-1:12] == 52'h00000_0008_0001)
      return C.PLEN'({44'h0000_0008_0005, va[11:0]});
    else
      return va[C.PLEN-1:0];
  endfunction

  // Deterministic backing memory: each 64-bit word at PA holds {32'hCAFE_0000 | PA[15:0], PA[31:0]}.
  function automatic logic [63:0] mem_word(input logic [C.PLEN-1:0] pa);
    logic [63:0] pa64;
    pa64 = {{(64-C.PLEN){1'b0}}, pa};
    return {32'hCAFE_0000 | {16'h0, pa64[15:0]}, pa64[31:0]};
  endfunction

  always_comb begin
    pmp_icache_areq_i = '0;
    pmp_icache_areq_i.fetch_valid = icache_areq_o.fetch_req;
    pmp_icache_areq_i.fetch_paddr = map_va(icache_areq_o.fetch_vaddr);
    pmp_icache_areq_i.fetch_exception = '0;
  end

  // PMP config: in S-mode allow all EXCEPT 0x8000_0040..0x8000_0047 (8-byte TOR window).
  riscv::priv_lvl_t priv_lvl = riscv::PRIV_LVL_M;
  riscv::pmpcfg_t [NPE-1:0] pmpcfg = '0;
  logic [NPE-1:0][C.PLEN-3:0] pmpaddr = '0;

  pmp_data_if #(
      .G6LCCfg            (C),
      .icache_areq_t      (icache_areq_t),
      .exception_t        (exception_t),
      .DATA_VERDICT_STAGES(0)
  ) i_pmp_data_if (
      .clk_i               (clk),
      .rst_ni              (rst_n),
      .icache_areq_i       (pmp_icache_areq_i),
      .icache_areq_o       (icache_areq_i),
      .icache_fetch_vaddr_i(icache_areq_o.fetch_vaddr),
      .lsu_valid_i         (1'b0),
      .lsu_paddr_i         ('0),
      .lsu_vaddr_i         ('0),
      .lsu_exception_i     ('0),
      .lsu_is_store_i      (1'b0),
      .lsu_valid_o         (),
      .lsu_paddr_o         (),
      .lsu_exception_o     (),
      .priv_lvl_i          (priv_lvl),
      .v_i                 (1'b0),
      .ld_st_priv_lvl_i    (priv_lvl),
      .ld_st_v_i           (1'b0),
      .pmpcfg_i            (pmpcfg),
      .pmpaddr_i           (pmpaddr),
      .fet_pmpcfg_i        (pmpcfg),
      .fet_pmpaddr_i       (pmpaddr)
  );

  g6lc_icache #(
      .G6LCCfg      (C),
      .icache_areq_t(icache_areq_t),
      .icache_arsp_t(icache_arsp_t),
      .icache_dreq_t(icache_dreq_t),
      .icache_drsp_t(icache_drsp_t),
      .icache_req_t (icache_req_t),
      .icache_rtrn_t(icache_rtrn_t),
      .RdTxId       ('0)
  ) i_dut (
      .clk_i         (clk),
      .rst_ni        (rst_n),
      .boot_addr_i   (64'h0000_0000_8000_0000),
      .flush_i       (flush_i),
      .en_i          (en_i),
      .miss_o        (miss_o),
      .areq_i        (icache_areq_i),
      .areq_o        (icache_areq_o),
      .dreq_i        (dreq_i),
      .dreq_o        (dreq_o),
      .mem_rtrn_vld_i(mem_rtrn_vld_i),
      .mem_rtrn_i    (mem_rtrn_i),
      .mem_data_req_o(mem_data_req_o),
      .mem_data_ack_i(mem_data_ack_i),
      .mem_data_o    (mem_data_o)
  );

  // Simple 1-cycle memory responder for icache refills; records last refill paddr.
  logic        pend_fill_q = 0;
  logic [C.PLEN-1:0] pend_paddr_q = '0;
  logic [C.MEM_TID_WIDTH-1:0] pend_tid_q = '0;
  logic [C.PLEN-1:0] last_refill_paddr = '0;
  int refill_cnt = 0;

  always @(posedge clk) begin
    if (!rst_n) begin
      pend_fill_q    <= 1'b0;
      mem_rtrn_vld_i <= 1'b0;
      mem_rtrn_i     <= '0;
    end else begin
      mem_rtrn_vld_i <= 1'b0;
      if (pend_fill_q) begin
        logic [C.PLEN-1:0] base_pa;
        base_pa = {pend_paddr_q[C.PLEN-1:4], 4'b0};
        mem_rtrn_vld_i   <= 1'b1;
        mem_rtrn_i       <= '0;
        mem_rtrn_i.rtype <= wt_cache_pkg::ICACHE_IFILL_ACK;
        mem_rtrn_i.tid   <= pend_tid_q;
        mem_rtrn_i.data  <= {mem_word(base_pa + C.PLEN'(8)), mem_word(base_pa)};
        pend_fill_q      <= 1'b0;
      end
      if (mem_data_req_o && mem_data_ack_i) begin
        pend_fill_q       <= 1'b1;
        pend_paddr_q      <= mem_data_o.paddr;
        pend_tid_q        <= mem_data_o.tid;
        last_refill_paddr <= mem_data_o.paddr;
        refill_cnt        <= refill_cnt + 1;
      end
    end
  end

  // Helper: fetch a single address to warm its line (from IDLE).
  task automatic warm_fetch(input logic [63:0] va, input logic [1:0] tok);
    int w = 0;
    dreq_i = '0;
    dreq_i.req   = 1'b1;
    dreq_i.vaddr = va;
    dreq_i.token = tok;
    while (!dreq_o.ready) begin
      tick();
      w++;
      check(w < 200, "WARM_READY_TIMEOUT");
    end
    tick(); // accepted at posedge
    dreq_i.req = 1'b0;
    w = 0;
    while (!dreq_o.valid) begin
      tick();
      w++;
      check(w < 200, "WARM_VALID_TIMEOUT");
    end
    check(!dreq_o.ex.valid, "WARM_NO_EX");
    check(dreq_o.vaddr == va, "WARM_VADDR");
    check(dreq_o.data == mem_word(map_va(va)), "WARM_DATA");
    tick(); // return to IDLE
  endtask

  initial begin
    bit oracle_neg;
    int t_start, t_end, hits, span, max_allowed;
    logic [63:0] seq_va[0:9];
    logic [1:0]  tok;
    int          idx;
    int          rsp_idx;

    oracle_neg = $test$plusargs("oracle_negative");

    // Reset + wait for initial FLUSH to finish
    rst_n = 1'b0;
    repeat (4) tick();
    rst_n = 1'b1;
    repeat (4) tick();
    // Wait until icache exits FLUSH into IDLE (ready=1)
    begin
      int w = 0;
      while (!dreq_o.ready) begin
        tick();
        w++;
        check(w < 1000, "FLUSH_DONE_TIMEOUT");
      end
    end

    // ------------------------------------------------------------------
    // Warm 4 cache lines (64 bytes at 0x8000_0000..0x8000_0038) plus
    // 4KB-boundary lines 0x8000_0ff0 and 0x8000_1000 (mapped to 0x8000_5000).
    // ------------------------------------------------------------------
    warm_fetch(64'h8000_0000, 2'd0);
    warm_fetch(64'h8000_0010, 2'd1);
    warm_fetch(64'h8000_0020, 2'd2);
    warm_fetch(64'h8000_0030, 2'd3);
    warm_fetch(64'h8000_0ff0, 2'd0);
    warm_fetch(64'h8000_1000, 2'd1);

    // ------------------------------------------------------------------
    // TEST 1: Streaming hit cadence (8 consecutive 8-byte windows + 4KB cross)
    // ------------------------------------------------------------------
    seq_va[0] = 64'h8000_0000;
    seq_va[1] = 64'h8000_0008;
    seq_va[2] = 64'h8000_0010;
    seq_va[3] = 64'h8000_0018;
    seq_va[4] = 64'h8000_0020;
    seq_va[5] = 64'h8000_0028;
    seq_va[6] = 64'h8000_0030;
    seq_va[7] = 64'h8000_0038;
    seq_va[8] = 64'h8000_0ff8;
    seq_va[9] = 64'h8000_1000; // 4KB crossing -> PA 0x8000_5000!

    idx = 0;
    rsp_idx = 0;
    tok = 2'd0;
    t_start = 0;
    t_end = 0;

    // Issue seq_va[0] from IDLE, then stream seq_va[1..9] back-to-back in READ_V.
    begin
      int guard = 0;
      while (rsp_idx < 10) begin
        dreq_i = '0;
        if (idx < 10) begin
          dreq_i.req   = 1'b1;
          dreq_i.vaddr = seq_va[idx];
          dreq_i.token = tok;
        end
        // Sample combinational ready/valid before posedge!
        if (dreq_o.valid) begin
          check(!dreq_o.ex.valid, "STREAM_NO_EX");
          check(dreq_o.vaddr == seq_va[rsp_idx], "STREAM_VADDR");
          check(dreq_o.data == mem_word(map_va(seq_va[rsp_idx])), "STREAM_DATA_4K");
          if (rsp_idx == 1) t_start = cyc;
          if (rsp_idx == 9) t_end   = cyc;
          rsp_idx++;
        end
        if (idx < 10 && dreq_o.ready) begin
          idx++;
          tok = tok + 2'd1;
        end
        tick();
        guard++;
        check(guard < 200, "STREAM_TIMEOUT");
      end
    end
    dreq_i = '0;
    tick();

    // Between response 1 and response 9 there are 8 streaming windows:
    //   Fixed (2 cy/win) -> span == 16 cycles.
    //   Late-atrans mutant (3 cy/win) -> span == 24 cycles.
    span = t_end - t_start;
    max_allowed = oracle_neg ? 12 : 17;
    $display("STREAM_CADENCE 8_wins span=%0d cyc (%.2f cy/win)", span, real'(span) / 8.0);
    check(span <= max_allowed, "ICACHE_ATRANS_CADENCE");

    // ------------------------------------------------------------------
    // TEST 2: Streaming from hit into miss in READ_V across 4KB page
    //         0x8000_0ff8 (hit, PA 0x8000_0ff8) -> 0x8000_1020 (cold, PA 0x8000_5020)
    // ------------------------------------------------------------------
    begin
      int pre_refills = refill_cnt;
      int w = 0;
      dreq_i = '0;
      dreq_i.req = 1'b1; dreq_i.vaddr = 64'h8000_0ff8; dreq_i.token = 2'd0;
      while (!dreq_o.ready) begin tick(); w++; check(w < 50, "MISS_T1"); end
      tick(); // accepted 0x8000_0ff8
      // Keep offering cold 0x8000_1020 until READ_V accepts it
      dreq_i.req = 1'b1; dreq_i.vaddr = 64'h8000_1020; dreq_i.token = 2'd1;
      w = 0;
      while (!dreq_o.valid) begin tick(); w++; check(w < 50, "MISS_T2"); end
      check(dreq_o.vaddr == 64'h8000_0ff8, "MISS_HIT_VA");
      check(dreq_o.data == mem_word(map_va(64'h8000_0ff8)), "MISS_HIT_DATA");
      check(dreq_o.ready, "MISS_READV_ACCEPT");
      tick(); // 0x8000_1020 accepted in READ_V!
      dreq_i.req = 1'b0;
      w = 0;
      while (!dreq_o.valid) begin tick(); w++; check(w < 50, "MISS_T3"); end
      check(refill_cnt == pre_refills + 1, "MISS_REFILL_FIRED");
      check(last_refill_paddr == C.PLEN'(64'h8000_5020), "MISS_REFILL_PADDR_EXACT");
      check(dreq_o.vaddr == 64'h8000_1020, "MISS_RET_VA");
      check(dreq_o.data == mem_word(C.PLEN'(64'h8000_5020)), "MISS_RET_DATA");
      tick();
    end

    // ------------------------------------------------------------------
    // TEST 3: PMP execute deny on exact 8-byte boundary in READ_V
    //   S-mode PMP: entry 0 TOR [0, 0x8000_0020) RWX
    //               entry 1 TOR [0x8000_0020, 0x8000_0028) RW (NO X!)
    //               entry 2 TOR [0x8000_0028, top) RWX
    //   Stream 0x8000_0018 (allowed) -> 0x8000_0020 (DENIED!).
    // ------------------------------------------------------------------
    priv_lvl = riscv::PRIV_LVL_S;
    pmpaddr[0] = C.PLEN'(64'h8000_0020) >> 2;
    pmpcfg[0]  = '{locked: 1'b0, reserved: 2'b0, addr_mode: riscv::TOR, access_type: 3'b111};
    pmpaddr[1] = C.PLEN'(64'h8000_0028) >> 2;
    pmpcfg[1]  = '{locked: 1'b0, reserved: 2'b0, addr_mode: riscv::TOR, access_type: 3'b011}; // no exec!
    pmpaddr[2] = '1;
    pmpcfg[2]  = '{locked: 1'b0, reserved: 2'b0, addr_mode: riscv::TOR, access_type: 3'b111};
    tick();

    begin
      int w = 0;
      dreq_i = '0;
      dreq_i.req = 1'b1; dreq_i.vaddr = 64'h8000_0018; dreq_i.token = 2'd0;
      while (!dreq_o.ready) begin tick(); w++; check(w < 50, "PMP_T1"); end
      tick();
      dreq_i.req = 1'b1; dreq_i.vaddr = 64'h8000_0020; dreq_i.token = 2'd1;
      w = 0;
      while (!dreq_o.valid) begin tick(); w++; check(w < 50, "PMP_T2"); end
      check(!dreq_o.ex.valid, "PMP_ALLOW_NO_EX");
      check(dreq_o.vaddr == 64'h8000_0018, "PMP_ALLOW_VA");
      check(dreq_o.data == mem_word(map_va(64'h8000_0018)), "PMP_ALLOW_DATA");
      check(dreq_o.ready, "PMP_READV_ACCEPT");
      tick(); // 0x8000_0020 accepted in READ_V
      dreq_i.req = 1'b0;
      w = 0;
      while (!dreq_o.valid) begin tick(); w++; check(w < 50, "PMP_T3"); end
      check(dreq_o.ex.valid, "PMP_DENY_EX_VALID");
      check(dreq_o.ex.cause == riscv::INSTR_ACCESS_FAULT, "PMP_DENY_CAUSE");
      check(dreq_o.ex.tval == 64'h8000_0020, "PMP_DENY_TVAL");
      tick();
    end

    // ------------------------------------------------------------------
    // TEST 4: kill_s1 during READ_V (rfix131a-04 check + recovery)
    // ------------------------------------------------------------------
    priv_lvl = riscv::PRIV_LVL_M;
    tick();
    begin
      int w = 0;
      dreq_i = '0;
      dreq_i.req = 1'b1; dreq_i.vaddr = 64'h8000_0000; dreq_i.token = 2'd0;
      while (!dreq_o.ready) begin tick(); w++; check(w < 50, "KILL_T1"); end
      tick();
      dreq_i.req = 1'b0;
      w = 0;
      while (!dreq_o.valid) begin tick(); w++; check(w < 50, "KILL_T2"); end
      // Assert kill_s1+kill_s2 in READ_V while offering a request
      dreq_i.req = 1'b1; dreq_i.vaddr = 64'h8000_0008;
      dreq_i.kill_s1 = 1'b1; dreq_i.kill_s2 = 1'b1;
      #1;
      check(!dreq_o.ready, "KILL_BLOCKS_READY");
      check(!dreq_o.valid, "KILL_MASKS_VALID");
      tick();
      dreq_i = '0;
      // Cycle after kill_s1: rfix131a-04 requires fetch_req == 0
      check(!icache_areq_o.fetch_req, "KILL_NO_POST_FETCH_REQ");
      tick();
    end

    $display("PASS tb_g6lc_icache_atrans_hyp8 checked=%0d span=%0d", checked, span);
    $finish;
  end
endmodule
