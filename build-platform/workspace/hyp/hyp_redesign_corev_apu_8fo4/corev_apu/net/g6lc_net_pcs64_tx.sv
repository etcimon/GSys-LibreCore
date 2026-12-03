// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// 10GBASE-R 64B/66B block encoder. The encoded interface is block-aligned:
// encoded_hdr_o carries the two synchronization bits in the same vector order
// used by common FPGA PCS implementations (2'b10 for data, 2'b01 for control)
// and encoded_data_o carries the 64-bit block payload with the block-type byte
// in bits [7:0] for control blocks. Scrambling, bit serialization, gearboxing,
// and block synchronization are separate physical-layer stages.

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

  function automatic logic [6:0] encode_ctrl(input logic [7:0] bytev);
    begin
      unique case (bytev)
        XGMII_IDLE:  encode_ctrl = CTRL_IDLE;
        XGMII_LPI:   encode_ctrl = CTRL_LPI;
        XGMII_ERROR: encode_ctrl = CTRL_ERROR;
        XGMII_RES_0: encode_ctrl = CTRL_RES_0;
        XGMII_RES_1: encode_ctrl = CTRL_RES_1;
        XGMII_RES_2: encode_ctrl = CTRL_RES_2;
        XGMII_RES_3: encode_ctrl = CTRL_RES_3;
        XGMII_RES_4: encode_ctrl = CTRL_RES_4;
        XGMII_RES_5: encode_ctrl = CTRL_RES_5;
        default:     encode_ctrl = CTRL_ERROR;
      endcase
    end
  endfunction

  function automatic logic ctrl_byte_legal(input logic [7:0] bytev);
    begin
      unique case (bytev)
        XGMII_IDLE, XGMII_LPI, XGMII_ERROR, XGMII_START, XGMII_TERM, XGMII_SEQ_OS,
        XGMII_RES_0, XGMII_RES_1, XGMII_RES_2, XGMII_RES_3, XGMII_RES_4, XGMII_RES_5: ctrl_byte_legal = 1'b1;
        default: ctrl_byte_legal = 1'b0;
      endcase
    end
  endfunction

  logic [55:0] encoded_ctrl;
  logic [7:0]  ctrl_illegal;
  logic [63:0] encoded_data_v;
  logic [1:0]  encoded_hdr_v;
  logic        bad_block_v;

  always_comb begin
    encoded_ctrl = '0;
    ctrl_illegal = '0;
    for (int lane = 0; lane < 8; lane++) begin
      encoded_ctrl[lane*7 +: 7] = encode_ctrl(xgmii_txd_i[lane*8 +: 8]);
      ctrl_illegal[lane] = xgmii_txc_i[lane] && !ctrl_byte_legal(xgmii_txd_i[lane*8 +: 8]);
    end

    encoded_data_v = {encoded_ctrl, BLOCK_TYPE_CTRL};
    encoded_hdr_v = SYNC_CTRL;
    bad_block_v = |ctrl_illegal;

    if (xgmii_txc_i == 8'h00) begin
      encoded_data_v = xgmii_txd_i;
      encoded_hdr_v = SYNC_DATA;
      bad_block_v = 1'b0;
    end else if (xgmii_txc_i == 8'h01 && xgmii_txd_i[7:0] == XGMII_START) begin
      encoded_data_v = {xgmii_txd_i[63:8], BLOCK_TYPE_START_0};
    end else if (xgmii_txc_i == 8'h1f && xgmii_txd_i[39:32] == XGMII_START) begin
      encoded_data_v = {xgmii_txd_i[63:40], 4'd0, encoded_ctrl[27:0], BLOCK_TYPE_START_4};
    end else if (xgmii_txc_i == 8'h11 && xgmii_txd_i[7:0] == XGMII_SEQ_OS && xgmii_txd_i[39:32] == XGMII_START) begin
      encoded_data_v = {xgmii_txd_i[63:40], 4'd0, O_SEQ_OS, xgmii_txd_i[31:8], BLOCK_TYPE_OS_START};
    end else if (xgmii_txc_i == 8'h11 && xgmii_txd_i[7:0] == XGMII_SEQ_OS && xgmii_txd_i[39:32] == XGMII_SEQ_OS) begin
      encoded_data_v = {xgmii_txd_i[63:40], O_SEQ_OS, O_SEQ_OS, xgmii_txd_i[31:8], BLOCK_TYPE_OS_04};
    end else if (xgmii_txc_i == 8'hf1 && xgmii_txd_i[7:0] == XGMII_SEQ_OS) begin
      encoded_data_v = {encoded_ctrl[55:28], O_SEQ_OS, xgmii_txd_i[31:8], BLOCK_TYPE_OS_0};
    end else if (xgmii_txc_i == 8'h1f && xgmii_txd_i[39:32] == XGMII_SEQ_OS) begin
      encoded_data_v = {xgmii_txd_i[63:40], O_SEQ_OS, encoded_ctrl[27:0], BLOCK_TYPE_OS_4};
    end else if (xgmii_txc_i == 8'hff && xgmii_txd_i[7:0] == XGMII_TERM) begin
      encoded_data_v = {encoded_ctrl[55:7], 7'd0, BLOCK_TYPE_TERM_0};
    end else if (xgmii_txc_i == 8'hfe && xgmii_txd_i[15:8] == XGMII_TERM) begin
      encoded_data_v = {encoded_ctrl[55:14], 6'd0, xgmii_txd_i[7:0], BLOCK_TYPE_TERM_1};
    end else if (xgmii_txc_i == 8'hfc && xgmii_txd_i[23:16] == XGMII_TERM) begin
      encoded_data_v = {encoded_ctrl[55:21], 5'd0, xgmii_txd_i[15:0], BLOCK_TYPE_TERM_2};
    end else if (xgmii_txc_i == 8'hf8 && xgmii_txd_i[31:24] == XGMII_TERM) begin
      encoded_data_v = {encoded_ctrl[55:28], 4'd0, xgmii_txd_i[23:0], BLOCK_TYPE_TERM_3};
    end else if (xgmii_txc_i == 8'hf0 && xgmii_txd_i[39:32] == XGMII_TERM) begin
      encoded_data_v = {encoded_ctrl[55:35], 3'd0, xgmii_txd_i[31:0], BLOCK_TYPE_TERM_4};
    end else if (xgmii_txc_i == 8'he0 && xgmii_txd_i[47:40] == XGMII_TERM) begin
      encoded_data_v = {encoded_ctrl[55:42], 2'd0, xgmii_txd_i[39:0], BLOCK_TYPE_TERM_5};
    end else if (xgmii_txc_i == 8'hc0 && xgmii_txd_i[55:48] == XGMII_TERM) begin
      encoded_data_v = {encoded_ctrl[55:49], 1'd0, xgmii_txd_i[47:0], BLOCK_TYPE_TERM_6};
    end else if (xgmii_txc_i == 8'h80 && xgmii_txd_i[63:56] == XGMII_TERM) begin
      encoded_data_v = {xgmii_txd_i[55:0], BLOCK_TYPE_TERM_7};
    end else if (xgmii_txc_i != 8'hff) begin
      bad_block_v = 1'b1;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      encoded_data_o <= {56'h0, BLOCK_TYPE_CTRL};
      encoded_hdr_o <= SYNC_CTRL;
      bad_block_o <= 1'b0;
    end else begin
      encoded_data_o <= encoded_data_v;
      encoded_hdr_o <= encoded_hdr_v;
      bad_block_o <= bad_block_v;
    end
  end

endmodule
