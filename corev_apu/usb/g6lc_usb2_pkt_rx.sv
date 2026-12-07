// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// USB 2.0 packet receiver, byte-content level. Consumes the decoded
// wire-order bit stream (post-NRZI), aligns on the sync field (the first
// 1 bit after the run of sync zeros ends the sync; subsequent bits are
// byte-aligned — correct for both full-speed and high-speed sync
// lengths), parses the PID, and classifies. CRC validation uses the
// documented constant-residue property: feeding content then check bits
// through the same machine lands on 5'b01100 (CRC5) or 16'h800D (CRC16)
// for undamaged packets, so no check-field bit-order comparison is ever
// needed. Payload bytes stream out as they are confirmed — a byte is
// emitted only after two further bytes follow, since the final two
// content bytes are the CRC16. eop_i is the link layer's end-of-packet
// indication; active_i frames packet activity and resets alignment.

module g6lc_usb2_pkt_rx (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic        active_i,    // packet activity framing from the link layer
    input  logic        ibit_i,      // decoded bits in wire order
    input  logic        ivalid_i,
    input  logic        eop_i,       // end-of-packet line state detected

    output logic [3:0]  pid_o,
    output logic        pkt_end_o,   // pulse: packet complete (at EOP or exact-length end)
    output logic        crc_ok_o,    // valid with pkt_end_o
    output logic        pid_ok_o,    // PID complement check passed
    output logic [10:0] field_o,     // token/SOF field when token class
    output logic        is_token_o,
    output logic        is_data_o,
    output logic        is_handshake_o,

    // payload byte stream (data class; excludes the trailing CRC16 bytes)
    output logic [7:0]  pdata_o,
    output logic        pvalid_o
);

  typedef enum logic [3:0] {
    RX_SYNC, RX_PID, RX_BODY
  } rx_state_e;

  rx_state_e state_q;
  logic [2:0]  bitpos_q;
  logic [7:0]  byteq;
  logic [7:0]  pidbyte_q;
  logic [10:0] field_q;
  logic [4:0]  crc5_q;
  logic [15:0] crc16_q;
  logic [4:0]  tokbits_q;   // token content bits consumed (16 total)
  logic [7:0]  tail0_q, tail1_q;  // 2-byte tail for CRC exclusion
  logic [1:0]  tailn_q;
  logic [3:0]  pid_d;      // decoded class, latched after PID byte

  function automatic logic [4:0] crc5_step(input logic [4:0] c, input logic b);
    logic fb;
    begin
      fb = c[4] ^ b;
      c  = {c[3:0], 1'b0};
      if (fb) c = c ^ 5'b00101;
      return c;
    end
  endfunction

  function automatic logic [15:0] crc16_step(input logic [15:0] c, input logic b);
    logic fb;
    begin
      fb = c[15] ^ b;
      c  = {c[14:0], 1'b0};
      if (fb) c = c ^ 16'h8005;
      return c;
    end
  endfunction

  // class decode of the latched pid
  always_comb begin
    is_token_o = 1'b0;
    is_data_o = 1'b0;
    is_handshake_o = 1'b0;
    case (pidbyte_q[3:0])
      4'h1, 4'h9, 4'hD, 4'h5, 4'h4: is_token_o = 1'b1;
      4'h3, 4'hB, 4'h7, 4'hF:       is_data_o = 1'b1;
      default:                      is_handshake_o = 1'b1;
    endcase
  end
  assign pid_o = pidbyte_q[3:0];
  assign field_o = field_q;
  assign pid_ok_o = (pidbyte_q[7:4] == ~pidbyte_q[3:0]);

  wire bit_in = ivalid_i && active_i;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q   <= RX_SYNC;
      bitpos_q  <= 3'd0;
      byteq     <= 8'h0;
      pidbyte_q <= 8'h0;
      field_q   <= 11'h0;
      crc5_q    <= 5'h1F;
      crc16_q   <= 16'hFFFF;
      tokbits_q <= 5'd0;
      tail0_q   <= 8'h0;
      tail1_q   <= 8'h0;
      tailn_q   <= 2'd0;
      pkt_end_o <= 1'b0;
      crc_ok_o  <= 1'b0;
      pdata_o   <= 8'h0;
      pvalid_o  <= 1'b0;
    end else begin
      pkt_end_o <= 1'b0;
      pvalid_o  <= 1'b0;
      crc_ok_o  <= 1'b0;

      if (!active_i) begin
        state_q   <= RX_SYNC;
        bitpos_q  <= 3'd0;
        crc5_q    <= 5'h1F;
        crc16_q   <= 16'hFFFF;
        tokbits_q <= 5'd0;
        tailn_q   <= 2'd0;
      end else begin

        // End-of-packet evaluation.
        if (eop_i && state_q == RX_BODY) begin
          pkt_end_o <= 1'b1;
          if (is_token_o)       crc_ok_o <= (crc5_q == 5'b01100);
          else if (is_data_o)   crc_ok_o <= (crc16_q == 16'h800D);
          else                  crc_ok_o <= 1'b1;  // handshake: no check field
          state_q <= RX_SYNC;
          bitpos_q <= 3'd0;
          tailn_q  <= 2'd0;
          crc5_q   <= 5'h1F;
          crc16_q  <= 16'hFFFF;
          tokbits_q <= 5'd0;
        end else if (bit_in) begin
          case (state_q)
            RX_SYNC: begin
              // skip zeros; the first 1 bit ends the sync field and the
              // next bit is byte-aligned PID bit 0.
              if (ibit_i) begin
                state_q  <= RX_PID;
                bitpos_q <= 3'd0;
              end
            end

            RX_PID: begin
              byteq[bitpos_q] <= ibit_i;
              if (bitpos_q == 3'd7) begin
                // wire order is LSB-first: the i-th received bit is byte bit i
                pidbyte_q <= {ibit_i, byteq[6:0]};
                bitpos_q <= 3'd0;
                tokbits_q <= 5'd0;
                tailn_q   <= 2'd0;
                crc5_q    <= 5'h1F;
                crc16_q   <= 16'hFFFF;
                state_q   <= RX_BODY;
              end else begin
                bitpos_q <= bitpos_q + 3'd1;
              end
            end

            RX_BODY: begin
              // CRC machines advance over every content bit regardless of
              // class; the residue property makes the check trivial.
              crc5_q  <= crc5_step(crc5_q, ibit_i);
              crc16_q <= crc16_step(crc16_q, ibit_i);

              // token field capture: bits 0..10 of content
              if (tokbits_q < 5'd11) begin
                field_q[tokbits_q[3:0]] <= ibit_i;
              end
              tokbits_q <= tokbits_q + 5'd1;

              // byte assembly and payload tail management
              byteq[bitpos_q] <= ibit_i;
              if (bitpos_q == 3'd7) begin
                bitpos_q <= 3'd0;
                if (is_data_o) begin
                  // push the completed byte into the tail; emit the byte
                  // that falls out of the 2-deep window as payload.
                  if (tailn_q == 2'd2) begin
                    pdata_o  <= tail0_q;
                    pvalid_o <= 1'b1;
                    tail0_q  <= tail1_q;
                    tail1_q  <= {ibit_i, byteq[6:0]};
                  end else begin
                    if (tailn_q == 2'd0) tail0_q <= {ibit_i, byteq[6:0]};
                    else                 tail1_q <= {ibit_i, byteq[6:0]};
                    tailn_q <= tailn_q + 2'd1;
                  end
                end
              end else begin
                bitpos_q <= bitpos_q + 3'd1;
              end
            end

            default: state_q <= RX_SYNC;
          endcase
        end
      end
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
