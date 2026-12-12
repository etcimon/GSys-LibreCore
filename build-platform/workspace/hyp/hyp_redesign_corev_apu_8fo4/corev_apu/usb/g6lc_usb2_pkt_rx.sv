// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// USB 2.0 packet receiver (hyp8 8-FO4 redesign v2: Rank-0 cycle-exact).
// Flattens step enables, registers A134 bp_eq7_q flag, and separates tailn_q
// from tail0_q/tail1_q/pdata_o (H-PT1 / A134).

module g6lc_usb2_pkt_rx (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic        active_i,
    input  logic        ibit_i,
    input  logic        ivalid_i,
    input  logic        eop_i,

    output logic [3:0]  pid_o,
    output logic        pkt_end_o,
    output logic        crc_ok_o,
    output logic        pid_ok_o,
    output logic [10:0] field_o,
    output logic        is_token_o,
    output logic        is_data_o,
    output logic        is_handshake_o,

    output logic [7:0]  pdata_o,
    output logic        pvalid_o
);

  typedef enum logic [1:0] {RX_SYNC, RX_PID, RX_BODY} rx_state_e;

  rx_state_e   state_q;
  logic [2:0]  bitpos_q;
  logic        bp_eq7_q;
  logic [6:0]  byte_sh_q;
  logic [7:0]  pidbyte_q;
  logic        is_tok_q, is_dat_q, is_hsk_q;
  logic [10:0] field_q;
  logic [4:0]  crc5_q;
  logic [15:0] crc16_q;
  logic [3:0]  tokcnt_q;
  logic [7:0]  tail0_q, tail1_q;
  logic [1:0]  tailn_q;

  assign pid_o          = pidbyte_q[3:0];
  assign field_o        = field_q;
  assign pid_ok_o       = (pidbyte_q[7:4] == ~pidbyte_q[3:0]);
  assign is_token_o     = is_tok_q;
  assign is_data_o      = is_dat_q;
  assign is_handshake_o = is_hsk_q;

  // Flat 1-level step qualifiers
  wire in_sync   = (state_q == RX_SYNC);
  wire in_pid    = (state_q == RX_PID);
  wire in_body   = (state_q == RX_BODY);
  wire ev_eop    = active_i && eop_i && in_body;
  wire bit_step  = active_i && ivalid_i && !(eop_i && in_body);
  wire ev_sync   = bit_step && in_sync && ibit_i;
  wire ev_pid    = bit_step && in_pid;
  wire ev_pid_dn = bit_step && in_pid  && bp_eq7_q;
  wire ev_body   = bit_step && in_body;
  wire ev_b_byte = bit_step && in_body && bp_eq7_q;
  wire rst_pkt   = !active_i || ev_eop || ev_pid_dn;

  wire [7:0] comp_byte = {ibit_i, byte_sh_q};
  wire [3:0] pid_lo_w  = comp_byte[3:0];
  wire pid_is_tok_w    = (pid_lo_w == 4'h1) || (pid_lo_w == 4'h9) || (pid_lo_w == 4'hD) ||
                         (pid_lo_w == 4'h5) || (pid_lo_w == 4'h4);
  wire pid_is_dat_w    = (pid_lo_w == 4'h3) || (pid_lo_w == 4'hB) || (pid_lo_w == 4'h7) || (pid_lo_w == 4'hF);

  wire        c5_fb    = crc5_q[4] ^ ibit_i;
  wire [4:0]  c5_next  = {crc5_q[3], crc5_q[2], crc5_q[1] ^ c5_fb, crc5_q[0], c5_fb};
  wire        c16_fb   = crc16_q[15] ^ ibit_i;
  wire [15:0] c16_next = {crc16_q[14] ^ c16_fb, crc16_q[13:2],
                          crc16_q[1]  ^ c16_fb, crc16_q[0], c16_fb};

  // Domain 1: FSM state & bitpos_q + A134 bp_eq7_q
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni) begin
      state_q  <= RX_SYNC;
      bitpos_q <= 3'd0;
      bp_eq7_q <= 1'b0;
    end else if (!active_i || ev_eop) begin
      state_q  <= RX_SYNC;
      bitpos_q <= 3'd0;
      bp_eq7_q <= 1'b0;
    end else if (ev_sync) begin
      state_q  <= RX_PID;
      bitpos_q <= 3'd0;
      bp_eq7_q <= 1'b0;
    end else if (ev_pid_dn) begin
      state_q  <= RX_BODY;
      bitpos_q <= 3'd0;
      bp_eq7_q <= 1'b0;
    end else if (ev_pid || ev_body) begin
      bitpos_q <= bitpos_q + 3'd1;
      bp_eq7_q <= (bitpos_q == 3'd6);
    end
  end

  // Domain 2: Byte shift-in & PID capture
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_pid_byte
    if (!rst_ni) begin
      byte_sh_q <= 7'd0;
      pidbyte_q <= 8'd0;
      is_tok_q  <= 1'b0;
      is_dat_q  <= 1'b0;
      is_hsk_q  <= 1'b1;
    end else begin
      if (ev_pid || ev_body) byte_sh_q <= {ibit_i, byte_sh_q[6:1]};
      if (ev_pid_dn) begin
        pidbyte_q <= comp_byte;
        is_tok_q  <= pid_is_tok_w;
        is_dat_q  <= pid_is_dat_w;
        is_hsk_q  <= !pid_is_tok_w && !pid_is_dat_w;
      end
    end
  end

  // Domain 3: Token 11-bit shift-in capture
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_tok
    if (!rst_ni) begin
      field_q  <= 11'd0;
      tokcnt_q <= 4'd0;
    end else if (rst_pkt) begin
      tokcnt_q <= 4'd0;
    end else if (ev_body && (tokcnt_q < 4'd11)) begin
      field_q  <= {ibit_i, field_q[10:1]};
      tokcnt_q <= tokcnt_q + 4'd1;
    end
  end

  // Domain 4: CRC5 / CRC16 accumulators & EOP verdict
  wire crc_verdict = is_tok_q ? (crc5_q == 5'b01100) :
                     is_dat_q ? (crc16_q == 16'h800D) : 1'b1;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_crc
    if (!rst_ni) begin
      crc5_q    <= 5'h1F;
      crc16_q   <= 16'hFFFF;
      pkt_end_o <= 1'b0;
      crc_ok_o  <= 1'b0;
    end else begin
      pkt_end_o <= ev_eop;
      crc_ok_o  <= ev_eop && crc_verdict;
      if (rst_pkt) begin
        crc5_q  <= 5'h1F;
        crc16_q <= 16'hFFFF;
      end else if (ev_body) begin
        crc5_q  <= c5_next;
        crc16_q <= c16_next;
      end
    end
  end

  // Domain 5a: Tail occupancy counter
  wire dat_byte = ev_b_byte && is_dat_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_tailn
    if (!rst_ni)                         tailn_q <= 2'd0;
    else if (rst_pkt)                    tailn_q <= 2'd0;
    else if (dat_byte && !tailn_q[1])    tailn_q <= tailn_q + 2'd1;
  end

  // Domain 5b: Tail data shift & payload output
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_tail_dp
    if (!rst_ni) begin
      tail0_q  <= 8'd0;
      tail1_q  <= 8'd0;
      pdata_o  <= 8'd0;
      pvalid_o <= 1'b0;
    end else begin
      pvalid_o <= dat_byte && tailn_q[1];
      if (dat_byte) begin
        if (tailn_q[1]) begin
          pdata_o <= tail0_q;
          tail0_q <= tail1_q;
          tail1_q <= comp_byte;
        end else if (!tailn_q[0]) begin
          tail0_q <= comp_byte;
        end else begin
          tail1_q <= comp_byte;
        end
      end
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
