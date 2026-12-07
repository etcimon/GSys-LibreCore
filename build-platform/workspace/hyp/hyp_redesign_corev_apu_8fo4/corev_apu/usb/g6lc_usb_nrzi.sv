// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// USB NRZI line coder with bit stuffing. Encode: a data 0 toggles the
// line state, a data 1 holds it; after six consecutive data ones a stuff
// 0 is inserted (input stalls for one cycle through enc_ready_o).
// Decode: inverse recovery with stuff-bit removal; a seventh consecutive
// one is a bit-stuff error, reported on dec_stuff_err_o. The initial
// line state at packet start is 1 in both directions; packet framing and
// J/K polarity are the packet layer's concern, not this leaf's.
//
// Backpressure discipline: while enc_active_i is held, the encoder
// accepts one input bit per cycle when enc_ready_o is high. If the final
// data bit completes six consecutive ones, hold enc_active_i one further
// cycle with enc_valid_i low so the pending stuff bit flushes.

module g6lc_usb_nrzi (
    input  logic clk_i,
    input  logic rst_ni,

    // Encoder: data bits in wire order (LSB first as they come from the
    // packet layer), one bit per valid/ready cycle.
    input  logic enc_active_i,
    input  logic enc_valid_i,
    input  logic enc_bit_i,
    output logic enc_ready_o,
    output logic enc_out_valid_o,
    output logic enc_out_bit_o,

    // Decoder: line bits in wire order, one bit per valid cycle. Output
    // valid is suppressed on dropped stuff bits.
    input  logic dec_active_i,
    input  logic dec_valid_i,
    input  logic dec_bit_i,
    output logic dec_out_valid_o,
    output logic dec_out_bit_o,
    output logic dec_stuff_err_o
);

  // ---------------------------------------------------------------
  // Encoder
  // ---------------------------------------------------------------
  logic       enc_state_q;   // current line level
  logic [2:0] enc_ones_q;    // consecutive data ones (0..6)
  logic       insert_stuff;

  assign insert_stuff    = enc_active_i && (enc_ones_q == 3'd6);
  assign enc_ready_o     = !insert_stuff;
  assign enc_out_valid_o = enc_active_i && (insert_stuff || enc_valid_i);

  always_comb begin
    if (insert_stuff) begin
      // stuff bit is a data 0: force a transition
      enc_out_bit_o = !enc_state_q;
    end else if (enc_bit_i) begin
      enc_out_bit_o = enc_state_q;    // data 1: hold
    end else begin
      enc_out_bit_o = !enc_state_q;   // data 0: transition
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      enc_state_q <= 1'b1;
      enc_ones_q  <= 3'd0;
    end else if (!enc_active_i) begin
      enc_state_q <= 1'b1;
      enc_ones_q  <= 3'd0;
    end else if (insert_stuff) begin
      enc_state_q <= !enc_state_q;
      enc_ones_q  <= 3'd0;
    end else if (enc_valid_i) begin
      enc_state_q <= enc_bit_i ? enc_state_q : !enc_state_q;
      enc_ones_q  <= enc_bit_i ? (enc_ones_q + 3'd1) : 3'd0;
    end
  end

  // ---------------------------------------------------------------
  // Decoder
  // ---------------------------------------------------------------
  logic       dec_state_q;   // previous line level
  logic [2:0] dec_ones_q;    // consecutive recovered ones (0..6)
  logic       dec_bit;       // recovered data bit for the current input

  assign dec_bit = (dec_bit_i == dec_state_q);  // hold = 1, transition = 0

  always_comb begin
    dec_out_valid_o = 1'b0;
    dec_out_bit_o   = dec_bit;
    dec_stuff_err_o = 1'b0;
    if (dec_active_i && dec_valid_i) begin
      if (dec_ones_q == 3'd6) begin
        if (dec_bit) begin
          // seventh consecutive one: bit-stuff error. The bit is still
          // forwarded so the stream stays bit-aligned; the packet layer
          // discards the packet.
          dec_out_valid_o = 1'b1;
          dec_stuff_err_o = 1'b1;
        end
        // a zero in this position is the stuff bit: dropped (valid stays 0)
      end else begin
        dec_out_valid_o = 1'b1;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      dec_state_q <= 1'b1;
      dec_ones_q  <= 3'd0;
    end else if (!dec_active_i) begin
      dec_state_q <= 1'b1;
      dec_ones_q  <= 3'd0;
    end else if (dec_valid_i) begin
      dec_state_q <= dec_bit_i;
      if (dec_ones_q == 3'd6) begin
        dec_ones_q <= dec_bit ? 3'd6 : 3'd0;
      end else begin
        dec_ones_q <= dec_bit ? (dec_ones_q + 3'd1) : 3'd0;
      end
    end
  end

endmodule
