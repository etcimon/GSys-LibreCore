// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// 10GBASE-R 64B/66B block encoder. FO4-optimized (Rank-0, ALGORITHMS-EXPERTS
// Part XII / A140): parallel genvar per-lane 7-bit control encoders + flat
// unique case(xgmii_txc_i) block-type mux replacing the 16-deep if/else chain.

module g6lc_net_pcs64_tx (
  input  logic        clk_i,
  input  logic        rst_ni,
  input  logic [63:0] xgmii_txd_i,
  input  logic [7:0]  xgmii_txc_i,
  output logic [63:0] encoded_data_o,
  output logic [1:0]  encoded_hdr_o,
  output logic        bad_block_o
);

  localparam logic [7:0] XGMII_IDLE  = 8'h07;
  localparam logic [7:0] XGMII_LPI   = 8'h06;
  localparam logic [7:0] XGMII_START = 8'hfb;
  localparam logic [7:0] XGMII_TERM  = 8'hfd;
  localparam logic [7:0] XGMII_ERROR = 8'hfe;
  localparam logic [7:0] XGMII_SEQ_OS = 8'h9c;
  localparam logic [7:0] XGMII_RES_0 = 8'h1c;
  localparam logic [7:0] XGMII_RES_1 = 8'h3c;
  localparam logic [7:0] XGMII_RES_2 = 8'h7c;
  localparam logic [7:0] XGMII_RES_3 = 8'hbc;
  localparam logic [7:0] XGMII_RES_4 = 8'hdc;
  localparam logic [7:0] XGMII_RES_5 = 8'hf7;

  localparam logic [6:0] CTRL_IDLE  = 7'h00;
  localparam logic [6:0] CTRL_LPI   = 7'h06;
  localparam logic [6:0] CTRL_ERROR = 7'h1e;
  localparam logic [6:0] CTRL_RES_0 = 7'h2d;
  localparam logic [6:0] CTRL_RES_1 = 7'h33;
  localparam logic [6:0] CTRL_RES_2 = 7'h4b;
  localparam logic [6:0] CTRL_RES_3 = 7'h55;
  localparam logic [6:0] CTRL_RES_4 = 7'h66;
  localparam logic [6:0] CTRL_RES_5 = 7'h78;

  localparam logic [3:0] O_SEQ_OS = 4'h0;
  localparam logic [1:0] SYNC_DATA = 2'b10;
  localparam logic [1:0] SYNC_CTRL = 2'b01;

  localparam logic [7:0] BLOCK_TYPE_CTRL     = 8'h1e;
  localparam logic [7:0] BLOCK_TYPE_OS_4     = 8'h2d;
  localparam logic [7:0] BLOCK_TYPE_START_4  = 8'h33;
  localparam logic [7:0] BLOCK_TYPE_OS_START = 8'h66;
  localparam logic [7:0] BLOCK_TYPE_OS_04    = 8'h55;
  localparam logic [7:0] BLOCK_TYPE_START_0  = 8'h78;
  localparam logic [7:0] BLOCK_TYPE_OS_0     = 8'h4b;
  localparam logic [7:0] BLOCK_TYPE_TERM_0   = 8'h87;
  localparam logic [7:0] BLOCK_TYPE_TERM_1   = 8'h99;
  localparam logic [7:0] BLOCK_TYPE_TERM_2   = 8'haa;
  localparam logic [7:0] BLOCK_TYPE_TERM_3   = 8'hb4;
  localparam logic [7:0] BLOCK_TYPE_TERM_4   = 8'hcc;
  localparam logic [7:0] BLOCK_TYPE_TERM_5   = 8'hd2;
  localparam logic [7:0] BLOCK_TYPE_TERM_6   = 8'he1;
  localparam logic [7:0] BLOCK_TYPE_TERM_7   = 8'hff;

  logic [55:0] encoded_ctrl;
  logic [7:0]  ctrl_illegal;
  logic [63:0] encoded_data_v;
  logic [1:0]  encoded_hdr_v;
  logic        bad_block_v;

  // Parallel per-lane 7-bit control encoding & legality check (zero serial loop)
  for (genvar gl = 0; gl < 8; gl++) begin : gen_lane_enc
    wire [7:0] b = xgmii_txd_i[gl*8 +: 8];
    logic [6:0] enc;
    logic legal;
    always_comb begin
      legal = 1'b1;
      unique case (b)
        XGMII_IDLE:   enc = CTRL_IDLE;
        XGMII_LPI:    enc = CTRL_LPI;
        XGMII_ERROR:  enc = CTRL_ERROR;
        XGMII_RES_0:  enc = CTRL_RES_0;
        XGMII_RES_1:  enc = CTRL_RES_1;
        XGMII_RES_2:  enc = CTRL_RES_2;
        XGMII_RES_3:  enc = CTRL_RES_3;
        XGMII_RES_4:  enc = CTRL_RES_4;
        XGMII_RES_5:  enc = CTRL_RES_5;
        XGMII_START, XGMII_TERM, XGMII_SEQ_OS: enc = CTRL_ERROR;
        default: begin enc = CTRL_ERROR; legal = 1'b0; end
      endcase
    end
    assign encoded_ctrl[gl*7 +: 7] = enc;
    assign ctrl_illegal[gl] = xgmii_txc_i[gl] && !legal;
  end

  wire any_illegal = |ctrl_illegal;
  wire l0_start = (xgmii_txd_i[7:0]   == XGMII_START);
  wire l4_start = (xgmii_txd_i[39:32] == XGMII_START);
  wire l0_os    = (xgmii_txd_i[7:0]   == XGMII_SEQ_OS);
  wire l4_os    = (xgmii_txd_i[39:32] == XGMII_SEQ_OS);
  wire [7:0] lane_is_term;
  for (genvar gt = 0; gt < 8; gt++) begin : gen_term_cmp
    assign lane_is_term[gt] = (xgmii_txd_i[gt*8 +: 8] == XGMII_TERM);
  end

  // H-PT1/H-PT3: parallel sub-muxes for TERM_0..7 vs DATA/START/OS/CTRL
  logic [63:0] term_data_v, ctrl_data_v;
  logic        is_term_mask, term_bad_v, ctrl_bad_v;
  wire [63:0]  ctrl_all_data = {encoded_ctrl, BLOCK_TYPE_CTRL};

  always_comb begin : p_term_mux
    is_term_mask = 1'b1;
    term_bad_v   = any_illegal;
    term_data_v  = ctrl_all_data;
    unique case (xgmii_txc_i)
      8'hff: if (lane_is_term[0]) term_data_v = {encoded_ctrl[55:7],  7'd0, BLOCK_TYPE_TERM_0};
      8'hfe: if (lane_is_term[1]) term_data_v = {encoded_ctrl[55:14], 6'd0, xgmii_txd_i[7:0],  BLOCK_TYPE_TERM_1}; else term_bad_v = 1'b1;
      8'hfc: if (lane_is_term[2]) term_data_v = {encoded_ctrl[55:21], 5'd0, xgmii_txd_i[15:0], BLOCK_TYPE_TERM_2}; else term_bad_v = 1'b1;
      8'hf8: if (lane_is_term[3]) term_data_v = {encoded_ctrl[55:28], 4'd0, xgmii_txd_i[23:0], BLOCK_TYPE_TERM_3}; else term_bad_v = 1'b1;
      8'hf0: if (lane_is_term[4]) term_data_v = {encoded_ctrl[55:35], 3'd0, xgmii_txd_i[31:0], BLOCK_TYPE_TERM_4}; else term_bad_v = 1'b1;
      8'he0: if (lane_is_term[5]) term_data_v = {encoded_ctrl[55:42], 2'd0, xgmii_txd_i[39:0], BLOCK_TYPE_TERM_5}; else term_bad_v = 1'b1;
      8'hc0: if (lane_is_term[6]) term_data_v = {encoded_ctrl[55:49], 1'd0, xgmii_txd_i[47:0], BLOCK_TYPE_TERM_6}; else term_bad_v = 1'b1;
      8'h80: if (lane_is_term[7]) term_data_v = {xgmii_txd_i[55:0], BLOCK_TYPE_TERM_7}; else term_bad_v = 1'b1;
      default: is_term_mask = 1'b0;
    endcase
  end

  always_comb begin : p_ctrl_mux
    ctrl_data_v = ctrl_all_data;
    ctrl_bad_v  = any_illegal;
    unique case (xgmii_txc_i)
      8'h00: begin
        ctrl_data_v = xgmii_txd_i;
        ctrl_bad_v  = 1'b0;
      end
      8'h01: begin
        if (l0_start) ctrl_data_v = {xgmii_txd_i[63:8], BLOCK_TYPE_START_0};
        else          ctrl_bad_v  = 1'b1;
      end
      8'h1f: begin
        if (l4_start)   ctrl_data_v = {xgmii_txd_i[63:40], 4'd0, encoded_ctrl[27:0], BLOCK_TYPE_START_4};
        else if (l4_os) ctrl_data_v = {xgmii_txd_i[63:40], O_SEQ_OS, encoded_ctrl[27:0], BLOCK_TYPE_OS_4};
        else            ctrl_bad_v  = 1'b1;
      end
      8'h11: begin
        if (l0_os && l4_start)   ctrl_data_v = {xgmii_txd_i[63:40], 4'd0, O_SEQ_OS, xgmii_txd_i[31:8], BLOCK_TYPE_OS_START};
        else if (l0_os && l4_os) ctrl_data_v = {xgmii_txd_i[63:40], O_SEQ_OS, O_SEQ_OS, xgmii_txd_i[31:8], BLOCK_TYPE_OS_04};
        else                     ctrl_bad_v  = 1'b1;
      end
      8'hf1: begin
        if (l0_os) ctrl_data_v = {encoded_ctrl[55:28], O_SEQ_OS, xgmii_txd_i[31:8], BLOCK_TYPE_OS_0};
        else       ctrl_bad_v  = 1'b1;
      end
      default: ctrl_bad_v = 1'b1;
    endcase
  end

  assign encoded_data_v = is_term_mask ? term_data_v : ctrl_data_v;
  assign encoded_hdr_v  = (xgmii_txc_i == 8'h00) ? SYNC_DATA : SYNC_CTRL;
  assign bad_block_v    = is_term_mask ? term_bad_v : ctrl_bad_v;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      encoded_data_o <= {{8{CTRL_IDLE}}, BLOCK_TYPE_CTRL};
      encoded_hdr_o  <= SYNC_CTRL;
      bad_block_o    <= 1'b0;
    end else begin
      encoded_data_o <= encoded_data_v;
      encoded_hdr_o  <= encoded_hdr_v;
      bad_block_o    <= bad_block_v;
    end
  end

endmodule
