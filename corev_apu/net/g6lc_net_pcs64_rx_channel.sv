// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Receive half of the block-aligned 10GBASE-R PCS channel. The block-lock
// monitor observes the unscrambled synchronization headers, the payload is
// descrambled, and decoded XGMII output is held at idle until the lock delay
// aligns with the decoder pipeline. slip_o is the realignment request for the
// future serial gearbox/bit-alignment layer; in this block-aligned leaf the
// block positions are already fixed.

module g6lc_net_pcs64_rx_channel #(
  parameter bit InputDescrambled = 1'b0
) (
  input  logic        clk_i,
  input  logic        rst_ni,
  input  logic [63:0] rx_data_i,
  input  logic [1:0]  rx_hdr_i,
  input  logic        rx_valid_i,
  output logic [63:0] xgmii_rxd_o,
  output logic [7:0]  xgmii_rxc_o,
  output logic        bad_block_o,
  output logic        block_lock_o,
  output logic        slip_o,
  output logic        hi_ber_o,
  output logic [6:0]  invalid_window_count_o
);

  localparam logic [7:0] XGMII_IDLE = 8'h07;

  logic [63:0] descrambled_data;
  logic [1:0]  descrambled_hdr;
  logic [63:0] decoded_data;
  logic [7:0]  decoded_ctrl;
  logic        decoded_bad;
  logic        block_lock_d;
  logic        descrambled_valid_q;

  g6lc_net_pcs64_blocklock i_blocklock (
    .clk_i(clk_i), .rst_ni(rst_ni), .hdr_i(rx_hdr_i), .test_en_i(rx_valid_i),
    .block_lock_o(block_lock_o), .slip_o(slip_o),
    .invalid_window_count_o(invalid_window_count_o)
  );

  g6lc_net_pcs64_bermon i_bermon (
    .clk_i(clk_i), .rst_ni(rst_ni), .hdr_i(rx_hdr_i), .test_en_i(rx_valid_i),
    .block_lock_i(block_lock_o), .hi_ber_o(hi_ber_o),
    .invalid_count_o(), .window_count_o()
  );

  if (InputDescrambled) begin : gen_plaintext_input
    // Register plaintext input for one stage so this mode has the same
    // decoder alignment as the self-synchronizing descrambler below.
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        descrambled_data <= '0;
        descrambled_hdr <= '0;
      end else if (rx_valid_i) begin
        descrambled_data <= rx_data_i;
        descrambled_hdr <= rx_hdr_i;
      end
    end
  end else begin : gen_descrambler_input
    g6lc_net_pcs64_scrambler #(.Descramble(1'b1)) i_descrambler (
      .clk_i(clk_i), .rst_ni(rst_ni),
      .data_i(rx_data_i), .hdr_i(rx_hdr_i), .en_i(rx_valid_i),
      .data_o(descrambled_data), .hdr_o(descrambled_hdr)
    );
  end

  g6lc_net_pcs64_rx i_decoder (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .encoded_data_i(descrambled_data), .encoded_hdr_i(descrambled_hdr), .valid_i(descrambled_valid_q),
    .xgmii_rxd_o(decoded_data), .xgmii_rxc_o(decoded_ctrl),
    .bad_block_o(decoded_bad)
  );

  // The decoder adds one register stage after descrambling. Delay the lock
  // decision by the same stage so the first forwarded block is the block
  // whose header completed lock acquisition, not its predecessor.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      block_lock_d <= 1'b0;
      descrambled_valid_q <= 1'b0;
    end else begin
      block_lock_d <= block_lock_o;
      descrambled_valid_q <= rx_valid_i;
    end
  end

  logic rx_accept;
  assign rx_accept = block_lock_d && !hi_ber_o;
  assign xgmii_rxd_o = rx_accept ? decoded_data : {8{XGMII_IDLE}};
  assign xgmii_rxc_o = rx_accept ? decoded_ctrl : 8'hff;
  assign bad_block_o = decoded_bad && rx_accept;

endmodule
