// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// CAN error confinement leaf (ISO 11898-1 fault confinement, the
// standard simplified rule set used by most open controllers). The
// leaf aggregates error event pulses from the receive and transmit
// machines, sequences error-frame signaling — six dominant flag bits
// for error-active nodes, recessive for passive, then the
// eight-recessive-bit delimiter wait — maintains the TEC/REC counters,
// derives error-passive and bus-off state, and counts the 128 groups
// of 11 recessive bits for bus-off recovery.
//
// Counter rules implemented: transmitter error TEC += 8 (except
// arbitration loss, which is normal operation), receiver error
// REC += 1, successful transmit TEC -= 1, successful receive REC -= 1,
// TEC/REC >= 128 implies error passive, TEC >= 256 implies bus-off.
// Documented simplifications: the receiver +8 penalty for a dominant
// bit during the error flag is folded into REC += 1, and passive-flag
// echo extension counts bus dominance with the hold rule below.

module g6lc_can_err (
    input  logic       clk_i,
    input  logic       rst_ni,
    input  logic       enable_i,
    input  logic       listen_only_i,
    input  logic       slot_valid_i,
    input  logic       slot_bit_i,
    // error event pulses from the bit-stream machines
    input  logic       rx_err_i,     // any receiver error (stuff/form/crc)
    input  logic       tx_err_i,     // transmitter bit/ack error
    input  logic       tx_done_i,    // successful transmission
    input  logic       rx_done_i,    // successful reception
    input  logic       tx_active_i,  // transmitter owned a frame at error time
    // control back to the machines
    output logic       teardown_o,   // error signaling in progress: drop frames
    output logic       flag_pull_o,  // dominant pull for the active error flag
    output logic [7:0] tec_o,
    output logic [7:0] rec_o,
    output logic       passive_o,
    output logic       busoff_o
);

  logic [8:0] tec, rec;
  logic       sigact;       // inside error signaling
  logic [3:0] flagn;        // flag slots emitted (0..6)
  logic [3:0] delcnt;       // recessive delimiter slots counted
  logic       psv;          // passive flag this signaling episode
  logic       busoff_q;
  logic [3:0] bo_bits;
  logic [7:0] bo_grps;

  assign tec_o = tec[8] ? 8'hff : tec[7:0];
  assign rec_o = rec[8] ? 8'hff : rec[7:0];
  assign passive_o = (tec >= 9'd128) || (rec >= 9'd128);
  assign busoff_o  = busoff_q;
  assign teardown_o = sigact;
  assign flag_pull_o = sigact && !psv && (flagn < 4'd6) && !listen_only_i;

  wire evt = rx_err_i || tx_err_i;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      tec <= 9'd0; rec <= 9'd0;
      sigact <= 1'b0; flagn <= 4'd0; delcnt <= 4'd0; psv <= 1'b0;
      busoff_q <= 1'b0; bo_bits <= 4'd0; bo_grps <= 8'd0;
    end else if (!enable_i) begin
      tec <= 9'd0; rec <= 9'd0;
      sigact <= 1'b0; busoff_q <= 1'b0; bo_bits <= 4'd0; bo_grps <= 8'd0;
    end else begin
      // ---------------- counter bookkeeping ----------------
      if (tx_done_i && tec != 9'd0) tec <= tec - 9'd1;
      if (rx_done_i && rec != 9'd0) rec <= rec - 9'd1;

      // error detection event: start signaling at the next bit
      if (evt && !sigact && !busoff_q) begin
        sigact <= 1'b1;
        flagn <= 4'd0;
        delcnt <= 4'd0;
        psv <= passive_o;
        if (tx_err_i && tx_active_i) begin
          tec <= (tec + 9'd8 > 9'd511) ? 9'd511 : tec + 9'd8;
          if (tec + 9'd8 >= 9'd256) busoff_q <= 1'b1;
        end else begin
          rec <= (rec + 9'd1 > 9'd511) ? 9'd511 : rec + 9'd1;
        end
      end

      // ---------------- signaling sequencer ----------------
      if (sigact && slot_valid_i) begin
        if (flagn < 4'd6) begin
          // passive nodes emit recessive flags; if the bus is dominant
          // during those slots an active partner is echoing and the
          // count simply proceeds — overlap is inherent
          flagn <= flagn + 4'd1;
        end else if (slot_bit_i) begin
          if (delcnt >= 4'd7) begin
            sigact <= 1'b0;
            flagn <= 4'd0;
            delcnt <= 4'd0;
          end else begin
            delcnt <= delcnt + 4'd1;
          end
        end else begin
          delcnt <= 4'd0;   // dominant restarts the delimiter count
        end
      end

      // ---------------- bus-off recovery: 128 x 11 recessive ----------------
      if (busoff_q && slot_valid_i) begin
        if (slot_bit_i) begin
          if (bo_bits == 4'd10) begin
            bo_bits <= 4'd0;
            if (bo_grps == 8'd127) begin
              busoff_q <= 1'b0;
              tec <= 9'd0;
              rec <= 9'd0;
              bo_grps <= 8'd0;
            end else begin
              bo_grps <= bo_grps + 8'd1;
            end
          end else begin
            bo_bits <= bo_bits + 4'd1;
          end
        end else begin
          bo_bits <= 4'd0;
        end
      end
    end
  end

endmodule
