// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// CAN error confinement leaf (hyp8 8-FO4 redesign v2: Rank-0 cycle-exact).
// Adds A134 bo_last_bit_q / bo_last_grp_q companion flags so bo_recover is a
// zero-comparator 4-input AND, keeping p_tec / p_rec free of bus-off compare
// chains (H-PT1 / A134).

module g6lc_can_err (
    input  logic       clk_i,
    input  logic       rst_ni,
    input  logic       enable_i,
    input  logic       listen_only_i,
    input  logic       slot_valid_i,
    input  logic       slot_bit_i,
    input  logic       rx_err_i,
    input  logic       tx_err_i,
    input  logic       tx_done_i,
    input  logic       rx_done_i,
    input  logic       tx_active_i,
    output logic       teardown_o,
    output logic       flag_pull_o,
    output logic [7:0] tec_o,
    output logic [7:0] rec_o,
    output logic       passive_o,
    output logic       busoff_o
);

  logic [8:0] tec, rec;
  logic       sigact;
  logic [3:0] flagn;
  logic [3:0] delcnt;
  logic       psv;
  logic       busoff_q;
  logic [3:0] bo_bits;
  logic [7:0] bo_grps;
  logic       bo_bit10_q;   // A134: bo_bits == 4'd10
  logic       bo_grp127_q;  // A134: bo_grps == 8'd127

  assign tec_o       = tec[8] ? 8'hff : tec[7:0];
  assign rec_o       = rec[8] ? 8'hff : rec[7:0];
  assign passive_o   = tec[8] || tec[7] || rec[8] || rec[7];
  assign busoff_o    = busoff_q;
  assign teardown_o  = sigact;
  assign flag_pull_o = sigact && !psv && (flagn < 4'd6) && !listen_only_i;

  wire evt          = rx_err_i || tx_err_i;
  wire err_start    = enable_i && evt && !sigact && !busoff_q;
  wire bo_recover   = enable_i && busoff_q && slot_valid_i && slot_bit_i && bo_bit10_q && bo_grp127_q;

  wire tec_sat8     = &tec[8:3];
  wire tec_ge248    = tec[8] || (&tec[7:3]);
  wire rec_sat1     = &rec;
  wire enter_busoff = err_start && tx_err_i && tec_ge248;

  // Precompute flop-only candidate step values outside the priority-enable chain
  wire [8:0] tec_p8_sat = tec_sat8 ? 9'd511 : (tec + 9'd8);
  wire [8:0] tec_m1     = tec - 9'd1;
  wire [8:0] rec_p1_sat = rec_sat1 ? 9'd511 : (rec + 9'd1);
  wire [8:0] rec_m1     = rec - 9'd1;
  wire       tec_nz     = |tec;
  wire       rec_nz     = |rec;
  wire       tec_clr    = !enable_i || bo_recover;
  wire       tec_inc    = !tec_clr && err_start && tx_err_i;
  wire       tec_dec    = !tec_clr && !tec_inc && tx_done_i && tec_nz;
  wire       rec_inc    = !tec_clr && err_start && !tx_err_i;
  wire       rec_dec    = !tec_clr && !rec_inc && rx_done_i && rec_nz;

  // Domain 1: TEC counter (flat one-hot next-value select)
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_tec
    if (!rst_ni) begin
      tec <= 9'd0;
    end else if (tec_clr || tec_inc || tec_dec) begin
      tec <= ({9{tec_inc}} & tec_p8_sat) | ({9{tec_dec}} & tec_m1);
    end
  end

  // Domain 2: REC counter (flat one-hot next-value select)
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rec
    if (!rst_ni) begin
      rec <= 9'd0;
    end else if (tec_clr || rec_inc || rec_dec) begin
      rec <= ({9{rec_inc}} & rec_p1_sat) | ({9{rec_dec}} & rec_m1);
    end
  end

  // Domain 3a/3b: split `sigact`/`psv` vs `flagn`/`delcnt` (<10.0 FO4!)
  wire sig_step    = enable_i && sigact && slot_valid_i;
  wire flag_phase  = (flagn < 4'd6);
  wire del_done    = !flag_phase && slot_bit_i && (delcnt >= 4'd7);

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_sig_state
    if (!rst_ni) begin
      sigact <= 1'b0;
      psv    <= 1'b0;
    end else if (!enable_i || (sig_step && del_done)) begin
      sigact <= 1'b0;
    end else if (!sigact && err_start) begin
      sigact <= 1'b1;
      psv    <= passive_o;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_sig_cnts
    if (!rst_ni) begin
      flagn  <= 4'd0;
      delcnt <= 4'd0;
    end else if (sig_step) begin
      if (flag_phase)      flagn  <= flagn + 4'd1;
      else if (del_done)   begin flagn <= 4'd0; delcnt <= 4'd0; end
      else if (slot_bit_i) delcnt <= delcnt + 4'd1;
      else                 delcnt <= 4'd0;
    end else if (enable_i && !sigact && err_start) begin
      flagn  <= 4'd0;
      delcnt <= 4'd0;
    end
  end

  // Domain 4a: Bus-off bit counter & A134 bo_bit10_q
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_bo_bits
    if (!rst_ni) begin
      bo_bits    <= 4'd0;
      bo_bit10_q <= 1'b0;
    end else if (!enable_i) begin
      bo_bits    <= 4'd0;
      bo_bit10_q <= 1'b0;
    end else if (busoff_q && slot_valid_i) begin
      if (!slot_bit_i || bo_bit10_q) begin
        bo_bits    <= 4'd0;
        bo_bit10_q <= 1'b0;
      end else begin
        bo_bits    <= bo_bits + 4'd1;
        bo_bit10_q <= (bo_bits == 4'd9);
      end
    end
  end

  // Domain 4b: Bus-off state, group counter & A134 bo_grp127_q
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_bo_grps
    if (!rst_ni) begin
      busoff_q    <= 1'b0;
      bo_grps     <= 8'd0;
      bo_grp127_q <= 1'b0;
    end else if (!enable_i) begin
      busoff_q    <= 1'b0;
      bo_grps     <= 8'd0;
      bo_grp127_q <= 1'b0;
    end else if (busoff_q && slot_valid_i && slot_bit_i && bo_bit10_q) begin
      if (bo_grp127_q) begin
        busoff_q    <= 1'b0;
        bo_grps     <= 8'd0;
        bo_grp127_q <= 1'b0;
      end else begin
        bo_grps     <= bo_grps + 8'd1;
        bo_grp127_q <= (bo_grps == 8'd126);
      end
    end else if (enter_busoff) begin
      busoff_q <= 1'b1;
    end
  end

  logic unused_tx_active;
  assign unused_tx_active = tx_active_i;

endmodule
