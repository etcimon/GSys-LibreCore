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

  // Parallel per-lane 7-bit control decoding (zero procedural loop).
  logic [63:0] decoded_ctrl;
  for (genvar gl = 0; gl < 8; gl++) begin : gen_lane_dec
    wire [6:0] code = encoded_data_i[7*gl+8 +: 7];
    logic [7:0] dec;
    always_comb begin
      unique case (code)
        CTRL_IDLE:  dec = XGMII_IDLE;
        CTRL_LPI:   dec = XGMII_LPI;
        CTRL_ERROR: dec = XGMII_ERROR;
        CTRL_RES_0: dec = XGMII_RES_0;
        CTRL_RES_1: dec = XGMII_RES_1;
        CTRL_RES_2: dec = XGMII_RES_2;
        CTRL_RES_3: dec = XGMII_RES_3;
        CTRL_RES_4: dec = XGMII_RES_4;
        CTRL_RES_5: dec = XGMII_RES_5;
        default:    dec = XGMII_ERROR;
      endcase
    end
    assign decoded_ctrl[gl*8 +: 8] = dec;
  end

  wire [7:0]  btype = encoded_data_i[7:0];
  wire        o0_ok = (encoded_data_i[35:32] == O_SEQ_OS);
  wire        o4_ok = (encoded_data_i[39:36] == O_SEQ_OS);
  wire [31:0] os0_d = o0_ok ? {encoded_data_i[31:8],  XGMII_SEQ_OS} : {4{XGMII_ERROR}};
  wire [3:0]  os0_c = o0_ok ? 4'h1 : 4'hf;
  wire [31:0] os4_d = o4_ok ? {encoded_data_i[63:40], XGMII_SEQ_OS} : {4{XGMII_ERROR}};
  wire [3:0]  os4_c = o4_ok ? 4'h1 : 4'hf;

  // H-PT1/H-PT3: parallel TERM_0..7 vs CTRL/START/OS sub-muxes + 2:1 select.
  logic [63:0] term_rxd, ctrl_rxd;
  logic [7:0]  term_rxc, ctrl_rxc;
  logic        is_term_bt, ctrl_bad;

  always_comb begin : p_term_dec
    is_term_bt = 1'b1;
    term_rxd   = {8{XGMII_ERROR}};
    term_rxc   = 8'hff;
    unique case (btype)
      BLOCK_TYPE_TERM_0: begin term_rxd = {decoded_ctrl[63:8],  XGMII_TERM};                        term_rxc = 8'hff; end
      BLOCK_TYPE_TERM_1: begin term_rxd = {decoded_ctrl[63:16], XGMII_TERM, encoded_data_i[15:8]};  term_rxc = 8'hfe; end
      BLOCK_TYPE_TERM_2: begin term_rxd = {decoded_ctrl[63:24], XGMII_TERM, encoded_data_i[23:8]};  term_rxc = 8'hfc; end
      BLOCK_TYPE_TERM_3: begin term_rxd = {decoded_ctrl[63:32], XGMII_TERM, encoded_data_i[31:8]};  term_rxc = 8'hf8; end
      BLOCK_TYPE_TERM_4: begin term_rxd = {decoded_ctrl[63:40], XGMII_TERM, encoded_data_i[39:8]};  term_rxc = 8'hf0; end
      BLOCK_TYPE_TERM_5: begin term_rxd = {decoded_ctrl[63:48], XGMII_TERM, encoded_data_i[47:8]};  term_rxc = 8'he0; end
      BLOCK_TYPE_TERM_6: begin term_rxd = {decoded_ctrl[63:56], XGMII_TERM, encoded_data_i[55:8]};  term_rxc = 8'hc0; end
      BLOCK_TYPE_TERM_7: begin term_rxd = {XGMII_TERM, encoded_data_i[63:8]};                       term_rxc = 8'h80; end
      default: is_term_bt = 1'b0;
    endcase
  end

  always_comb begin : p_ctrl_dec
    ctrl_rxd = {8{XGMII_ERROR}};
    ctrl_rxc = 8'hff;
    ctrl_bad = 1'b0;
    unique case (btype)
      BLOCK_TYPE_CTRL:     begin ctrl_rxd = decoded_ctrl;                                              ctrl_rxc = 8'hff; end
      BLOCK_TYPE_START_4:  begin ctrl_rxd = {encoded_data_i[63:40], XGMII_START, decoded_ctrl[31:0]};  ctrl_rxc = 8'h1f; end
      BLOCK_TYPE_START_0:  begin ctrl_rxd = {encoded_data_i[63:8],  XGMII_START};                      ctrl_rxc = 8'h01; end
      BLOCK_TYPE_OS_START: begin ctrl_rxd = {encoded_data_i[63:40], XGMII_START, os0_d};               ctrl_rxc = {4'h1, os0_c}; end
      BLOCK_TYPE_OS_04:    begin ctrl_rxd = {os4_d, os0_d};                                            ctrl_rxc = {os4_c, os0_c}; end
      BLOCK_TYPE_OS_0:     begin ctrl_rxd = {decoded_ctrl[63:32], os0_d};                              ctrl_rxc = {4'hf, os0_c}; end
      BLOCK_TYPE_OS_4:     begin ctrl_rxd = {os4_d, decoded_ctrl[31:0]};                               ctrl_rxc = {os4_c, 4'hf}; end
      default:             ctrl_bad = 1'b1;
    endcase
  end

  wire [63:0] sync_ctrl_rxd = is_term_bt ? term_rxd : ctrl_rxd;
  wire [7:0]  sync_ctrl_rxc = is_term_bt ? term_rxc : ctrl_rxc;
  wire        sync_ctrl_bad = is_term_bt ? 1'b0     : ctrl_bad;

  logic [63:0] xgmii_rxd_v;
  logic [7:0]  xgmii_rxc_v;
  logic        bad_block_v;

  wire [1:0] out_sel = !valid_i                     ? 2'd0 :
                       (encoded_hdr_i == SYNC_DATA) ? 2'd1 :
                       (encoded_hdr_i == SYNC_CTRL) ? 2'd2 : 2'd3;
  always_comb begin : p_out_mux
    unique case (out_sel)
      2'd0: begin xgmii_rxd_v = {8{XGMII_IDLE}};  xgmii_rxc_v = 8'hff;          bad_block_v = 1'b0;          end
      2'd1: begin xgmii_rxd_v = encoded_data_i;   xgmii_rxc_v = 8'h00;          bad_block_v = 1'b0;          end
      2'd2: begin xgmii_rxd_v = sync_ctrl_rxd;    xgmii_rxc_v = sync_ctrl_rxc;  bad_block_v = sync_ctrl_bad; end
      default: begin xgmii_rxd_v = {8{XGMII_ERROR}}; xgmii_rxc_v = 8'hff;       bad_block_v = 1'b1;          end
    endcase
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
