// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Two RGB565 lines in front of g6lc_hdmi_scanout. One line is shown while
// the other is filled by a single 64-bit INCR burst (160 beats, stride
// 1280). Each beat writes four lanes, one address each, so a line is
// stored before the scanner needs the next one. The scanner is held until
// line 0 is in. HdmiEn=0 issues no AR. Not a shader, not ai_island, not a TMDS PHY.

module g6lc_hdmi_linebuf #(
  parameter bit          HdmiEn = 1'b0,
  parameter int unsigned HAct   = 640,
  parameter int unsigned VAct   = 480,
  parameter int unsigned Stride = 1280
) (
  input  logic        clk_i,
  input  logic        rst_ni,
  input  logic [31:0] base_i,
  output logic        run_o,
  input  logic        fb_re_i,
  input  logic [15:0] fb_x_i,
  input  logic [15:0] fb_y_i,
  output logic [15:0] fb_rdata_o,
  output logic        ar_valid_o,
  input  logic        ar_ready_i,
  output logic [31:0] ar_addr_o,
  output logic [7:0]  ar_len_o,
  output logic [2:0]  ar_size_o,
  output logic [1:0]  ar_burst_o,
  input  logic        r_valid_i,
  output logic        r_ready_o,
  input  logic [63:0] r_data_i,
  input  logic        r_last_i
);
  localparam int unsigned Beats = HAct / 4;

  if (!HdmiEn) begin : gen_off
    assign run_o      = 1'b0;
    assign fb_rdata_o = '0;
    assign ar_valid_o = 1'b0;
    assign ar_addr_o  = '0;
    assign ar_len_o   = '0;
    assign ar_size_o  = '0;
    assign ar_burst_o = '0;
    assign r_ready_o  = 1'b0;
    logic unused;
    assign unused = clk_i | rst_ni | (|base_i) | fb_re_i | (|fb_x_i) |
                    (|fb_y_i) | ar_ready_i | r_valid_i | (|r_data_i) | r_last_i;
  end else begin : gen_on
    // Lane k holds pixels x where x[1:0] == k. One write per lane per beat.
    // Depth is 256, not 160: a non-power-of-two array leaves the upper
    // read-mux addresses undriven, and check -assert rejects them. Beats
    // still occupy 0..159.
    localparam int unsigned LaneN = 256;
    logic [15:0] b0_0 [0:LaneN-1];
    logic [15:0] b0_1 [0:LaneN-1];
    logic [15:0] b0_2 [0:LaneN-1];
    logic [15:0] b0_3 [0:LaneN-1];
    logic [15:0] b1_0 [0:LaneN-1];
    logic [15:0] b1_1 [0:LaneN-1];
    logic [15:0] b1_2 [0:LaneN-1];
    logic [15:0] b1_3 [0:LaneN-1];
    logic [15:0] line0_q, line1_q;
    logic        valid0_q, valid1_q;
    logic        fetch_q, armed_q, which_q, run_q;
    logic [15:0] fetch_line_q;
    logic [31:0] line_off_q;     // running fetch_line_q * Stride (0 multipliers!)
    logic [7:0]  beat_q;
    logic [15:0] rdata_q;

    wire overwrite_ok = !which_q ? (!valid0_q || (run_q && fb_y_i > line0_q))
                                 : (!valid1_q || (run_q && fb_y_i > line1_q));
    wire [7:0] pixw   = fb_x_i[9:2];
    wire       r_beat = fetch_q && armed_q && r_valid_i;
    wire       r_end  = r_beat && r_last_i;

    assign run_o      = run_q;
    assign fb_rdata_o = rdata_q;
    assign ar_valid_o = fetch_q && !armed_q;
    assign ar_addr_o  = base_i + line_off_q;
    assign ar_len_o   = 8'(Beats - 1);
    assign ar_size_o  = 3'd3;
    assign ar_burst_o = 2'b01;
    assign r_ready_o  = fetch_q && armed_q;

    // H-PT1 Domain 1: AXI fetch FSM & running line-offset accumulator
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        valid0_q     <= 1'b0; valid1_q     <= 1'b0;
        line0_q      <= '0;   line1_q      <= '0;
        fetch_q      <= 1'b0; armed_q      <= 1'b0;
        which_q      <= 1'b0; run_q        <= 1'b0;
        fetch_line_q <= '0;   line_off_q   <= '0;
        beat_q       <= '0;
      end else begin
        if (!fetch_q && fetch_line_q < VAct && overwrite_ok) fetch_q <= 1'b1;
        if (fetch_q && !armed_q && ar_ready_i)               armed_q <= 1'b1;
        if (r_end) begin
          fetch_q      <= 1'b0;
          armed_q      <= 1'b0;
          beat_q       <= '0;
          if (!which_q) begin valid0_q <= 1'b1; line0_q <= fetch_line_q; end
          else          begin valid1_q <= 1'b1; line1_q <= fetch_line_q; end
          if (fetch_line_q == 16'd0) run_q <= 1'b1;
          fetch_line_q <= fetch_line_q + 16'd1;
          line_off_q   <= line_off_q + 32'(Stride);
          which_q      <= ~which_q;
        end else if (r_beat) begin
          beat_q <= beat_q + 8'd1;
        end
      end
    end

    // H-PT1 Domain 2: pixel read-out mux (decoupled from AXI fetch FSM)
    wire hit0 = valid0_q && (line0_q == fb_y_i);
    wire hit1 = valid1_q && (line1_q == fb_y_i);
    logic [15:0] lane0_rd, lane1_rd;
    always_comb begin
      unique case (fb_x_i[1:0])
        2'd0:    begin lane0_rd = b0_0[pixw]; lane1_rd = b1_0[pixw]; end
        2'd1:    begin lane0_rd = b0_1[pixw]; lane1_rd = b1_1[pixw]; end
        2'd2:    begin lane0_rd = b0_2[pixw]; lane1_rd = b1_2[pixw]; end
        default: begin lane0_rd = b0_3[pixw]; lane1_rd = b1_3[pixw]; end
      endcase
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) rdata_q <= '0;
      else if (fb_re_i && (hit0 || hit1)) rdata_q <= hit0 ? lane0_rd : lane1_rd;
    end

    // H-PT1 Domain 3: 4-way split SRAM write banks (each bank <= 3 FO4!)
    wire w_b0 = r_beat && !which_q;
    wire w_b1 = r_beat &&  which_q;
    always_ff @(posedge clk_i) begin if (w_b0) b0_0[beat_q] <= r_data_i[15:0];  end
    always_ff @(posedge clk_i) begin if (w_b0) b0_1[beat_q] <= r_data_i[31:16]; end
    always_ff @(posedge clk_i) begin if (w_b0) b0_2[beat_q] <= r_data_i[47:32]; end
    always_ff @(posedge clk_i) begin if (w_b0) b0_3[beat_q] <= r_data_i[63:48]; end
    always_ff @(posedge clk_i) begin if (w_b1) b1_0[beat_q] <= r_data_i[15:0];  end
    always_ff @(posedge clk_i) begin if (w_b1) b1_1[beat_q] <= r_data_i[31:16]; end
    always_ff @(posedge clk_i) begin if (w_b1) b1_2[beat_q] <= r_data_i[47:32]; end
    always_ff @(posedge clk_i) begin if (w_b1) b1_3[beat_q] <= r_data_i[63:48]; end
  end
endmodule
