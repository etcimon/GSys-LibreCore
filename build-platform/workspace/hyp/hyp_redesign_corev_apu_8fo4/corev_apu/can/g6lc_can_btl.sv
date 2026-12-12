// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// CAN bit-timing leaf (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Precomputes bit_len_m1 and sample_pt as registered configuration shadows
// latched continuously (static while enabled) to break the 3-input adder +
// comparator chain on seg_cnt (H-RL3 / A134).

module g6lc_can_btl (
    input  logic       clk_i,
    input  logic       rst_ni,
    input  logic       enable_i,
    input  logic [7:0] brp_i,
    input  logic [3:0] tseg1_i,
    input  logic [2:0] tseg2_i,
    input  logic       bus_i,
    input  logic       drive_i,
    input  logic       idle_i,
    output logic       slot_valid_o,
    output logic       slot_bit_o,
    output logic       bit_start_o
);

  logic [7:0] brp_cnt;
  logic       tq_tick;
  logic [4:0] seg_cnt;
  logic [4:0] bit_len_m1_q;
  logic [4:0] sample_pt_q;

  logic bus_q, bus_qq;
  wire  hard_sync = tq_tick && bus_qq && !bus_q && !drive_i && idle_i;

  // Latch derived timing bounds (tseg1/tseg2 are static in active mode;
  // live update while !enable_i covers reset-mode programming).
  wire [4:0] tseg1_p1_w   = {1'b0, tseg1_i} + 5'd1;
  wire [4:0] tseg2_p1_w   = {2'b0, tseg2_i} + 5'd1;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_cfg_shadow
    if (!rst_ni) begin
      bit_len_m1_q <= 5'd2;
      sample_pt_q  <= 5'd1;
    end else begin
      sample_pt_q  <= tseg1_p1_w;
      bit_len_m1_q <= tseg1_p1_w + tseg2_p1_w;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_brp
    if (!rst_ni) begin
      brp_cnt <= 8'd0;
      tq_tick <= 1'b0;
    end else begin
      tq_tick <= 1'b0;
      if (!enable_i) begin
        brp_cnt <= 8'd0;
      end else if (brp_cnt >= brp_i) begin
        brp_cnt <= 8'd0;
        tq_tick <= 1'b1;
      end else begin
        brp_cnt <= brp_cnt + 8'd1;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_bus_hist
    if (!rst_ni) begin
      bus_q  <= 1'b1;
      bus_qq <= 1'b1;
    end else if (tq_tick) begin
      bus_qq <= bus_q;
      bus_q  <= bus_i;
    end
  end

  wire seg_at_end  = (seg_cnt >= bit_len_m1_q);
  wire seg_eq_end  = (seg_cnt == bit_len_m1_q);
  wire sample_now  = enable_i && tq_tick && (seg_cnt == sample_pt_q);
  assign bit_start_o = enable_i && tq_tick && seg_eq_end;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_seg
    if (!rst_ni) begin
      seg_cnt <= 5'd0;
    end else if (!enable_i) begin
      seg_cnt <= 5'd0;
    end else if (hard_sync) begin
      seg_cnt <= 5'd1;
    end else if (tq_tick) begin
      seg_cnt <= seg_at_end ? 5'd0 : (seg_cnt + 5'd1);
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_slot
    if (!rst_ni) begin
      slot_valid_o <= 1'b0;
      slot_bit_o   <= 1'b1;
    end else begin
      slot_valid_o <= sample_now;
      if (sample_now) slot_bit_o <= bus_i;
    end
  end

endmodule
