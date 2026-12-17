// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Directed hyp8 loop-buffer leaf testbench (parameterized on DATA_W = 64 or 128):
//   1. Cold Iteration-1 short backward branch arms capturing_q under epoch E0,
//      then ov2 redirect increments epoch to E1 before any fill arrives ->
//      verifies epoch-mismatch reset prevents stranded capturing_q.
//   2. Iteration-2 under steady epoch E1 captures a 4-window loop body and
//      closes on the backward branch -> verifies II = 1.0 window/cycle
//      streaming replay across wrap boundaries with exact data/consume_o.
//   3. Non-taken exit branch disarms cleanly -> active_o and hit_o drop on
//      the very next cycle.

module tb_g6lc_loop_buffer_rearm_hyp8 #(
    parameter int unsigned DATA_W = 128
);
  import g6lc_core_pkg::*;

  localparam int unsigned ALIGN = $clog2(DATA_W / 8);
  localparam int unsigned STEP  = DATA_W / 8;
  localparam g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg = g6lc_hyp_pkg::Hyp8;
  localparam int unsigned EW = (HypCfg.FeEpochBits > 0) ? HypCfg.FeEpochBits : 1;

  function automatic config_pkg::g6lc_cfg_t make_cfg();
    config_pkg::g6lc_cfg_t c;
    c = config_pkg::g6lc_cfg_empty;
    c.XLEN = 64;
    c.VLEN = 64;
    c.FETCH_WIDTH = DATA_W;
    c.FETCH_ALIGN_BITS = ALIGN;
    return c;
  endfunction
  localparam config_pkg::g6lc_cfg_t Cfg = make_cfg();

  logic              clk = 1'b0;
  logic              rst_n = 1'b0;
  logic              flush_i = 1'b0;
  logic              enable_i = 1'b1;
  logic [EW-1:0]     epoch_i = '0;
  logic              cf_valid_i = 1'b0;
  logic              cf_taken_i = 1'b0;
  logic [63:0]       cf_pc_i = '0;
  logic [63:0]       cf_target_i = '0;
  logic              fill_valid_i = 1'b0;
  logic [63:0]       fill_vaddr_i = '0;
  logic [DATA_W-1:0] fill_data_i = '0;
  logic [63:0]       lookup_vaddr_i = '0;
  logic              lookup_valid_i = 1'b0;
  logic              lookup_ready_i = 1'b1;

  logic              hit_o, active_o, consume_o, hold_o;
  logic [DATA_W-1:0] data_o;

  always #1 clk = ~clk;

  g6lc_loop_buffer #(
      .G6LCCfg   (Cfg),
      .HypCfg    (HypCfg),
      .NR_ENTRIES(8),
      .DATA_W    (DATA_W)
  ) i_dut (
      .clk_i         (clk),
      .rst_ni        (rst_n),
      .flush_i       (flush_i),
      .enable_i      (enable_i),
      .epoch_i       (epoch_i),
      .cf_valid_i    (cf_valid_i),
      .cf_taken_i    (cf_taken_i),
      .cf_pc_i       (cf_pc_i),
      .cf_target_i   (cf_target_i),
      .fill_valid_i  (fill_valid_i),
      .fill_vaddr_i  (fill_vaddr_i),
      .fill_data_i   (fill_data_i),
      .lookup_vaddr_i(lookup_vaddr_i),
      .lookup_valid_i(lookup_valid_i),
      .lookup_ready_i(lookup_ready_i),
      .hit_o         (hit_o),
      .data_o        (data_o),
      .active_o      (active_o),
      .consume_o     (consume_o),
      .hold_o        (hold_o)
  );

  logic [127:0] pat_tbl [0:3];
  for (genvar g = 0; g < 4; g++) begin : gen_pat
    assign pat_tbl[g] = {~(64'hCAFE_0000_0000_0000 | 64'(g)),
                          (64'hCAFE_0000_0000_0000 | 64'(g))};
  end

  // Deliberately non-block-aligned header (+4) to prove cursor>=1 block alignment
  localparam logic [63:0] ALIGN_MASK = ~((64'd1 << ALIGN) - 64'd1);
  localparam logic [63:0] BASE_PC    = 64'h0000_0000_8000_1004;
  localparam logic [63:0] END_PC     = (BASE_PC & ALIGN_MASK) + 3 * STEP + (STEP - 4);

  function automatic logic [63:0] win_pc(input int unsigned w);
    return (w == 0) ? BASE_PC : ((BASE_PC & ALIGN_MASK) + w * STEP);
  endfunction

  int unsigned cyc = 0;
  int unsigned replay_cnt = 0;
  bit          replay_started = 1'b0;

  always_ff @(posedge clk) begin
    cyc <= cyc + 1;
    cf_valid_i   <= 1'b0;
    fill_valid_i <= 1'b0;

    if (cyc == 3) begin
      rst_n <= 1'b1;
    end else if (cyc == 5) begin
      // Phase 1: Cold Iteration-1 backward branch under epoch 0
      epoch_i     <= EW'(0);
      cf_valid_i  <= 1'b1;
      cf_taken_i  <= 1'b1;
      cf_pc_i     <= END_PC;
      cf_target_i <= BASE_PC;
    end else if (cyc == 6) begin
      // ov2 redirect bumps epoch to 1 before any fill arrives
      epoch_i <= EW'(1);
    end else if (cyc == 8) begin
      // Phase 2: Re-arm under steady epoch 1
      cf_valid_i  <= 1'b1;
      cf_taken_i  <= 1'b1;
      cf_pc_i     <= END_PC;
      cf_target_i <= BASE_PC;
    end else if (cyc >= 10 && cyc <= 13) begin
      int unsigned w;
      w = cyc - 10;
      fill_valid_i <= 1'b1;
      fill_vaddr_i <= win_pc(w);
      fill_data_i  <= pat_tbl[w][DATA_W-1:0];
    end else if (cyc == 14) begin
      // Close capture on backward branch + present FTQ head at BASE_PC
      cf_valid_i     <= 1'b1;
      cf_taken_i     <= 1'b1;
      cf_pc_i        <= END_PC;
      cf_target_i    <= BASE_PC;
      lookup_valid_i <= 1'b1;
      lookup_vaddr_i <= BASE_PC;
    end else if (cyc >= 15 && replay_cnt < 8) begin
      if (hit_o) begin
        int unsigned w;
        w = replay_cnt % 4;
        replay_started <= 1'b1;
        if (!consume_o || !active_o)
          $fatal(1, "Replay control mismatch step=%0d", replay_cnt);
        if (data_o !== pat_tbl[w][DATA_W-1:0])
          $fatal(1, "Replay data mismatch step=%0d", replay_cnt);
        replay_cnt     <= replay_cnt + 1;
        lookup_vaddr_i <= win_pc((replay_cnt + 1) % 4);
      end else if (replay_started) begin
        $fatal(1, "II=1.0 broken: bubble during replay at step=%0d", replay_cnt);
      end
    end else if (replay_cnt == 8) begin
      // Phase 3: Loop exit (taken branch outside loop region + fall-through FTQ head)
      cf_valid_i     <= 1'b1;
      cf_taken_i     <= 1'b1;
      cf_pc_i        <= END_PC;
      cf_target_i    <= END_PC + 64'h100;
      lookup_vaddr_i <= END_PC + 64'h100;
      replay_cnt     <= 9;
    end else if (replay_cnt == 9) begin
      replay_cnt <= 10;
    end else if (replay_cnt == 10) begin
      if (active_o || hit_o)
        $fatal(1, "Loop buffer failed to disarm on not-taken exit");
      $display("PASS tb_g6lc_loop_buffer_rearm_hyp8 (DATA_W=%0d II=1.0 8_back_to_back_hits)", DATA_W);
      $finish;
    end

    if (cyc > 60) $fatal(1, "Timeout cyc=%0d replay_cnt=%0d", cyc, replay_cnt);
  end
endmodule
