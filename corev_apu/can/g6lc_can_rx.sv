// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// CAN receive bit-stream machine. Mirror of the transmitter's index
// model: once a dominant sample on the idle bus marks a SOF, rx_idx
// counts content bits with exactly the transmitter's layout, and every
// structural question — format branch, field boundary, stuff region,
// CRC comparison point, ACK slot, EOF, intermission — is a decode of
// the same index arithmetic. Stuff bits are dropped without advancing
// the content index; a stuff bit that fails the complement rule is a
// stuff error. Dynamic frame geometry (extended vs standard, data
// length) resolves as the parse reaches the deciding bits, using the
// identical equations as the transmitter so the two machines cannot
// drift apart.
//
// The receiver raises rx_ackq during the ACK slot when the frame has
// passed CRC and the node is not the frame's own transmitter; the top
// folds that into the bus drive. Formats and counter operations follow
// the documented simplified rule set in g6lc_can_err.

module g6lc_can_rx (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        enable_i,
    input  logic        listen_only_i,  // never ack, never error-flag
    input  logic        slot_valid_i,
    input  logic        slot_bit_i,
    input  logic        tx_active_i,    // transmitter owns the current frame
    input  logic        teardown_i,     // error signaling active: drop parse
    output logic        idle_o,         // bus idle and intermission complete
    output logic        ack_pull_o,     // dominant pull request for the ACK slot
    output logic        rx_valid_o,     // pulse: complete valid frame
    output logic [28:0] rx_id_o,
    output logic        rx_ide_o,
    output logic        rx_rtr_o,
    output logic [3:0]  rx_dlc_o,
    output logic [63:0] rx_data_o,
    output logic        err_stuff_o,    // pulse: stuff rule violated
    output logic        err_form_o,     // pulse: fixed-format bit violated
    output logic        err_crc_o,      // pulse: crc mismatch
    output logic        inframe_o       // inside a frame (bus busy)
);

  import g6lc_can_pkg::can_crc15_next;

  // parse states: IDLE/IFS plus content-indexed FRAME
  typedef enum logic [1:0] {R_IDLE, R_FRAME, R_IFS} rstate_e;

  rstate_e   st;
  logic [7:0] rx_idx;        // content bit index; 0 = SOF position
  logic [7:0] crc0;          // first crc index, resolved at DLC end
  logic [7:0] eof_end;
  logic [7:0] ack_idx;
  logic       geom_fixed;    // crc0/eof geometry resolved
  logic       ide_q, rtr_q, sw_q;
  logic [28:0] id_q;
  logic [3:0]  dlcsh;
  logic [3:0]  dlc_q;
  logic [63:0] datash;
  logic [14:0] crcval;
  logic [14:0] crcsh;        // shifted-in crc check field
  logic [2:0]  run;
  logic        lastb;
  logic        drop;         // current bit must be a stuff bit
  logic        ackq;
  logic [1:0]  ifs_cnt;
  logic        crc_ok;

  assign inframe_o = (st == R_FRAME);
  assign idle_o    = (st == R_IDLE);
  assign ack_pull_o = (st == R_FRAME) && ackq && (rx_idx == ack_idx) && !listen_only_i;

  function automatic logic [7:0] data_start(input logic ide);
    return ide ? 8'd39 : 8'd19;
  endfunction

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st <= R_IDLE;
      rx_idx <= 8'd0; crc0 <= 8'd0; eof_end <= 8'd0; ack_idx <= 8'd0;
      geom_fixed <= 1'b0;
      ide_q <= 1'b0; rtr_q <= 1'b0; sw_q <= 1'b0; id_q <= 29'd0;
      dlcsh <= 4'd0; dlc_q <= 4'd0; datash <= 64'd0;
      crcval <= 15'd0; crcsh <= 15'd0;
      run <= 3'd0; lastb <= 1'b1; drop <= 1'b0;
      ackq <= 1'b0; ifs_cnt <= 2'd0; crc_ok <= 1'b0;
      rx_valid_o <= 1'b0; rx_id_o <= 29'd0; rx_ide_o <= 1'b0;
      rx_rtr_o <= 1'b0; rx_dlc_o <= 4'd0; rx_data_o <= 64'd0;
      err_stuff_o <= 1'b0; err_form_o <= 1'b0; err_crc_o <= 1'b0;
    end else begin
      rx_valid_o <= 1'b0;
      err_stuff_o <= 1'b0; err_form_o <= 1'b0; err_crc_o <= 1'b0;

      if (!enable_i) begin
        st <= R_IDLE;
      end else if (teardown_i && st == R_FRAME) begin
        st <= R_IDLE;          // error signaling corrupts any frame in progress
        ackq <= 1'b0;
      end else if (slot_valid_i) begin
        case (st)
          // -----------------------------------------------------------
          R_IDLE: begin
            if (!slot_bit_i) begin
              // dominant on idle bus: this slot IS the SOF (content idx 0)
              st <= R_FRAME;
              rx_idx <= 8'd1;
              geom_fixed <= 1'b0;
              crcval <= can_crc15_next(15'd0, 1'b0); // fold the SOF bit
              run <= 3'd1;
              lastb <= 1'b0;
              drop <= 1'b0;
              ackq <= 1'b0;
              crc_ok <= 1'b0;
              id_q <= 29'd0; dlcsh <= 4'd0; datash <= 64'd0; crcsh <= 15'd0;
            end
          end
          // -----------------------------------------------------------
          R_IFS: begin
            if (!slot_bit_i) begin
              // dominant in intermission: new SOF now
              st <= R_FRAME;
              rx_idx <= 8'd1;
              geom_fixed <= 1'b0;
              crcval <= can_crc15_next(15'd0, 1'b0);
              run <= 3'd1;
              lastb <= 1'b0;
              drop <= 1'b0;
              ackq <= 1'b0;
              crc_ok <= 1'b0;
              id_q <= 29'd0; dlcsh <= 4'd0; datash <= 64'd0; crcsh <= 15'd0;
            end else if (ifs_cnt == 2'd2) begin
              st <= R_IDLE;
            end else begin
              ifs_cnt <= ifs_cnt + 2'd1;
            end
          end
          // -----------------------------------------------------------
          R_FRAME: begin
            if (drop) begin
              // stuff bit: must be the complement of the run; no content
              drop <= 1'b0;
              if (slot_bit_i == lastb) err_stuff_o <= 1'b1;
              lastb <= slot_bit_i;
              run <= 3'd1;
            end else begin
              // advance the content parse with this bit
              logic [7:0] idx;
              idx = rx_idx;

              // stuff-run bookkeeping over the stuff region
              if (!geom_fixed || idx <= crc0 + 8'd14) begin
                if (slot_bit_i == lastb) begin
                  if (run >= 3'd4) drop <= 1'b1;
                  else run <= run + 3'd1;
                end else begin
                  run <= 3'd1;
                end
                lastb <= slot_bit_i;
              end

              // crc folding for SOF..last data bit (idx 0 already folded)
              if (idx >= 8'd1 && (!geom_fixed || idx < crc0) &&
                  !(geom_fixed && idx >= crc0)) begin
                crcval <= can_crc15_next(crcval, slot_bit_i);
              end

              // field decode at the current index
              if (idx <= 8'd11) begin
                id_q <= {id_q[27:0], slot_bit_i};
                rx_idx <= idx + 8'd1;
              end else if (idx == 8'd12) begin
                sw_q <= slot_bit_i;          // RTR(std) / SRR(ext)
                rx_idx <= idx + 8'd1;
              end else if (idx == 8'd13) begin
                if (slot_bit_i) begin
                  ide_q <= 1'b1;             // IDE recessive: extended
                  rtr_q <= 1'b0;
                end else begin
                  ide_q <= 1'b0;
                  rtr_q <= sw_q;             // sw was the RTR bit
                end
                rx_idx <= idx + 8'd1;
              end else if (ide_q && idx <= 8'd31) begin
                id_q <= {id_q[27:0], slot_bit_i};
                rx_idx <= idx + 8'd1;
              end else if (ide_q && idx == 8'd32) begin
                rtr_q <= slot_bit_i;
                rx_idx <= idx + 8'd1;
              end else if ((!ide_q && idx == 8'd14) ||
                           (ide_q && (idx == 8'd33 || idx == 8'd34))) begin
                rx_idx <= idx + 8'd1;        // reserved bits r1/r0
              end else if (idx <= (ide_q ? 8'd38 : 8'd18) &&
                           idx >= (ide_q ? 8'd35 : 8'd15)) begin
                dlcsh <= {dlcsh[2:0], slot_bit_i};
                if (idx == (ide_q ? 8'd38 : 8'd18)) begin
                  // DLC complete: resolve geometry now
                  logic [3:0] dlcv;
                  logic [6:0] nbits;
                  logic [7:0] c0;
                  dlcv = {dlcsh[2:0], slot_bit_i};
                  nbits = (rtr_q || dlcv == 4'd0) ? 7'd0 :
                          (dlcv > 4'd8 ? 7'd64 : {3'b0, dlcv} * 7'd8);
                  c0 = (ide_q ? 8'd39 : 8'd19) + {1'b0, nbits};
                  dlc_q <= dlcv;
                  crc0 <= c0;
                  ack_idx <= c0 + 8'd16;
                  eof_end <= c0 + 8'd25;
                  geom_fixed <= 1'b1;
                end
                rx_idx <= idx + 8'd1;
              end else if (geom_fixed && idx < crc0) begin
                datash <= {datash[62:0], slot_bit_i};
                rx_idx <= idx + 8'd1;
              end else if (geom_fixed && idx < crc0 + 8'd15) begin
                crcsh <= {crcsh[13:0], slot_bit_i};
                if (idx == crc0 + 8'd14) begin
                  if ({crcsh[13:0], slot_bit_i} != crcval) err_crc_o <= 1'b1;
                  else crc_ok <= 1'b1;
                end
                rx_idx <= idx + 8'd1;
              end else if (geom_fixed && idx == crc0 + 8'd15) begin
                // crc delimiter must be recessive
                if (!slot_bit_i) err_form_o <= 1'b1;
                // arm the ack for the next slot: crc passed, not own frame
                if (crc_ok && !tx_active_i && !listen_only_i)
                  ackq <= 1'b1;
                rx_idx <= idx + 8'd1;
              end else if (geom_fixed && idx == ack_idx) begin
                ackq <= 1'b0;
                rx_idx <= idx + 8'd1;
              end else if (geom_fixed && idx == ack_idx + 8'd1) begin
                if (!slot_bit_i) err_form_o <= 1'b1;   // ack delimiter
                rx_idx <= idx + 8'd1;
              end else if (geom_fixed && idx < eof_end) begin
                // EOF bits: must be recessive
                if (!slot_bit_i) err_form_o <= 1'b1;
                if (idx == eof_end - 8'd1) begin
                  // frame complete
                  if (crc_ok) begin
                    rx_valid_o <= 1'b1;
                    rx_id_o <= ide_q ? id_q : {18'd0, id_q[10:0]};
                    rx_ide_o <= ide_q;
                    rx_rtr_o <= rtr_q;
                    rx_dlc_o <= dlc_q;
                    begin
                      logic [7:0] nb;
                      nb = rtr_q ? 8'd0 : (dlc_q > 4'd8 ? 8'd64 : {4'b0, dlc_q} * 8'd8);
                      rx_data_o <= (nb == 8'd0) ? 64'd0 : (datash << (8'd64 - nb));
                    end
                  end
                  st <= R_IFS;
                  ifs_cnt <= 2'd0;
                end else begin
                  rx_idx <= idx + 8'd1;
                end
              end else begin
                rx_idx <= idx + 8'd1;
              end
            end
          end
          default: st <= R_IDLE;
        endcase
      end
    end
  end

endmodule
