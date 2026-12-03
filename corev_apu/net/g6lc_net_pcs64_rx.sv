// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// 10GBASE-R 64B/66B block decoder for block-aligned encoded data. This block
// inverse-maps the payload formats produced by g6lc_net_pcs64_tx. Bit-level
// descrambling, block synchronization, gearboxing, and serial alignment are
// separate physical-layer stages.

module g6lc_net_pcs64_rx (
  input  logic        clk_i,
  input  logic        rst_ni,
  input  logic [63:0] encoded_data_i,
  input  logic [1:0]  encoded_hdr_i,
  input  logic        valid_i,
  output logic [63:0] xgmii_rxd_o,
  output logic [7:0]  xgmii_rxc_o,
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

  function automatic logic [7:0] decode_ctrl(input logic [6:0] code);
    begin
      unique case (code)
        CTRL_IDLE:  decode_ctrl = XGMII_IDLE;
        CTRL_LPI:   decode_ctrl = XGMII_LPI;
        CTRL_ERROR: decode_ctrl = XGMII_ERROR;
        CTRL_RES_0: decode_ctrl = XGMII_RES_0;
        CTRL_RES_1: decode_ctrl = XGMII_RES_1;
        CTRL_RES_2: decode_ctrl = XGMII_RES_2;
        CTRL_RES_3: decode_ctrl = XGMII_RES_3;
        CTRL_RES_4: decode_ctrl = XGMII_RES_4;
        CTRL_RES_5: decode_ctrl = XGMII_RES_5;
        default:    decode_ctrl = XGMII_ERROR;
      endcase
    end
  endfunction

  logic [63:0] decoded_ctrl;
  logic [63:0] xgmii_rxd_v;
  logic [7:0]  xgmii_rxc_v;
  logic        bad_block_v;

  always_comb begin
    for (int lane = 0; lane < 8; lane++) begin
      decoded_ctrl[lane*8 +: 8] = decode_ctrl(encoded_data_i[7*lane+8 +: 7]);
    end

    xgmii_rxd_v = {8{XGMII_ERROR}};
    xgmii_rxc_v = 8'hff;
    bad_block_v = 1'b0;

    if (!valid_i) begin
      xgmii_rxd_v = {8{XGMII_IDLE}};
      xgmii_rxc_v = 8'hff;
    end else if (encoded_hdr_i == SYNC_DATA) begin
      xgmii_rxd_v = encoded_data_i;
      xgmii_rxc_v = 8'h00;
    end else if (encoded_hdr_i == SYNC_CTRL) begin
      unique case (encoded_data_i[7:0])
        BLOCK_TYPE_CTRL: begin
          xgmii_rxd_v = decoded_ctrl;
          xgmii_rxc_v = 8'hff;
        end
        BLOCK_TYPE_START_4: begin
          xgmii_rxd_v = {encoded_data_i[63:40], XGMII_START, decoded_ctrl[31:0]};
          xgmii_rxc_v = 8'h1f;
        end
        BLOCK_TYPE_START_0: begin
          xgmii_rxd_v = {encoded_data_i[63:8], XGMII_START};
          xgmii_rxc_v = 8'h01;
        end
        BLOCK_TYPE_OS_START: begin
          xgmii_rxd_v[31:0] = (encoded_data_i[35:32] == O_SEQ_OS) ?
            {encoded_data_i[31:8], XGMII_SEQ_OS} : {4{XGMII_ERROR}};
          xgmii_rxc_v[3:0] = (encoded_data_i[35:32] == O_SEQ_OS) ? 4'h1 : 4'hf;
          xgmii_rxd_v[63:32] = {encoded_data_i[63:40], XGMII_START};
          xgmii_rxc_v[7:4] = 4'h1;
        end
        BLOCK_TYPE_OS_04: begin
          xgmii_rxd_v[31:0] = (encoded_data_i[35:32] == O_SEQ_OS) ?
            {encoded_data_i[31:8], XGMII_SEQ_OS} : {4{XGMII_ERROR}};
          xgmii_rxc_v[3:0] = (encoded_data_i[35:32] == O_SEQ_OS) ? 4'h1 : 4'hf;
          xgmii_rxd_v[63:32] = (encoded_data_i[39:36] == O_SEQ_OS) ?
            {encoded_data_i[63:40], XGMII_SEQ_OS} : {4{XGMII_ERROR}};
          xgmii_rxc_v[7:4] = (encoded_data_i[39:36] == O_SEQ_OS) ? 4'h1 : 4'hf;
        end
        BLOCK_TYPE_OS_0: begin
          xgmii_rxd_v[31:0] = (encoded_data_i[35:32] == O_SEQ_OS) ?
            {encoded_data_i[31:8], XGMII_SEQ_OS} : {4{XGMII_ERROR}};
          xgmii_rxc_v[3:0] = (encoded_data_i[35:32] == O_SEQ_OS) ? 4'h1 : 4'hf;
          xgmii_rxd_v[63:32] = decoded_ctrl[63:32];
          xgmii_rxc_v[7:4] = 4'hf;
        end
        BLOCK_TYPE_OS_4: begin
          xgmii_rxd_v[31:0] = decoded_ctrl[31:0];
          xgmii_rxc_v[3:0] = 4'hf;
          xgmii_rxd_v[63:32] = (encoded_data_i[39:36] == O_SEQ_OS) ?
            {encoded_data_i[63:40], XGMII_SEQ_OS} : {4{XGMII_ERROR}};
          xgmii_rxc_v[7:4] = (encoded_data_i[39:36] == O_SEQ_OS) ? 4'h1 : 4'hf;
        end
        BLOCK_TYPE_TERM_0: begin
          xgmii_rxd_v = {decoded_ctrl[63:8], XGMII_TERM};
          xgmii_rxc_v = 8'hff;
        end
        BLOCK_TYPE_TERM_1: begin
          xgmii_rxd_v = {decoded_ctrl[63:16], XGMII_TERM, encoded_data_i[15:8]};
          xgmii_rxc_v = 8'hfe;
        end
        BLOCK_TYPE_TERM_2: begin
          xgmii_rxd_v = {decoded_ctrl[63:24], XGMII_TERM, encoded_data_i[23:8]};
          xgmii_rxc_v = 8'hfc;
        end
        BLOCK_TYPE_TERM_3: begin
          xgmii_rxd_v = {decoded_ctrl[63:32], XGMII_TERM, encoded_data_i[31:8]};
          xgmii_rxc_v = 8'hf8;
        end
        BLOCK_TYPE_TERM_4: begin
          xgmii_rxd_v = {decoded_ctrl[63:40], XGMII_TERM, encoded_data_i[39:8]};
          xgmii_rxc_v = 8'hf0;
        end
        BLOCK_TYPE_TERM_5: begin
          xgmii_rxd_v = {decoded_ctrl[63:48], XGMII_TERM, encoded_data_i[47:8]};
          xgmii_rxc_v = 8'he0;
        end
        BLOCK_TYPE_TERM_6: begin
          xgmii_rxd_v = {decoded_ctrl[63:56], XGMII_TERM, encoded_data_i[55:8]};
          xgmii_rxc_v = 8'hc0;
        end
        BLOCK_TYPE_TERM_7: begin
          xgmii_rxd_v = {XGMII_TERM, encoded_data_i[63:8]};
          xgmii_rxc_v = 8'h80;
        end
        default: begin
          bad_block_v = 1'b1;
        end
      endcase
    end else begin
      bad_block_v = 1'b1;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      xgmii_rxd_o <= {8{XGMII_IDLE}};
      xgmii_rxc_o <= 8'hff;
      bad_block_o <= 1'b0;
    end else begin
      xgmii_rxd_o <= xgmii_rxd_v;
      xgmii_rxc_o <= xgmii_rxc_v;
      bad_block_o <= bad_block_v;
    end
  end

endmodule
