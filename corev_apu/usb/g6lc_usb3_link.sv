// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// USB 3.x link-layer digital leaf: header-packet framing and credit
// bookkeeping. Per the USB 3.2 specification, packets on a SuperSpeed link
// are header packets of exactly 16 bytes: a 12-byte header (type/subtype
// field plus per-class payload fields), a 2-byte CRC-16 over the 12 header
// bytes (polynomial x^16+x^15+x^2+1, initial all ones, transmitted
// complemented and MSB-first -- the same machine family as the USB2 data
// CRC, residue-verified in the CRC leaf benches), and a 2-byte link control
// word (carried opaquely at this level). The packet type occupies bits
// [4:0] of byte 0 (LMP/TP/DP families per the spec's packet-type table);
// this leaf exposes the type bits transparently.
//
// Scope/fidelity note: validates digital framing semantics -- header
// assembly, CRC generation/checking, credit accounting. LTSSM link-training
// digital sequencing, scrambling interaction and PHY adaptation are outside
// this leaf's scope (scrambling/framing coding live in g6lc_usb_128b132b_*).

module g6lc_usb3_link #(
    parameter integer CREDIT_MAX = 4
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    // ---- transmit side: write header as three 32-bit words (byte0 = lsb of
    // word 0), then pulse build_i; read back 16 bytes, one per handshake.
    input  logic [31:0] hdr_word_i,
    input  logic        hdr_we_i,
    input  logic        build_i,
    output logic [7:0]  tx_data_o,
    output logic        tx_valid_o,
    input  logic        tx_ready_i,
    output logic        tx_busy_o,

    // ---- receive side: exactly 16 bytes per packet ----
    input  logic [7:0]  rx_data_i,
    input  logic        rx_valid_i,
    input  logic        rx_sop_i,     // marks byte 0 of the 16
    output logic        rx_done_o,    // pulse when byte 15 consumed
    output logic        rx_crcok_o,   // valid with rx_done_o
    output logic [4:0]  rx_type_o,    // bits [4:0] of header byte 0
    output logic [95:0] rx_hdr_o,

    // ---- credit bookkeeping ----
    input  logic        credit_ret_i,
    input  logic        credit_use_i,
    output logic        credit_avail_o,
    output logic [7:0]  credit_cnt_o
);

  // CRC16: left-shift MSB-feedback machine, poly 0x8005, bits in arrival order.
  function automatic logic [15:0] crc16_byte(input logic [15:0] c, input logic [7:0] b);
    logic [15:0] r;
    begin
      r = c;
      for (int i = 0; i < 8; i++) begin
        logic fb;
        fb = r[15] ^ b[i];
        r = {r[14:0], 1'b0};
        if (fb) r = r ^ 16'h8005;
      end
      return r;
    end
  endfunction

  // ---------------- TX ----------------
  logic [95:0] hdr_q;
  logic [1:0]  wc_q;
  logic [7:0]  frame_q [0:15];
  logic [4:0]  txcnt_q;
  logic        txrun_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      hdr_q <= 96'd0;
      wc_q <= 2'd0;
    end else if (hdr_we_i) begin
      case (wc_q)
        2'd0: hdr_q[31:0]  <= hdr_word_i;
        2'd1: hdr_q[63:32] <= hdr_word_i;
        default: hdr_q[95:64] <= hdr_word_i;
      endcase
      if (wc_q != 2'd3) wc_q <= wc_q + 2'd1;
    end
  end

  // CRC of the assembled 12-byte header, combinational.
  logic [15:0] crc_build;
  always_comb begin
    logic [15:0] c;
    c = 16'hFFFF;
    for (int i = 0; i < 12; i++) c = crc16_byte(c, hdr_q[8*i +: 8]);
    crc_build = ~c;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      txcnt_q <= 5'd0;
      txrun_q <= 1'b0;
      tx_valid_o <= 1'b0;
      tx_data_o <= 8'd0;
      for (int i = 0; i < 16; i++) frame_q[i] <= 8'd0;
    end else begin
      if (build_i && !txrun_q) begin
        for (int i = 0; i < 12; i++) frame_q[i] <= hdr_q[8*i +: 8];
        frame_q[12] <= crc_build[15:8];
        frame_q[13] <= crc_build[7:0];
        frame_q[14] <= 8'd0;   // link control word, opaque at leaf level
        frame_q[15] <= 8'd0;
        txcnt_q <= 5'd0;
        txrun_q <= 1'b1;
        tx_valid_o <= 1'b1;
        tx_data_o <= hdr_q[7:0];
      end else if (txrun_q && tx_ready_i) begin
        if (txcnt_q == 5'd15) begin
          txrun_q <= 1'b0;
          tx_valid_o <= 1'b0;
        end else begin
          txcnt_q <= txcnt_q + 5'd1;
          tx_data_o <= frame_q[txcnt_q + 5'd1];
        end
      end
    end
  end
  assign tx_busy_o = txrun_q;

  // ---------------- RX ----------------
  logic [95:0] rxh_q;
  logic [15:0] rxcrc_q;   // running CRC over header bytes 0-11
  logic [15:0] rxexp_q;   // complemented CRC captured when byte 12 arrives
  logic [15:0] rxcrx_q;   // CRC bytes as received on the wire
  logic [4:0]  rcnt_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rxh_q <= 96'd0;
      rxcrc_q <= 16'hFFFF;
      rxexp_q <= 16'd0;
      rxcrx_q <= 16'd0;
      rcnt_q <= 5'd31;   // idle sentinel
      rx_done_o <= 1'b0;
      rx_crcok_o <= 1'b0;
      rx_type_o <= 5'd0;
      rx_hdr_o <= 96'd0;
    end else begin
      rx_done_o <= 1'b0;
      if (rx_valid_i) begin
        if (rx_sop_i) begin
          rcnt_q <= 5'd1;
          rxcrc_q <= crc16_byte(16'hFFFF, rx_data_i);
          rxh_q <= {88'd0, rx_data_i};
        end else if (rcnt_q != 5'd31) begin
          if (rcnt_q < 5'd12) begin
            rxh_q[8*rcnt_q +: 8] <= rx_data_i;
            rxcrc_q <= crc16_byte(rxcrc_q, rx_data_i);
          end
          if (rcnt_q == 5'd12) begin
            rxexp_q <= ~rxcrc_q;
            rxcrx_q[15:8] <= rx_data_i;
          end else if (rcnt_q == 5'd13) begin
            rxcrx_q[7:0] <= rx_data_i;
          end
          if (rcnt_q == 5'd15) begin
            rx_done_o <= 1'b1;
            rx_crcok_o <= (rxcrx_q == rxexp_q);
            rx_hdr_o <= rxh_q;
            rx_type_o <= rxh_q[4:0];
            rcnt_q <= 5'd31;
          end else begin
            rcnt_q <= rcnt_q + 5'd1;
          end
        end
      end
    end
  end

  // ---------------- credits ----------------
  logic [7:0] credits_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      credits_q <= CREDIT_MAX[7:0];
    end else begin
      if (credit_ret_i && credits_q < CREDIT_MAX[7:0])
        credits_q <= credits_q + 8'd1;
      else if (credit_use_i && !credit_ret_i && credits_q != 8'd0)
        credits_q <= credits_q - 8'd1;
    end
  end
  assign credit_cnt_o = credits_q;
  assign credit_avail_o = (credits_q != 8'd0);

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
