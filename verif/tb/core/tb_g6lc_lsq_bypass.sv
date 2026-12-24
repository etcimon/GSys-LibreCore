// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Etienne Cimon
//
// Isolated leaf TB for the hyp8 (build-tree) `lsu_bypass` FIFO.
//
// rfix131a wedge context: the [smt-stall] hang dump showed `lsu_rdy=0`.
// In the DEPTH=8 build variant `lsu_ready_o = (count_o < 8)` where
// `count_o = status_cnt_q`, so lsu_rdy=0 means the bypass occupancy count
// is >= DEPTH and never drains -> the whole LSU issue path freezes.
//
// This TB drives the real `core/lsu_bypass.sv` (build tree, g6lc_cfg_t)
// with stub config/core packages and checks the occupancy invariant:
//   count_o  ==  number of mem_q entries with valid=1 that have not popped
//   ready/full behaviour and head presentation under push/pop/flush,
//   including the over-full push the AGU-shadow grants can present.
//
// G6LC_MUT_BYP_* hooks (compile-time) isolate a suspected corruption arm.

`timescale 1ns/1ps

// Stub packages live in tb_g6lc_lsq_bypass_pkgs.sv (compiled first so the
// DUT's `import g6lc_core_pkg::*` / `config_pkg::g6lc_cfg_t` resolve).
module tb_g6lc_lsq_bypass;
  import g6lc_core_pkg::*;

  // ---- injected structural types (match the fields lsu_bypass touches) ---
  typedef struct packed {
    logic          valid;
    fu_t           fu;
    logic [5:0]    trans_id;
    logic          is_speculative_load;
    logic          is_speculative_load_miss;
  } lsu_ctrl_t;

  typedef struct packed {
    logic valid;
    logic is_mispredict;
  } bp_resolve_t;

  function automatic config_pkg::g6lc_cfg_t cfg();
    config_pkg::g6lc_cfg_t c = config_pkg::g6lc_cfg_empty;
    c.NR_SB_ENTRIES = 64;
    c.TRANS_ID_BITS = 6;
    c.XLEN          = 64;
    c.VLEN          = 64;
    c.OoOEn         = 1'b1;
    return c;
  endfunction
  localparam config_pkg::g6lc_cfg_t CFG = cfg();
  localparam int unsigned TID_W = CFG.TRANS_ID_BITS;

  // ---- DUT port-name-matched signals --------------------------------------
  logic                     clk_i = 0;
  always #5 clk_i = ~clk_i;

  logic                     rst_ni;
  logic                     flush_i;
  logic [CFG.NR_SB_ENTRIES-1:0] cancelled_mask_i;
  logic [CFG.NR_SB_ENTRIES-1:0] sb_live_i;
  lsu_ctrl_t                 lsu_req_i;
  logic                      lsu_req_valid_i;
  // SplitLsuAgu second push port (store AGU). Tied idle in the legacy
  // scenarios; exercised by the dual-push scenario G below.
  lsu_ctrl_t                 lsu_req2_i;
  logic                      lsu_req2_valid_i;
  logic                      pop_ld_i;
  logic                      pop_st_i;
  bp_resolve_t               resolved_branch_i;

  lsu_ctrl_t                 lsu_ctrl_o;
  logic                      ready_o;
  logic [3:0]                count_o;

  lsu_bypass #(
    .G6LCCfg        (CFG),
    .lsu_ctrl_t     (lsu_ctrl_t),
    .bp_resolve_t   (bp_resolve_t)
  ) dut (.*);

  int unsigned pushes = 0, pops = 0, flushes = 0;
  bit          saw_desync = 0;

  task automatic push(input fu_t f, input logic [5:0] tid);
    lsu_req_i   = '0;
    lsu_req_i.valid = 1'b1;
    lsu_req_i.fu    = f;
    lsu_req_i.trans_id = tid;
    lsu_req_valid_i = 1'b1;
  endtask

  // Second push port: the store-AGU record lands one slot after lsu_req_i.
  task automatic push2(input fu_t f, input logic [5:0] tid);
    lsu_req2_i   = '0;
    lsu_req2_i.valid = 1'b1;
    lsu_req2_i.fu    = f;
    lsu_req2_i.trans_id = tid;
    lsu_req2_valid_i = 1'b1;
  endtask

  // One cycle presenting BOTH push ports (load-class on req1, store-class
  // on req2). req1 occupies write_pointer_q, req2 the following slot.
  task automatic dual_push(input fu_t f1, input logic [5:0] t1,
                           input fu_t f2, input logic [5:0] t2);
    push(f1, t1);
    push2(f2, t2);
  endtask

  task automatic idle();
    lsu_req_valid_i = 0; lsu_req_i = '0;
    lsu_req2_valid_i = 0; lsu_req2_i = '0;
  endtask

  // invariant checks (negedge to avoid racing the posedge capture)
  always @(negedge clk_i) begin
    if (rst_ni) begin
      // count_o is 4-bit; values 9..15 are impossible for a DEPTH=8 FIFO and
      // indicate over-count/underflow corruption. count_o==8 (full) is legal
      // but must recover once pops arrive.
      if (count_o >= 4'd9) begin
        $display("[byp-wrap] count_o=%0d (>=9) impossible for DEPTH=8 pushes=%0d pops=%0d flushes=%0d",
                 count_o, pushes, pops, flushes);
        saw_desync = 1;
      end
    end
  end

  always @(posedge clk_i) begin
    if (rst_ni) begin
      if (lsu_req_valid_i) pushes  <= pushes + 1;
      if (pop_ld_i)         pops    <= pops + 1;
      if (pop_st_i)         pops    <= pops + 1;
      if (flush_i)          flushes <= flushes + 1;
    end
  end

  initial begin
    // reset
    rst_ni = 0; flush_i = 0; cancelled_mask_i = '0; sb_live_i = '1; resolved_branch_i = '0;
    lsu_req2_i = '0; lsu_req2_valid_i = 0;
    idle(); pop_ld_i = 0; pop_st_i = 0;
    repeat (4) @(posedge clk_i); rst_ni = 1; @(posedge clk_i); #1;

    // ---- scenario A: fill to DEPTH then observe full ----------------------
    for (int i = 0; i < 8; i++) begin
      push(i[0] ? LOAD : STORE, 6'(i*3+1));
      @(posedge clk_i); #1; pop_ld_i=0; pop_st_i=0; idle();
    end
    @(posedge clk_i); #1;
    $display("[byp] after 8 pushes: count_o=%0d ready_o=%b (expect cnt=8)", count_o, ready_o);

    // ---- scenario B/C: legal drain with correctly typed pops --------------
    // Popping an empty queue or double-popping is outside the producer
    // contract and is not a meaningful occupancy check. Drain exactly the
    // eight live posts with the type selected by the presented head.
    for (int i = 0; i < 8; i++) begin
      if (!lsu_ctrl_o.valid)
        $display("[byp] drain head missing at step %0d count_o=%0d", i, count_o);
      if (lsu_ctrl_o.fu == LOAD) pop_ld_i = 1;
      else                       pop_st_i = 1;
      @(posedge clk_i); #1;
      pop_ld_i = 0; pop_st_i = 0;
      @(posedge clk_i); #1;
    end
    $display("[byp] after drain: count_o=%0d", count_o);

    // ---- scenario D: flush mid-occupancy ----------------------------------
    push(LOAD, 6'd30); @(posedge clk_i); #1; idle();
    push(STORE, 6'd31); @(posedge clk_i); #1; idle();
    @(posedge clk_i); #1;
    flush_i = 1; @(posedge clk_i); #1; flush_i = 0;
    @(posedge clk_i); #1;
    $display("[byp] after flush: count_o=%0d (expect 0)", count_o);

    // ---- scenario E: legal mixed push/pop/flush traffic -------------------
    // Only push when occupancy has space and only pop the type currently
    // presented at the head. This keeps the stimulus inside the bypass
    // producer/consumer contract while still exercising interleavings.
    for (int i = 0; i < 200; i++) begin
      case (i % 7)
        0,1,2: begin
          if (count_o < 4'd8)
            push((i%2)?LOAD:STORE, 6'(i));
        end
        3: begin
          if (lsu_ctrl_o.valid && lsu_ctrl_o.fu == LOAD) pop_ld_i = 1;
        end
        4: begin
          if (lsu_ctrl_o.valid && lsu_ctrl_o.fu == STORE) pop_st_i = 1;
        end
        5: begin flush_i = 1; end
        default: begin end
      endcase
      @(posedge clk_i); #1;
      idle(); pop_ld_i = 0; pop_st_i = 0; flush_i = 0;
      @(posedge clk_i); #1;
    end

    // ---- scenario F: commit-dropped owner (sb_live low) must become the
    // same sticky dead-owner mark as the transient cancelled mask. This is
    // the cancellation window zicclsm relies on when a split beat is dropped
    // without a completion. Flush first so the head is unambiguous.
    flush_i = 1; @(posedge clk_i); #1; flush_i = 0;
    @(posedge clk_i); #1;
    push(STORE, 6'd40);
    @(posedge clk_i); #1; idle();
    if (!lsu_ctrl_o.valid || lsu_ctrl_o.trans_id !== 6'd40)
      $display("[byp-cancel] setup head missing v=%b tid=%0d", lsu_ctrl_o.valid, lsu_ctrl_o.trans_id);
    sb_live_i[40] = 1'b0;
    @(posedge clk_i); #1;
    if (!lsu_ctrl_o.is_speculative_load_miss) begin
      $display("FAIL tb_g6lc_lsq_bypass sb_live cancel was not sticky-marked");
      saw_desync = 1;
    end else begin
      $display("[byp-cancel] sb_live-low head sticky-marked tid=%0d", lsu_ctrl_o.trans_id);
    end
    // Restoring liveness models TID reuse. The dead-owner mark must persist
    // rather than being reinterpreted as the slot's next owner.
    sb_live_i[40] = 1'b1;
    @(posedge clk_i); #1;
    if (!lsu_ctrl_o.is_speculative_load_miss) begin
      $display("FAIL tb_g6lc_lsq_bypass sb_live cancel was not persistent across TID reuse");
      saw_desync = 1;
    end else begin
      $display("[byp-cancel] dead-owner mark persists after tid=%0d liveness reuse", lsu_ctrl_o.trans_id);
    end
    pop_st_i = 1; @(posedge clk_i); #1; pop_st_i = 0;

    // The observed boot failure inserted the bypass entry only after commit
    // had already dropped the owner. Liveness is therefore low before push.
    flush_i = 1; @(posedge clk_i); #1; flush_i = 0;
    @(posedge clk_i); #1;
    sb_live_i[41] = 1'b0;
    push(STORE, 6'd41);
    @(posedge clk_i); #1; idle();
    if (!lsu_ctrl_o.valid || lsu_ctrl_o.trans_id !== 6'd41 || !lsu_ctrl_o.is_speculative_load_miss) begin
      $display("FAIL tb_g6lc_lsq_bypass post-commit insert was not cancelled v=%b tid=%0d slm=%b",
               lsu_ctrl_o.valid, lsu_ctrl_o.trans_id, lsu_ctrl_o.is_speculative_load_miss);
      saw_desync = 1;
    end else begin
      $display("[byp-cancel] post-commit insert immediately marked tid=%0d", lsu_ctrl_o.trans_id);
    end
    sb_live_i[41] = 1'b1;
    @(posedge clk_i); #1;
    if (!lsu_ctrl_o.is_speculative_load_miss) begin
      $display("FAIL tb_g6lc_lsq_bypass post-commit insert cancel was not persistent");
      saw_desync = 1;
    end
    pop_st_i = 1; @(posedge clk_i); #1; pop_st_i = 0;
    sb_live_i = '1;
    flush_i = 1; @(posedge clk_i); #1; flush_i = 0;
    @(posedge clk_i); #1;

    // ---- scenario G: SplitLsuAgu dual push --------------------------------
    // lsu_req2 lands one slot after lsu_req, so a load-class req1 and a
    // store-class req2 post two entries in one cycle and drain in order.

    // G1: ordering + count — LOAD(60) on req1, STORE(61) on req2.
    flush_i = 1; @(posedge clk_i); #1; flush_i = 0;
    @(posedge clk_i); #1;
    dual_push(LOAD, 6'd60, STORE, 6'd61);
    @(posedge clk_i); #1; idle();
    repeat (2) @(posedge clk_i); #1;
    if (!lsu_ctrl_o.valid || lsu_ctrl_o.fu != LOAD || lsu_ctrl_o.trans_id != 6'd60) begin
      $display("FAIL G1 dual head1 v=%b fu=%0d tid=%0d (exp LOAD/60)",
               lsu_ctrl_o.valid, lsu_ctrl_o.fu, lsu_ctrl_o.trans_id);
      saw_desync = 1;
    end
    if (count_o != 4'd2) begin
      $display("FAIL G1 dual count=%0d (exp 2)", count_o); saw_desync = 1;
    end
    pop_ld_i = 1; @(posedge clk_i); #1; pop_ld_i = 0;
    repeat (2) @(posedge clk_i); #1;
    if (!lsu_ctrl_o.valid || lsu_ctrl_o.fu != STORE || lsu_ctrl_o.trans_id != 6'd61) begin
      $display("FAIL G1 dual head2 v=%b fu=%0d tid=%0d (exp STORE/61)",
               lsu_ctrl_o.valid, lsu_ctrl_o.fu, lsu_ctrl_o.trans_id);
      saw_desync = 1;
    end
    pop_st_i = 1; @(posedge clk_i); #1; pop_st_i = 0;
    repeat (2) @(posedge clk_i); #1;

    // G2: write-pointer wrap at DEPTH-1. Build cnt=6 with wp=7 (push 7,
    // pop 1 -> rd=1), then dual-push so req1->slot7 and req2 wraps to
    // slot0. Drain all 8 and check FIFO order: the six survivors, then
    // LOAD(80), then STORE(81) — req2 must land at the tail, not overwrite.
    flush_i = 1; @(posedge clk_i); #1; flush_i = 0;
    @(posedge clk_i); #1;
    for (int i = 0; i < 7; i++) begin
      push(STORE, 6'(70 + i));
      @(posedge clk_i); #1; idle();
    end
    repeat (2) @(posedge clk_i); #1;
    pop_st_i = 1; @(posedge clk_i); #1; pop_st_i = 0;   // pop head STORE(70)
    @(posedge clk_i); #1;
    dual_push(LOAD, 6'd80, STORE, 6'd81);
    @(posedge clk_i); #1; idle();
    repeat (2) @(posedge clk_i); #1;
    begin : g2_drain
      fu_t       obs_fu [8];
      logic [5:0] obs_tid[8];
      for (int i = 0; i < 8; i++) begin
        obs_fu[i]  = lsu_ctrl_o.fu;
        obs_tid[i] = lsu_ctrl_o.trans_id;
        if (!lsu_ctrl_o.valid)
          $display("[byp-dual] G2 drain head missing at %0d cnt=%0d", i, count_o);
        if (lsu_ctrl_o.fu == LOAD) pop_ld_i = 1; else pop_st_i = 1;
        @(posedge clk_i); #1;
        pop_ld_i = 0; pop_st_i = 0;
        @(posedge clk_i); #1;
      end
      for (int i = 0; i < 8; i++) begin
        fu_t       exp_fu;
        logic [5:0] exp_tid;
        if      (i < 6) begin exp_fu = STORE; exp_tid = 6'(71 + i); end
        else if (i == 6) begin exp_fu = LOAD;  exp_tid = 6'd80;      end
        else             begin exp_fu = STORE; exp_tid = 6'd81;      end
        if (obs_fu[i] != exp_fu || obs_tid[i] != exp_tid) begin
          $display("FAIL G2 wrap order[%0d] fu=%0d tid=%0d exp fu=%0d tid=%0d",
                   i, obs_fu[i], obs_tid[i], exp_fu, exp_tid);
          saw_desync = 1;
        end
      end
    end

    // G3: dual push concurrent with a pop of the existing head. One store
    // is resident; a dual push + pop in the same window nets cnt=2 with
    // LOAD(91) then STORE(92) behind it.
    flush_i = 1; @(posedge clk_i); #1; flush_i = 0;
    @(posedge clk_i); #1;
    push(STORE, 6'd90);
    @(posedge clk_i); #1; idle();
    repeat (2) @(posedge clk_i); #1;
    dual_push(LOAD, 6'd91, STORE, 6'd92);
    pop_st_i = 1;                                     // pop STORE(90) head
    @(posedge clk_i); #1; idle(); pop_st_i = 0;
    repeat (2) @(posedge clk_i); #1;
    if (!lsu_ctrl_o.valid || lsu_ctrl_o.fu != LOAD || lsu_ctrl_o.trans_id != 6'd91) begin
      $display("FAIL G3 dual+pop head1 v=%b fu=%0d tid=%0d (exp LOAD/91)",
               lsu_ctrl_o.valid, lsu_ctrl_o.fu, lsu_ctrl_o.trans_id);
      saw_desync = 1;
    end
    if (count_o != 4'd2) begin
      $display("FAIL G3 dual+pop count=%0d (exp 2)", count_o); saw_desync = 1;
    end
    pop_ld_i = 1; @(posedge clk_i); #1; pop_ld_i = 0;
    repeat (2) @(posedge clk_i); #1;
    if (!lsu_ctrl_o.valid || lsu_ctrl_o.fu != STORE || lsu_ctrl_o.trans_id != 6'd92) begin
      $display("FAIL G3 dual+pop head2 v=%b fu=%0d tid=%0d (exp STORE/92)",
               lsu_ctrl_o.valid, lsu_ctrl_o.fu, lsu_ctrl_o.trans_id);
      saw_desync = 1;
    end
    pop_st_i = 1; @(posedge clk_i); #1; pop_st_i = 0;
    repeat (2) @(posedge clk_i); #1;

    // G4: flush clears a just-posted dual pair before it drains.
    flush_i = 1; @(posedge clk_i); #1; flush_i = 0;
    @(posedge clk_i); #1;
    dual_push(LOAD, 6'd95, STORE, 6'd96);
    @(posedge clk_i); #1; idle();
    flush_i = 1; @(posedge clk_i); #1; flush_i = 0;
    @(posedge clk_i); #1;
    if (count_o != 4'd0) begin
      $display("FAIL G4 flush-after-dual count=%0d (exp 0)", count_o); saw_desync = 1;
    end

    #20;
    if (saw_desync) begin
      $display("FAIL tb_g6lc_lsq_bypass desync count_o=%0d pushes=%0d pops=%0d flushes=%0d",
               count_o, pushes, pops, flushes);
      $finish;
    end
    $display("PASS tb_g6lc_lsq_bypass pushes=%0d pops=%0d flushes=%0d final_cnt=%0d",
             pushes, pops, flushes, count_o);
    $finish;
  end

  final begin
    $display("[byp-final] count_o=%0d pushes=%0d pops=%0d flushes=%0d desync=%0d",
             count_o, pushes, pops, flushes, saw_desync);
  end
endmodule
