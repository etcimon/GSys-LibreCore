// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// CAN transmit bit-stream machine. Index-based serialization: bit_idx
// is the index of the content bit currently on the wire (0 = SOF) and
// every property of a bit — value, stuff-region membership,
// arbitration-window membership, ACK-slot identity — is a pure
// combinational decode of the index and the frame registers, so the
// machine is one counter and one mux instead of a field FSM. Slot
// structure is strictly layered: (1) evaluate the bit that just ended
// and derive the abort decision, (2) abort or advance. The advance
// path registers the drive for the next bit in the same edge, giving
// the wire a full bit-time minus the sample offset to settle.
//
// Stuffing: run-length tracking covers content bits only. A run of
// five inserts exactly one stuff slot in which the content index
// freezes; the stuff bit itself restarts the run bookkeeping. CRC15
// folds bit-by-bit as content transmits, using the post-update local
// inside the slot process so the first CRC bit is correctly timed at
// the data/CRC boundary.
//
// Documented deviation: a dominant sample inside the transmitter's own
// EOF aborts the frame for retransmission without an error-counter
// penalty event (the strict Bosch form-error accounting for this case
// is folded into the retry).

module g6lc_can_tx (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        enable_i,
    input  logic        loopback_i,    // ack not required in self-test
    input  logic        busoff_i,      // transmission inhibited
    input  logic        slot_valid_i,
    input  logic        slot_bit_i,
    input  logic        rx_idle_i,     // bus idle per the receive machine
    input  logic        teardown_i,    // error signaling active: abort now
    input  logic        tx_req_i,
    input  logic [28:0] tx_id_i,
    input  logic        tx_ide_i,
    input  logic        tx_rtr_i,
    input  logic [3:0]  tx_dlc_i,
    input  logic [63:0] tx_data_i,
    output logic        busy_o,
    output logic        done_o,        // pulse: frame completed through EOF
    output logic        nack_o,        // pulse: frame aborted, retry required
    output logic        arb_lost_o,    // pulse qualifier: abort was arbitration
    output logic        drive_o,       // dominant pull request this bit
    output logic        err_bit_o      // pulse: bit error detected
);

  import g6lc_can_pkg::can_crc15_next;

  logic        active;
  logic [7:0]  bit_idx;      // content bit on the wire right now
  logic [7:0]  crc0;         // index of the first CRC bit
  logic [7:0]  eof_end;      // index one past the final EOF bit
  logic [7:0]  arb_end;      // last arbitration index (inclusive)
  logic [7:0]  ack_idx;      // index of the ACK slot
  logic        drv;          // registered drive for the current bit
  logic        stuffslot;    // the current bit is a stuff bit
  logic        pendstuff;    // next slot must be a stuff bit
  logic [2:0]  run;          // run length of equal content bits so far
  logic        lastc;        // value of the most recent wire bit
  logic        ide_q, rtr_q;
  logic [28:0] id_q;
  logic [3:0]  dlc_q;
  logic [63:0] data_q;
  logic [14:0] crcval;
  logic        eof_abrt;

  assign busy_o  = active;
  assign drive_o = active && !drv && enable_i;

  // content bit decode for index i. cval is the post-update crc local.
  function automatic logic content(input logic [7:0]  i,
                                   input logic [28:0] id,
                                   input logic        ide,
                                   input logic        rtr,
                                   input logic [3:0]  dlc,
                                   input logic [63:0] dat,
                                   input logic [14:0] cval,
                                   input logic [7:0]  c0);
    begin
      if (i == 8'd0) return 1'b0;                        // SOF
      if (ide) begin
        if (i <= 8'd11) return id[29-i];                 // base id[28..18]
        if (i == 8'd12) return 1'b1;                     // SRR recessive
        if (i == 8'd13) return 1'b1;                     // IDE recessive
        if (i <= 8'd31) return id[31-i];                 // low id[17..0]
        if (i == 8'd32) return rtr;
        if (i <= 8'd34) return 1'b0;                     // r1 r0
        if (i <= 8'd38) return dlc[38-i];
        if (i <  c0)    return dat[63 - (i - 8'd39)];
      end else begin
        if (i <= 8'd11) return id[11-i];                 // base id[10..0]
        if (i == 8'd12) return rtr;
        if (i == 8'd13) return 1'b0;                     // IDE dominant
        if (i == 8'd14) return 1'b0;                     // r0
        if (i <= 8'd18) return dlc[18-i];
        if (i <  c0)    return dat[63 - (i - 8'd19)];
      end
      if (i < c0 + 8'd15) return cval[14 - (i - c0)];
      return 1'b1;                                       // delimiters/eof
    end
  endfunction

  wire in_stuff_region = (bit_idx <= crc0 + 8'd14); // SOF .. last crc bit
  wire in_arb_window   = (bit_idx >= 8'd1) && (bit_idx <= arb_end);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      active <= 1'b0;
      bit_idx <= 8'd0;
      crc0 <= 8'd0; eof_end <= 8'd0; arb_end <= 8'd0; ack_idx <= 8'd0;
      drv <= 1'b1; stuffslot <= 1'b0; pendstuff <= 1'b0;
      run <= 3'd0; lastc <= 1'b1;
      ide_q <= 1'b0; rtr_q <= 1'b0; id_q <= 29'd0;
      dlc_q <= 4'd0; data_q <= 64'd0; crcval <= 15'd0;
      done_o <= 1'b0; nack_o <= 1'b0; arb_lost_o <= 1'b0;
      err_bit_o <= 1'b0; eof_abrt <= 1'b0;
    end else begin
      done_o <= 1'b0; nack_o <= 1'b0; arb_lost_o <= 1'b0;
      err_bit_o <= 1'b0;

      if (!enable_i) begin
        active <= 1'b0;
        drv <= 1'b1;
      end else if (!active) begin
        if (tx_req_i && !busoff_i && !teardown_i && rx_idle_i && slot_valid_i && slot_bit_i) begin
          active <= 1'b1;
          bit_idx <= 8'd0;
          ide_q <= tx_ide_i; rtr_q <= tx_rtr_i;
          id_q <= tx_id_i; dlc_q <= tx_dlc_i; data_q <= tx_data_i;
          crcval <= 15'd0;
          run <= 3'd0; lastc <= 1'b1;
          stuffslot <= 1'b0; pendstuff <= 1'b0;
          eof_abrt <= 1'b0;
          begin
            logic [7:0] c0;
            c0 = (tx_ide_i ? 8'd39 : 8'd19) +
                 {1'b0, ((tx_rtr_i || tx_dlc_i == 4'd0) ? 7'd0 :
                         (tx_dlc_i > 4'd8 ? 7'd64 : {3'b0, tx_dlc_i} * 7'd8))};
            crc0    <= c0;
            ack_idx <= c0 + 8'd16;
            eof_end <= c0 + 8'd25;
            arb_end <= tx_ide_i ? 8'd32 : 8'd12;
          end
          drv <= 1'b0;   // SOF dominant, driven from the next bit boundary
        end
      end else if (teardown_i) begin
        active <= 1'b0;
        nack_o <= 1'b1;
        drv <= 1'b1;
      end else if (slot_valid_i) begin
        // ---------------- layer 1: evaluate the ending bit ----------------
        logic abort, is_err, is_loss;
        abort  = 1'b0;
        is_err = 1'b0;
        is_loss = 1'b0;
        if (!stuffslot) begin
          if (in_arb_window) begin
            if (drv && !slot_bit_i) begin
              abort = 1'b1; is_loss = 1'b1;
            end else if (!drv && slot_bit_i) begin
              abort = 1'b1; is_err = 1'b1;
            end
          end else if (bit_idx == ack_idx) begin
            // no abort on ack error here; the frame is effectively over,
            // the error leaf is notified so signaling and counters run
            if (slot_bit_i && !loopback_i) begin
              is_err = 1'b1;
              abort = 1'b1;
            end
          end else if (bit_idx != 8'd0 && bit_idx < eof_end - 8'd7 &&
                       bit_idx != ack_idx) begin
            if (drv != slot_bit_i) begin
              abort = 1'b1; is_err = 1'b1;
            end
          end else if (bit_idx >= eof_end - 8'd7) begin
            // EOF window: a dominant sample means another node is
            // error-signalling this frame; abort for retry, no penalty
            if (!slot_bit_i) abort = 1'b1;
          end
        end

        // ---------------- layer 2: abort or advance ----------------
        if (abort) begin
          active <= 1'b0;
          nack_o <= 1'b1;
          arb_lost_o <= is_loss;
          err_bit_o  <= is_err;
          drv <= 1'b1;
        end else if (bit_idx == eof_end - 8'd1 && !stuffslot) begin
          active <= 1'b0;
          done_o <= 1'b1;
          drv <= 1'b1;
        end else if (stuffslot) begin
          // the stuff bit just ended; resume content with the frozen index
          stuffslot <= 1'b0;
          lastc <= drv;              // stuff bit restarts the run bookkeeping
          run <= 3'd1;
          begin
            logic [7:0] nidx;
            logic       nbit;
            nidx = bit_idx + 8'd1;
            nbit = content(nidx, id_q, ide_q, rtr_q, dlc_q, data_q, crcval, crc0);
            bit_idx <= nidx;
            drv <= nbit;
          end
        end else begin
          // normal content-bit advance
          logic        cb;
          logic [14:0] crcv;
          logic [2:0]  run2;
          cb = drv;
          crcv = crcval;
          if (bit_idx < crc0) crcv = can_crc15_next(crcval, cb);
          crcval <= crcv;

          // run bookkeeping over stuff-region content bits
          run2 = run;
          if (in_stuff_region) begin
            if (cb == lastc) run2 = run + 3'd1;
            else             run2 = 3'd1;
            lastc <= cb;
            run <= run2;
          end

          if (in_stuff_region && run2 == 3'd5 && (bit_idx + 8'd1) < eof_end) begin
            // insert a stuff bit in the next slot; content index freezes
            pendstuff <= 1'b0;
            stuffslot <= 1'b1;
            drv <= ~cb;
          end else if (bit_idx + 8'd1 < eof_end) begin
            logic [7:0] nidx;
            logic       nbit;
            nidx = bit_idx + 8'd1;
            nbit = content(nidx, id_q, ide_q, rtr_q, dlc_q, data_q, crcv, crc0);
            bit_idx <= nidx;
            drv <= nbit;
          end
        end
      end
    end
  end

endmodule
