// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps

module tb_g6lc_net_pcs64_codec;
  logic clk = 1'b0;
  logic rst_n;
  always #5 clk = ~clk;

  logic [63:0] xgmii_txd;
  logic [7:0]  xgmii_txc;
  logic [63:0] enc_data;
  logic [1:0]  enc_hdr;
  logic        tx_bad;
  logic [63:0] loop_rxd;
  logic [7:0]  loop_rxc;
  logic        loop_rx_bad;

  logic [63:0] neg_enc_data;
  logic [1:0]  neg_enc_hdr;
  logic [63:0] neg_rxd;
  logic [7:0]  neg_rxc;
  logic        neg_rx_bad;

  integer errors = 0;

  g6lc_net_pcs64_tx pcs_tx (
    .clk_i(clk), .rst_ni(rst_n),
    .xgmii_txd_i(xgmii_txd), .xgmii_txc_i(xgmii_txc),
    .encoded_data_o(enc_data), .encoded_hdr_o(enc_hdr), .bad_block_o(tx_bad)
  );

  g6lc_net_pcs64_rx pcs_rx_loop (
    .clk_i(clk), .rst_ni(rst_n),
    .encoded_data_i(enc_data), .encoded_hdr_i(enc_hdr), .valid_i(1'b1),
    .xgmii_rxd_o(loop_rxd), .xgmii_rxc_o(loop_rxc), .bad_block_o(loop_rx_bad)
  );

  g6lc_net_pcs64_rx pcs_rx_neg (
    .clk_i(clk), .rst_ni(rst_n),
    .encoded_data_i(neg_enc_data), .encoded_hdr_i(neg_enc_hdr), .valid_i(1'b1),
    .xgmii_rxd_o(neg_rxd), .xgmii_rxc_o(neg_rxc), .bad_block_o(neg_rx_bad)
  );

  task automatic check_roundtrip(input logic [63:0] data, input logic [7:0] ctrl, input string name);
    begin
      @(negedge clk);
      xgmii_txd = data;
      xgmii_txc = ctrl;
      @(posedge clk); #1;
      if (tx_bad !== 1'b0) begin
        $display("ERROR %s unexpected tx bad block", name);
        errors = errors + 1;
      end
      @(posedge clk); #1;
      if (loop_rxd !== data || loop_rxc !== ctrl || loop_rx_bad !== 1'b0) begin
        $display("ERROR %s roundtrip data=%h/%h got=%h/%h bad=%b", name, data, ctrl, loop_rxd, loop_rxc, loop_rx_bad);
        errors = errors + 1;
      end
    end
  endtask

  task automatic check_negative_hdr(input logic [1:0] hdr);
    begin
      @(negedge clk);
      neg_enc_data = 64'h0;
      neg_enc_hdr = hdr;
      @(posedge clk); #1;
      if (neg_rx_bad !== 1'b1 || neg_rxc !== 8'hff || neg_rxd !== {8{8'hfe}}) begin
        $display("ERROR invalid hdr %b bad=%b rxd=%h rxc=%h", hdr, neg_rx_bad, neg_rxd, neg_rxc);
        errors = errors + 1;
      end
    end
  endtask

  initial begin
    logic [63:0] term_block;
    rst_n = 1'b1;
    #1 rst_n = 1'b0;
    xgmii_txd = {8{8'h07}};
    xgmii_txc = 8'hff;
    neg_enc_data = '0;
    neg_enc_hdr = 2'b01;
    repeat (4) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    @(posedge clk); #1;
    if (enc_hdr !== 2'b01 || enc_data[7:0] !== 8'h1e) begin
      $display("ERROR reset stream is not control idle encoding data=%h hdr=%b", enc_data, enc_hdr);
      errors = errors + 1;
    end

    check_roundtrip(64'h1122334455667788, 8'h00, "data-block");
    check_roundtrip({8'h44, 8'h33, 8'h22, 8'hfb, 8'h07, 8'h07, 8'h07, 8'h07}, 8'h1f, "start-lane4");
    check_roundtrip({8'h11, 8'h22, 8'h33, 8'h44, 8'h55, 8'h66, 8'h77, 8'hfb}, 8'h01, "start-lane0");

    for (int term_lane = 0; term_lane < 8; term_lane++) begin
      term_block = {8{8'h07}};
      for (int lane = 0; lane < 8; lane++) begin
        if (lane < term_lane) term_block[lane*8 +: 8] = 8'ha0 + lane[7:0];
        else if (lane == term_lane) term_block[lane*8 +: 8] = 8'hfd;
      end
      check_roundtrip(term_block, (8'hff << term_lane), term_lane == 0 ? "term-lane0" :
        term_lane == 1 ? "term-lane1" : term_lane == 2 ? "term-lane2" :
        term_lane == 3 ? "term-lane3" : term_lane == 4 ? "term-lane4" :
        term_lane == 5 ? "term-lane5" : term_lane == 6 ? "term-lane6" : "term-lane7");
    end

    @(negedge clk);
    xgmii_txd = {8{8'h07}};
    xgmii_txc = 8'h03;
    @(posedge clk); #1;
    if (tx_bad !== 1'b1) begin
      $display("ERROR unrecognized mixed control block did not raise tx bad");
      errors = errors + 1;
    end

    check_negative_hdr(2'b00);
    check_negative_hdr(2'b11);
    @(negedge clk);
    neg_enc_data = 64'h0;
    neg_enc_hdr = 2'b01;
    @(posedge clk); #1;
    if (neg_rx_bad !== 1'b1) begin
      $display("ERROR reserved control block type did not raise rx bad");
      errors = errors + 1;
    end

    @(negedge clk);
    xgmii_txd = {8{8'h07}};
    xgmii_txc = 8'hff;
    neg_enc_hdr = 2'b01;
    repeat (4) @(posedge clk);
    if (errors == 0) $display("PASS tb_g6lc_net_pcs64_codec");
    else $display("FAIL tb_g6lc_net_pcs64_codec errors=%0d", errors);
    $finish;
  end
endmodule
