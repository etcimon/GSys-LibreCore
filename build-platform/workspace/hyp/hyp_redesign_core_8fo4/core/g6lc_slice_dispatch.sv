// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// U4 slice dispatch top: IST + steer + A/B IQs + RMT + select.
//
// Sits between the scoreboard's dispatch stream and issue_read_operands.
// Scoreboard allocates in program order on dispatch_ack (issue_ack into SB);
// this module may present A-queue heads to IRO ahead of older B heads when
// the RMT says operands are ready and runahead < SliceMaxRunahead.
//
// Invariants:
//   * No associative wakeup — only FIFO heads are candidates.
//   * IST is a hint (flush anytime).
//   * Retire order remains scoreboard/commit (program-order alloc).

module g6lc_slice_dispatch
  import g6lc_core_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter type scoreboard_entry_t = logic
) (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic flush_i,              // full pipeline flush → clear IQs/IST/RMT
    input  logic flush_unissued_i,     // stop new dispatch; keep IQ contents
    // From scoreboard dispatch stream (program order, trans_id already set)
    input  scoreboard_entry_t [G6LCCfg.NrIssuePorts-1:0]       dispatch_sbe_i,
    input  logic              [G6LCCfg.NrIssuePorts-1:0][31:0] dispatch_orig_i,
    input  logic              [G6LCCfg.NrIssuePorts-1:0]       dispatch_valid_i,
    output logic              [G6LCCfg.NrIssuePorts-1:0]       dispatch_ack_o,
    // To issue_read_operands
    output scoreboard_entry_t [G6LCCfg.NrIssuePorts-1:0]       issue_sbe_o,
    output logic              [G6LCCfg.NrIssuePorts-1:0][31:0] issue_orig_o,
    output logic              [G6LCCfg.NrIssuePorts-1:0]       issue_valid_o,
    input  logic              [G6LCCfg.NrIssuePorts-1:0]       issue_ack_i,
    // Complete (writeback) for RMT
    input  logic [G6LCCfg.NrWbPorts-1:0]                            wb_valid_i,
    input  logic [G6LCCfg.NrWbPorts-1:0][G6LCCfg.TRANS_ID_BITS-1:0] wb_id_i
);

  // ---- IST ----
  logic ist_is_slice;
  logic train_valid;
  logic [G6LCCfg.VLEN-1:0] train_pc;

  g6lc_slice_ist #(
      .G6LCCfg   (G6LCCfg),
      .NR_ENTRIES(G6LCCfg.SliceIstEntries)
  ) i_ist (
      .clk_i,
      .rst_ni,
      .flush_i         (flush_i),
      .lookup_pc_i     (dispatch_sbe_i[0].pc),
      .is_slice_o      (ist_is_slice),
      .train_valid_i   (train_valid),
      .train_pc_i      (train_pc),
      .train_is_slice_i(1'b1)
  );

  // Train IST on every LOAD dispatch (seed the address-slice set)
  assign train_valid = dispatch_valid_i[0] && dispatch_ack_o[0] &&
                       (dispatch_sbe_i[0].fu == LOAD);
  assign train_pc    = dispatch_sbe_i[0].pc;

  // ---- Steer ----
  logic to_a;
  g6lc_slice_steer #(
      .G6LCCfg(G6LCCfg),
      .scoreboard_entry_t(scoreboard_entry_t)
  ) i_steer (
      .instr_i       (dispatch_sbe_i[0]),
      .ist_is_slice_i(ist_is_slice),
      .to_a_o        (to_a),
      .is_load_o     ()
  );

  // ---- Dual IQs ----
  logic a_ready, b_ready;
  logic a_head_valid, b_head_valid;
  scoreboard_entry_t a_head_sbe, b_head_sbe;
  logic [31:0] a_head_orig, b_head_orig;
  logic [G6LCCfg.TRANS_ID_BITS-1:0] a_head_age, b_head_age;
  logic a_pop, b_pop;
  logic a_push, b_push;

  g6lc_slice_iq #(
      .G6LCCfg(G6LCCfg),
      .DEPTH  (G6LCCfg.SliceAiqDepth),
      .scoreboard_entry_t(scoreboard_entry_t)
  ) i_a_iq (
      .clk_i,
      .rst_ni,
      .flush_i,
      .push_i      (a_push),
      .push_sbe_i  (dispatch_sbe_i[0]),
      .push_orig_i (dispatch_orig_i[0]),
      .push_age_i  (dispatch_sbe_i[0].trans_id),
      .ready_o     (a_ready),
      .head_valid_o(a_head_valid),
      .head_sbe_o  (a_head_sbe),
      .head_orig_o (a_head_orig),
      .head_age_o  (a_head_age),
      .pop_i       (a_pop),
      .count_o     ()
  );

  g6lc_slice_iq #(
      .G6LCCfg(G6LCCfg),
      .DEPTH  (G6LCCfg.SliceBiqDepth),
      .scoreboard_entry_t(scoreboard_entry_t)
  ) i_b_iq (
      .clk_i,
      .rst_ni,
      .flush_i,
      .push_i      (b_push),
      .push_sbe_i  (dispatch_sbe_i[0]),
      .push_orig_i (dispatch_orig_i[0]),
      .push_age_i  (dispatch_sbe_i[0].trans_id),
      .ready_o     (b_ready),
      .head_valid_o(b_head_valid),
      .head_sbe_o  (b_head_sbe),
      .head_orig_o (b_head_orig),
      .head_age_o  (b_head_age),
      .pop_i       (b_pop),
      .count_o     ()
  );

  // Do not accept new dispatch while unissued flush is asserted (SB also gates).
  assign a_push = dispatch_valid_i[0] && to_a && a_ready && !flush_unissued_i;
  assign b_push = dispatch_valid_i[0] && !to_a && b_ready && !flush_unissued_i;
  assign dispatch_ack_o[0] = a_push | b_push;

  for (genvar p = 1; p < G6LCCfg.NrIssuePorts; p++) begin : gen_port_stall
    assign dispatch_ack_o[p] = 1'b0;
  end

  // ---- RMT (shared state, dual query) ----
  logic a_rs1_ready, a_rs2_ready, b_rs1_ready, b_rs2_ready;
  logic rmt_complete;
  logic [G6LCCfg.TRANS_ID_BITS-1:0] rmt_complete_id;

  always_comb begin
    rmt_complete    = 1'b0;
    rmt_complete_id = '0;
    for (int unsigned w = 0; w < G6LCCfg.NrWbPorts; w++) begin
      if (wb_valid_i[w]) begin
        rmt_complete    = 1'b1;
        rmt_complete_id = wb_id_i[w];
      end
    end
  end

  g6lc_slice_rmt #(
      .G6LCCfg(G6LCCfg)
  ) i_rmt (
      .clk_i,
      .rst_ni,
      .flush_i,
      .alloc_i         (dispatch_ack_o[0]),
      .alloc_rd_i      (dispatch_sbe_i[0].rd),
      .alloc_rd_is_fp_i(G6LCCfg.FpPresent && is_rd_fpr(dispatch_sbe_i[0].op)),
      .alloc_from_a_i  (to_a),
      .alloc_id_i      (dispatch_sbe_i[0].trans_id),
      .complete_i      (rmt_complete),
      .complete_id_i   (rmt_complete_id),
      .a_rs1_i         (a_head_sbe.rs1),
      .a_rs1_is_fp_i   (G6LCCfg.FpPresent && is_rs1_fpr(a_head_sbe.op)),
      .a_rs2_i         (a_head_sbe.rs2),
      .a_rs2_is_fp_i   (G6LCCfg.FpPresent && is_rs2_fpr(a_head_sbe.op)),
      .a_rs1_ready_o   (a_rs1_ready),
      .a_rs2_ready_o   (a_rs2_ready),
      .b_rs1_i         (b_head_sbe.rs1),
      .b_rs1_is_fp_i   (G6LCCfg.FpPresent && is_rs1_fpr(b_head_sbe.op)),
      .b_rs2_i         (b_head_sbe.rs2),
      .b_rs2_is_fp_i   (G6LCCfg.FpPresent && is_rs2_fpr(b_head_sbe.op)),
      .b_rs1_ready_o   (b_rs1_ready),
      .b_rs2_ready_o   (b_rs2_ready)
  );

  logic a_op_ready, b_op_ready;
  assign a_op_ready = a_head_valid && a_rs1_ready && a_rs2_ready;
  assign b_op_ready = b_head_valid && b_rs1_ready && b_rs2_ready;

  // ---- Runahead counter ----
  localparam int unsigned RA_W = G6LCCfg.TRANS_ID_BITS + 1;
  logic [RA_W-1:0] runahead_q, runahead_d;
  logic issue_a, issue_b;

  // Flat parallel issue_a / issue_b + A146 byte-sliced issue_sbe_o / issue_orig_o (<14 FO4 vs 28.32 FO4!)
  wire a_le_b   = (a_head_age <= b_head_age);
  wire b_le_a   = (b_head_age <= a_head_age);
  wire ra_ok    = (runahead_q < RA_W'(G6LCCfg.SliceMaxRunahead));
  wire iss_a_w  = a_op_ready & (b_op_ready ? a_le_b : (~b_head_valid | a_le_b | ra_ok));
  wire iss_b_w  = b_op_ready & (a_op_ready ? ~a_le_b : (~a_head_valid | b_le_a));
  assign issue_a = iss_a_w;
  assign issue_b = iss_b_w;

  assign a_pop = iss_a_w & issue_ack_i[0];
  assign b_pop = iss_b_w & issue_ack_i[0];

  localparam int unsigned SBE_SL_W = $bits(scoreboard_entry_t);
  wire [SBE_SL_W-1:0] a_sbe_b = a_head_sbe;
  wire [SBE_SL_W-1:0] b_sbe_b = b_head_sbe;
  logic [SBE_SL_W-1:0] out_sbe0_b;
  for (genvar bg = 0; bg < (SBE_SL_W + 7) / 8; bg++) begin : gen_sl_sbe_b
    localparam int unsigned LO = bg * 8;
    localparam int unsigned HI = ((LO + 7) < SBE_SL_W) ? (LO + 7) : (SBE_SL_W - 1);
    localparam int unsigned LW = HI - LO + 1;
    logic ia_b, ib_b;
    assign ia_b = iss_a_w;
    assign ib_b = iss_b_w;
    assign out_sbe0_b[HI:LO] = ({LW{ia_b}} & a_sbe_b[HI:LO]) | ({LW{ib_b}} & b_sbe_b[HI:LO]);
  end
  assign issue_sbe_o[0] = scoreboard_entry_t'(out_sbe0_b);
  for (genvar bg = 0; bg < 4; bg++) begin : gen_sl_orig_b
    logic ia_b, ib_b;
    assign ia_b = iss_a_w;
    assign ib_b = iss_b_w;
    assign issue_orig_o[0][bg*8 +: 8] =
        ({8{ia_b}} & a_head_orig[bg*8 +: 8]) | ({8{ib_b}} & b_head_orig[bg*8 +: 8]);
  end
  assign issue_valid_o[0] = iss_a_w | iss_b_w;
  for (genvar gp = 1; gp < G6LCCfg.NrIssuePorts; gp++) begin : gen_sl_unused_p
    assign issue_sbe_o[gp]   = '0;
    assign issue_orig_o[gp]  = '0;
    assign issue_valid_o[gp] = 1'b0;
  end

  always_comb begin
    runahead_d = runahead_q;
    if (flush_i) begin
      runahead_d = '0;
    end else begin
      if (a_pop && b_head_valid && (a_head_age > b_head_age))
        runahead_d = runahead_q + RA_W'(1);
      if (b_pop && runahead_q != '0)
        runahead_d = runahead_q - RA_W'(1);
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) runahead_q <= '0;
    else runahead_q <= runahead_d;
  end

endmodule
