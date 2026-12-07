// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// USB 2.0 packet transmitter, byte-content level. Serializes a full
// packet in wire order: sync byte, PID byte (low nibble then its
// complement), content, check field. Token-class packets (OUT/IN/SETUP/
// SOF/PING) carry the 11-bit field_i plus CRC5; data-class packets
// (DATA0/1/2, MDATA) carry plen_i payload bytes plus CRC16; handshake-
// class packets end after the PID. Check fields transmit MSB first per
// the USB wire convention. eop_o pulses after the final content bit is
// accepted; the EOP line state itself is the link layer's concern.
//
// Payload supply discipline: the engine emits one bit per accepted cycle
// and pulls payload bytes through a one-byte skid buffer. If the producer
// cannot keep the buffer filled the emission stalls, which is a wire
// protocol violation in a real link — the link layer must guarantee
// supply. CRC semantics mirror the g6lc_usb_crc5/16 leaves exactly.

module g6lc_usb2_pkt_tx (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic        start_i,     // begin packet; pid/field/plen sampled
    input  logic [3:0]  pid_i,
    input  logic [10:0] field_i,     // token addr/endp or SOF frame number
    input  logic [9:0]  plen_i,      // payload length for data class

    // payload byte stream (data class only)
    input  logic [7:0]  pdata_i,
    input  logic        pvalid_i,
    output logic        pready_o,

    // wire-order bit stream toward the NRZI encoder
    output logic        obit_o,
    output logic        ovalid_o,
    input  logic        oready_i,

    output logic        eop_o,       // single-cycle pulse after last bit accepted
    output logic        busy_o
);

  typedef enum logic [3:0] {
    TX_IDLE, TX_SYNC, TX_PID, TX_FIELD, TX_CRC5, TX_DATA, TX_CRC16, TX_DONE
  } tx_state_e;

  tx_state_e state_q;
  logic [3:0]  bitpos_q;
  logic [7:0]  pidbyte_q;
  logic [10:0] field_q;
  logic [9:0]  plen_q;
  logic [9:0]  datacnt_q;   // bytes captured into the skid buffer so far
  logic [7:0]  databyte_q;
  logic        bufvalid_q;
  logic [15:0] crc16_q;
  logic [4:0]  crc5_q;
  logic [15:0] crcreg_q;
  logic [4:0]  crcbits_q;

  // Packet class decode from the latched PID byte.
  logic is_token, is_data, is_handshake;
  always_comb begin
    is_token = 1'b0;
    is_data = 1'b0;
    is_handshake = 1'b0;
    case (pidbyte_q[3:0])
      4'h1, 4'h9, 4'hD, 4'h5, 4'h4: is_token = 1'b1;      // OUT IN SETUP SOF PING
      4'h3, 4'hB, 4'h7, 4'hF:       is_data = 1'b1;       // DATA0/1/2 MDATA
      default:                      is_handshake = 1'b1;
    endcase
  end

  assign busy_o = (state_q != TX_IDLE);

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

  // Outgoing bit selection. Emission only occurs when content is actually
  // available (the skid buffer covers the data phase).
  logic cur_bit;
  logic emitting;

  always_comb begin
    cur_bit  = 1'b0;
    emitting = 1'b0;
    case (state_q)
      TX_SYNC:  begin cur_bit = (bitpos_q == 4'd7); emitting = 1'b1; end
      TX_PID:   begin cur_bit = pidbyte_q[bitpos_q[2:0]]; emitting = 1'b1; end
      TX_FIELD: begin cur_bit = field_q[bitpos_q]; emitting = 1'b1; end
      TX_CRC5:  begin cur_bit = crcreg_q[4]; emitting = 1'b1; end
      TX_DATA:  begin cur_bit = databyte_q[bitpos_q[2:0]]; emitting = bufvalid_q; end
      TX_CRC16: begin cur_bit = crcreg_q[15]; emitting = 1'b1; end
      default:  emitting = 1'b0;
    endcase
  end

  assign ovalid_o = emitting;
  assign obit_o   = cur_bit;
  wire step = emitting && oready_i;

  // Skid buffer refill: pull a byte whenever the buffer is empty and
  // bytes remain. This is independent of the bit emission timing, so a
  // well-supplied producer keeps the wire gapless.
  logic need_byte;
  // prefetch is allowed as soon as the packet class is known so the first
  // payload byte is already in the skid buffer when the data phase opens.
  assign need_byte = (state_q != TX_IDLE) && (state_q != TX_DONE) && is_data &&
                     !bufvalid_q && (datacnt_q < plen_q);
  assign pready_o  = need_byte;
  wire buf_fill = need_byte && pvalid_i;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q    <= TX_IDLE;
      bitpos_q   <= 4'd0;
      pidbyte_q  <= 8'h00;
      field_q    <= 11'h0;
      plen_q     <= 10'h0;
      datacnt_q  <= 10'h0;
      databyte_q <= 8'h00;
      bufvalid_q <= 1'b0;
      crc16_q    <= 16'hFFFF;
      crc5_q     <= 5'h1F;
      crcreg_q   <= 16'h0;
      crcbits_q  <= 5'd0;
      eop_o      <= 1'b0;
    end else begin
      eop_o <= 1'b0;

      // skid buffer capture
      if (buf_fill) begin
        databyte_q <= pdata_i;
        bufvalid_q <= 1'b1;
        datacnt_q  <= datacnt_q + 10'd1;
      end

      case (state_q)
        TX_IDLE: begin
          if (start_i) begin
            pidbyte_q  <= {~pid_i, pid_i};
            field_q    <= field_i;
            plen_q     <= plen_i;
            datacnt_q  <= 10'd0;
            bufvalid_q <= 1'b0;
            crc16_q    <= 16'hFFFF;
            crc5_q     <= 5'h1F;
            bitpos_q   <= 4'd0;
            state_q    <= TX_SYNC;
          end
        end

        TX_SYNC: begin
          if (step) begin
            if (bitpos_q == 4'd7) begin
              bitpos_q <= 4'd0;
              state_q  <= TX_PID;
            end else begin
              bitpos_q <= bitpos_q + 4'd1;
            end
          end
        end

        TX_PID: begin
          if (step) begin
            if (bitpos_q == 4'd7) begin
              bitpos_q <= 4'd0;
              if (is_handshake) begin
                state_q <= TX_DONE;
              end else if (is_token) begin
                state_q <= TX_FIELD;
              end else if (plen_q == 10'd0) begin
                crcreg_q  <= ~crc16_q;
                crcbits_q <= 5'd16;
                state_q   <= TX_CRC16;
              end else begin
                state_q <= TX_DATA;
              end
            end else begin
              bitpos_q <= bitpos_q + 4'd1;
            end
          end
        end

        TX_FIELD: begin
          if (step) begin
            crc5_q <= crc5_step(crc5_q, cur_bit);
            if (bitpos_q == 4'd10) begin
              bitpos_q  <= 4'd0;
              crcreg_q  <= {11'h0, ~crc5_step(crc5_q, cur_bit)};
              crcbits_q <= 5'd5;
              state_q   <= TX_CRC5;
            end else begin
              bitpos_q <= bitpos_q + 4'd1;
            end
          end
        end

        TX_CRC5: begin
          if (step) begin
            crcreg_q[4:0] <= {crcreg_q[3:0], 1'b0};
            crcbits_q <= crcbits_q - 5'd1;
            if (crcbits_q == 5'd1) state_q <= TX_DONE;
          end
        end

        TX_DATA: begin
          if (step) begin
            crc16_q <= crc16_step(crc16_q, cur_bit);
            if (bitpos_q == 4'd7) begin
              bitpos_q   <= 4'd0;
              bufvalid_q <= 1'b0;
              if (datacnt_q == plen_q) begin
                crcreg_q  <= ~crc16_step(crc16_q, cur_bit);
                crcbits_q <= 5'd16;
                state_q   <= TX_CRC16;
              end
            end else begin
              bitpos_q <= bitpos_q + 4'd1;
            end
          end
        end

        TX_CRC16: begin
          if (step) begin
            crcreg_q <= {crcreg_q[14:0], 1'b0};
            crcbits_q <= crcbits_q - 5'd1;
            if (crcbits_q == 5'd1) state_q <= TX_DONE;
          end
        end

        TX_DONE: begin
          eop_o   <= 1'b1;
          state_q <= TX_IDLE;
        end

        default: state_q <= TX_IDLE;
      endcase
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
