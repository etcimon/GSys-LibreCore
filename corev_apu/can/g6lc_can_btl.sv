// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// CAN bit-timing leaf. A time-quanta prescaler feeds a bit-phase
// counter of length sync(1) + tseg1+1 + tseg2+1 quanta; at the end of
// the phase-1 segment the bus is sampled into a register and presented
// to consumers one clock later as a (slot_valid, slot_bit) pair — the
// single timing contract of the whole controller: every downstream
// machine advances exactly once per bit time, fully synchronous, with
// the sample already registered so no combinational path crosses the
// bus wire. Recessive-to-dominant edges sampled while the node is not
// itself driving dominant hard-sync the phase counter to the edge.
//
// Documented simplification: hard synchronization replaces the
// SJW-limited phase-error correction of ISO 11898-1, restricted to
// the bus-idle SOF edge exactly as the spec restricts hard sync. Every node
// in the synchronous isolated contexts shares one time base, so phase error
// never accumulates and the behavior is identical; a production
// asynchronous refinement adds true resynchronization here without
// touching the slot contract.

module g6lc_can_btl (
    input  logic       clk_i,
    input  logic       rst_ni,
    input  logic       enable_i,
    input  logic [7:0] brp_i,      // tq = brp+1 clocks
    input  logic [3:0] tseg1_i,    // prop+phase1 length minus one (0..15 -> 1..16 tq)
    input  logic [2:0] tseg2_i,    // phase2 length minus one (0..7 -> 1..8 tq)
    input  logic       bus_i,      // wire value (already loopback-folded)
    input  logic       drive_i,    // node drives dominant this bit
    input  logic       idle_i,     // receiver idle: hard sync allowed
    output logic       slot_valid_o, // one-clock strobe, once per bit time
    output logic       slot_bit_o,   // registered bus sample for the slot
    output logic       bit_start_o   // strobe at the first tq of a bit
);

  logic [7:0] brp_cnt;
  logic       tq_tick;
  logic [4:0] seg_cnt;
  logic [4:0] bit_len;

  assign bit_len = 5'd3 + {1'b0, tseg1_i} + {2'b0, tseg2_i};

  logic bus_q, bus_qq;
  logic hard_sync;

  // edge detection at the tq rate, suppressed while driving dominant
  assign hard_sync = tq_tick && bus_qq && !bus_q && !drive_i && idle_i;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      brp_cnt <= 8'd0;
      tq_tick <= 1'b0;
    end else begin
      tq_tick <= 1'b0;
      if (!enable_i) begin
        brp_cnt <= 8'd0;
      end else if (brp_cnt >= brp_i) begin
        brp_cnt <= 8'd0;
        tq_tick <= 1'b1;
      end else begin
        brp_cnt <= brp_cnt + 8'd1;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      bus_q  <= 1'b1;
      bus_qq <= 1'b1;
    end else if (tq_tick) begin
      bus_qq <= bus_q;
      bus_q  <= bus_i;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      seg_cnt <= 5'd0;
    end else if (!enable_i) begin
      seg_cnt <= 5'd0;
    end else if (hard_sync) begin
      seg_cnt <= 5'd1;
    end else if (tq_tick) begin
      if (seg_cnt >= bit_len - 5'd1) seg_cnt <= 5'd0;
      else                         seg_cnt <= seg_cnt + 5'd1;
    end
  end

  // sample at the first tq of TSEG2, i.e. the end of TSEG1; register
  // the sample and raise the slot strobe in the following clock
  wire sample_now = enable_i && tq_tick && (seg_cnt == {1'b0, tseg1_i} + 5'd1);
  assign bit_start_o = enable_i && tq_tick && (seg_cnt == bit_len - 5'd1);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      slot_valid_o <= 1'b0;
      slot_bit_o   <= 1'b1;
    end else begin
      slot_valid_o <= sample_now;
      if (sample_now) slot_bit_o <= bus_i;
    end
  end

endmodule
