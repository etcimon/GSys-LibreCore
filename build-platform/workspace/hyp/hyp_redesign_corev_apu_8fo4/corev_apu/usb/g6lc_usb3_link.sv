// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// USB 3.x link-layer digital leaf (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Eliminates dynamic 8*rcnt_q slice, 16-entry frame_q mux, and 96-iteration
// combinational CRC16 loop via byte shift registers (tx_sh_q / rxh_q),
// incremental word-level CRC16 at hdr_we_i, and isolated domains (H-RL1/H-PT1).

module g6lc_usb3_link #(
    parameter integer CREDIT_MAX = 4
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic [31:0] hdr_word_i,
    input  logic        hdr_we_i,
    input  logic        build_i,
    output logic [7:0]  tx_data_o,
    output logic        tx_valid_o,
    input  logic        tx_ready_i,
    output logic        tx_busy_o,

    input  logic [7:0]  rx_data_i,
    input  logic        rx_valid_i,
    input  logic        rx_sop_i,
    output logic        rx_done_o,
    output logic        rx_crcok_o,
    output logic [4:0]  rx_type_o,
    output logic [95:0] rx_hdr_o,

    input  logic        credit_ret_i,
    input  logic        credit_use_i,
    output logic        credit_avail_o,
    output logic [7:0]  credit_cnt_o
);

  // Parallel 1-byte GF(2) CRC16 (poly 0x8005, LSB-first input byte)
  function automatic logic [15:0] crc16_byte(input logic [15:0] c, input logic [7:0] b);
    logic [7:0] d;
    logic       p;
    begin
      d = {b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]} ^ c[15:8];
      p = ^d;
      crc16_byte[15] = c[7] ^ p ^ d[7];
      crc16_byte[14] = c[6] ^ d[7] ^ d[6];
      crc16_byte[13] = c[5] ^ d[6] ^ d[5];
      crc16_byte[12] = c[4] ^ d[5] ^ d[4];
      crc16_byte[11] = c[3] ^ d[4] ^ d[3];
      crc16_byte[10] = c[2] ^ d[3] ^ d[2];
      crc16_byte[9]  = c[1] ^ d[2] ^ d[1];
      crc16_byte[8]  = c[0] ^ d[1] ^ d[0];
      crc16_byte[7]  = d[7] ^ d[0];
      crc16_byte[6]  = d[6];
      crc16_byte[5]  = d[5];
      crc16_byte[4]  = d[4];
      crc16_byte[3]  = d[3];
      crc16_byte[2]  = d[2];
      crc16_byte[1]  = p ^ d[1];
      crc16_byte[0]  = p ^ d[0];
    end
  endfunction

  // ---------------- TX: incremental header & CRC capture ----------------
  logic [95:0] hdr_q;
  logic [1:0]  wc_q;
  logic [15:0] tx_crc_q;
  logic [127:0] tx_sh_q;
  logic [3:0]  txcnt_q;
  logic        txrun_q;

  wire [15:0] tx_crc_base = (wc_q == 2'd0) ? 16'hFFFF : tx_crc_q;
  wire [15:0] tx_crc_b0   = crc16_byte(tx_crc_base, hdr_word_i[7:0]);
  wire [15:0] tx_crc_b1   = crc16_byte(tx_crc_b0,   hdr_word_i[15:8]);
  wire [15:0] tx_crc_b2   = crc16_byte(tx_crc_b1,   hdr_word_i[23:16]);
  wire [15:0] tx_crc_b3   = crc16_byte(tx_crc_b2,   hdr_word_i[31:24]);

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_tx_hdr
    if (!rst_ni) begin
      hdr_q    <= 96'd0;
      wc_q     <= 2'd0;
      tx_crc_q <= 16'hFFFF;
    end else if (hdr_we_i) begin
      case (wc_q)
        2'd0:    hdr_q[31:0]  <= hdr_word_i;
        2'd1:    hdr_q[63:32] <= hdr_word_i;
        default: hdr_q[95:64] <= hdr_word_i;
      endcase
      tx_crc_q <= tx_crc_b3;
      if (wc_q != 2'd3) wc_q <= wc_q + 2'd1;
    end
  end

  wire [15:0] crc_build = ~tx_crc_q;
  wire ev_build = build_i && !txrun_q;
  wire ev_txstp = txrun_q && tx_ready_i;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_tx_fsm
    if (!rst_ni) begin
      txcnt_q    <= 4'd0;
      txrun_q    <= 1'b0;
      tx_valid_o <= 1'b0;
    end else if (ev_build) begin
      txcnt_q    <= 4'd0;
      txrun_q    <= 1'b1;
      tx_valid_o <= 1'b1;
    end else if (ev_txstp) begin
      if (txcnt_q == 4'd15) begin
        txrun_q    <= 1'b0;
        tx_valid_o <= 1'b0;
      end else begin
        txcnt_q <= txcnt_q + 4'd1;
      end
    end
  end

  // 16-byte shift register: byte 0 at [7:0] (0 dynamic indexing!)
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_tx_sh
    if (!rst_ni) begin
      tx_sh_q <= 128'd0;
    end else if (ev_build) begin
      tx_sh_q <= {16'd0, crc_build[7:0], crc_build[15:8], hdr_q};
    end else if (ev_txstp) begin
      tx_sh_q <= {8'd0, tx_sh_q[127:8]};
    end
  end

  assign tx_data_o = tx_sh_q[7:0];
  assign tx_busy_o = txrun_q;

  // ---------------- RX: byte shift-in & isolated domains ----------------
  logic [95:0] rxh_q;
  logic [15:0] rxcrc_q;
  logic [15:0] rxexp_q;
  logic [15:0] rxcrx_q;
  logic [4:0]  rcnt_q;

  wire rx_start = rx_valid_i && rx_sop_i;
  wire rx_act   = rx_valid_i && !rx_sop_i && (rcnt_q != 5'd31);
  wire rx_hdr_b = rx_act && (rcnt_q < 5'd12);
  wire rx_b12   = rx_act && (rcnt_q == 5'd12);
  wire rx_b13   = rx_act && (rcnt_q == 5'd13);
  wire rx_b15   = rx_act && (rcnt_q == 5'd15);

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rx_cnt
    if (!rst_ni)       rcnt_q <= 5'd31;
    else if (rx_start) rcnt_q <= 5'd1;
    else if (rx_b15)   rcnt_q <= 5'd31;
    else if (rx_act)   rcnt_q <= rcnt_q + 5'd1;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rx_hdr
    if (!rst_ni)       rxh_q <= 96'd0;
    else if (rx_start) rxh_q <= {rx_data_i, 88'd0};
    else if (rx_hdr_b) rxh_q <= {rx_data_i, rxh_q[95:8]};
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rx_crc
    if (!rst_ni) begin
      rxcrc_q <= 16'hFFFF;
      rxexp_q <= 16'd0;
      rxcrx_q <= 16'd0;
    end else if (rx_start) begin
      rxcrc_q <= crc16_byte(16'hFFFF, rx_data_i);
    end else begin
      if (rx_hdr_b) rxcrc_q       <= crc16_byte(rxcrc_q, rx_data_i);
      if (rx_b12) begin
        rxexp_q       <= ~rxcrc_q;
        rxcrx_q[15:8] <= rx_data_i;
      end
      if (rx_b13)   rxcrx_q[7:0]  <= rx_data_i;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rx_out
    if (!rst_ni) begin
      rx_done_o  <= 1'b0;
      rx_crcok_o <= 1'b0;
      rx_type_o  <= 5'd0;
      rx_hdr_o   <= 96'd0;
    end else begin
      rx_done_o <= rx_b15;
      if (rx_b15) begin
        rx_crcok_o <= (rxcrx_q == rxexp_q);
        rx_hdr_o   <= rxh_q;
        rx_type_o  <= rxh_q[4:0];
      end
    end
  end

  // ---------------- credits ----------------
  logic [7:0] credits_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_cred
    if (!rst_ni) begin
      credits_q <= CREDIT_MAX[7:0];
    end else if (credit_ret_i && (credits_q < CREDIT_MAX[7:0])) begin
      credits_q <= credits_q + 8'd1;
    end else if (credit_use_i && !credit_ret_i && (|credits_q)) begin
      credits_q <= credits_q - 8'd1;
    end
  end
  assign credit_cnt_o   = credits_q;
  assign credit_avail_o = |credits_q;

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
