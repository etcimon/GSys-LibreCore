// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// g6lc_apu_rop_wc — FP10-A / NR4-WC output-merge pixel write-combiner &
// NR1 burst coalescer (specs/architecture/performance-area-scalability.md
// §16.2/§16.4, on the §14.1 apu_mp burst port).
//
// Sits between the rasteriser ROP (`g6lc_apu_rast` `S_ROP_*`/`S_BL_*`) or
// the tile-buffer writeback and the `g6lc_apu_apmem` NR1 port.  Adjacent
// fragments that land in the same 8-byte beat merge into one write beat
// (two RGBA8 pixels, or the matching packing for narrower formats); a run
// of consecutive beats in a row merges into one NR1 burst.  Non-adjacent
// fragments (overdraw, discard, helper lanes, domain switch, 64-byte
// cache-line crossing, full buffer) fall back to per-beat / per-burst
// emission — correctness never depends on adjacency, and per-pixel program
// order is preserved exactly (later pixel wins on overlapping byte lanes).
//
// CS-2d ping-pong double buffer: a collect bank (c_*) accepts upstream
// pixels every cycle while a drain bank (d_*) streams the previous run
// as an NR1 burst — upstream stalls only when BOTH banks are occupied.
// Collect rules (one upstream pixel_store beat per accept):
//   * empty collect bank      -> seed slot 0 (base_addr, dom, data, strb)
//   * same tail beat + same dom-> per-byte merge into c[tail] (disjoint
//                                lanes union; overlapping lanes the later
//                                pixel wins), cnt unchanged
//   * next beat + same dom + cnt<MaxBurst + same 64B line
//                              -> append slot cnt, cnt++
//   * collect miss / full bank / flush_i, drain bank free
//                              -> atomic handoff c_* -> d_* on the same
//                                edge; a miss additionally seeds the new
//                                pixel into the fresh collect bank
//                                (zero stall cycles)
//   * collect miss while the drain bank is busy
//                              -> stall pix_ready_o until the drain
//                                completes (bounded: 2 banks deep)
//
// Downstream it emits apu_mp_req_t bursts from the drain bank: beats =
// buffered count, we = 1, addr = burst base (captured once — apmem
// auto-increments), wdata/wstrb streamed per beat through the
// req_valid/req_ready handshake.  The drain bank's payload storage is
// eligible for recycling with park_en_i from the first B-wait cycle —
// while the burst still owns the NR1 port until B lands — so a successor
// parked in D_PARK_B only issues afterwards and same-address write order
// is strictly preserved (later pixel still wins).  idle_o is high only
// with both banks empty and no
// burst in flight; mp_busy_o marks the drain bank occupying the NR1
// port.  err_o is a sticky flag set on any mp_rsp_i.err.

module g6lc_apu_rop_wc
  import g6lc_apu_mp_pkg::*;
#(
    parameter bit              Enable    = 1'b0,
    parameter int unsigned     MaxBurst  = 8        // beats/burst (<=15 for beats[3:0])
) (
    input  logic               clk_i,
    input  logic               rst_ni,

    // upstream pixel_store write port (8-byte aligned beat address)
    input  logic               pix_valid_i,
    output logic               pix_ready_o,
    input  logic [63:0]        pix_addr_i,
    input  logic [63:0]        pix_wdata_i,
    input  logic [7:0]         pix_wstrb_i,
    input  logic               pix_dom_i,

    // explicit batch / barrier flush + idle observability
    input  logic               flush_i,
    input  logic               park_en_i,  // permit early payload refill, never early NR1 issue
    output logic               idle_o,
    // CS-2b: high while an NR1 burst occupies the downstream port
    // (drain bank D_ISSUE streaming beats or D_WAIT_B awaiting the B
    // response) — distinct from idle_o, which also covers
    // buffered-not-yet-draining beats that leave the port free for a
    // disjoint read.
    output logic               mp_busy_o,

    // downstream NR1 apu_mp port (toward g6lc_apu_apmem)
    output logic               mp_req_valid_o,
    input  logic               mp_req_ready_i,
    output apu_mp_req_t        mp_req_o,
    input  logic               mp_rsp_valid_i,
    input  apu_mp_rsp_t        mp_rsp_i,
    output logic               err_o,

    // W1.5 perf counters
    output logic [31:0]        perf_pix_in_o,
    output logic [31:0]        perf_beats_out_o,
    output logic [31:0]        perf_bursts_out_o
);

  // ------------------------------------------------------------------
  // Enable=0: empty generate, all outputs tied to zero, inputs sunk.
  // ------------------------------------------------------------------
  if (!Enable) begin : gen_off
    always_comb begin
      pix_ready_o      = 1'b0;
      idle_o           = 1'b0;
      mp_busy_o        = 1'b0;
      mp_req_valid_o   = 1'b0;
      mp_req_o         = '0;
      err_o            = 1'b0;
      perf_pix_in_o    = 32'd0;
      perf_beats_out_o = 32'd0;
      perf_bursts_out_o= 32'd0;
    end
  end else begin : gen_on

  // ==================================================================
  // CS-2d ping-pong double buffer: the collect bank (c_*) accepts
  // upstream pixels every cycle; on an explicit flush or a collect
  // miss it hands the completed run to the drain bank (d_*), which
  // streams the NR1 burst independently.  The upstream never stalls
  // while a burst drains — it only stalls when BOTH banks are occupied
  // (collect non-empty + undrainable miss + drain busy).  Write order
  // is preserved: the drain storage may be refilled with park_en_i from
  // the first B-wait cycle of the previous burst, but the new run only
  // issues on the NR1 port after that B response landed, so same-address
  // overwrites still resolve later-write-wins in program order.
  // ==================================================================
  localparam int D_IDLE   = 0;
  localparam int D_ISSUE  = 1;
  localparam int D_WAIT_B = 2;
  localparam int D_PARK_B = 3;

  int unsigned        d_st_q;

  // collect bank: up to MaxBurst consecutive 8-byte beats
  logic [63:0]        c_base_q;
  logic               c_dom_q;
  logic [7:0]         c_strb_q [0:MaxBurst-1];
  logic [63:0]        c_data_q [0:MaxBurst-1];
  int unsigned        c_cnt_q;        // buffered beats (0..MaxBurst)

  // drain bank: burst being streamed / awaiting its B response
  logic [63:0]        d_base_q;
  logic               d_dom_q;
  logic [7:0]         d_strb_q [0:MaxBurst-1];
  logic [63:0]        d_data_q [0:MaxBurst-1];
  int unsigned        d_cnt_q;        // burst beats (constant in flight)
  int unsigned        d_idx_q;        // beat currently on the NR1 port
  // Payload storage is free after the last accepted beat. The NR1 port
  // remains owned by that burst until B, even with a successor parked.
  wire last_accept = (d_st_q == D_ISSUE) && mp_req_ready_i &&
                     (d_idx_q == d_cnt_q - 1);

  logic               err_q;
  logic [31:0]        perf_pix_in_q, perf_beats_out_q, perf_bursts_out_q;

  // ==================================================================
  // combinational collect decode (read of the collect bank + live
  // pixel inputs)
  // ==================================================================
  // S-CD (A136) + H-PT3: Registered 3-bit intra-64B-line beat cursors
  // (c_tail_idx_q, c_next_idx_q, c_line_end_q) eliminate BOTH 64-bit adders
  // (`c_base_q + (c_cnt_q<<3) - 8`) on the pixel-accept cone!
  logic [2:0] c_tail_idx_q, c_next_idx_q;
  logic       c_line_end_q;
  logic       c_same_tail, c_append, c_can_take;
  logic       c_empty, d_idle, d_available, c_flush_handoff;

  function automatic logic [63:0] merge8(input logic [63:0] old_d,
                                         input logic [63:0] new_d,
                                         input logic [7:0]  strb);
    logic [63:0] r;
    for (int b = 0; b < 8; b++)
      r[b*8 +: 8] = strb[b] ? new_d[b*8 +: 8] : old_d[b*8 +: 8];
    return r;
  endfunction

  // Chunked 16-bit cache-line match (H-PT3: avoids 58-bit monolithic ==).
  wire line_match_w = (pix_addr_i[21:6]  == c_base_q[21:6])  &
                      (pix_addr_i[37:22] == c_base_q[37:22]) &
                      (pix_addr_i[53:38] == c_base_q[53:38]) &
                      (pix_addr_i[63:54] == c_base_q[63:54]) &
                      (pix_addr_i[2:0]   == c_base_q[2:0])   &
                      (pix_dom_i         == c_dom_q);

  always_comb begin
    c_empty     = (c_cnt_q == 0);
    d_idle      = (d_st_q == D_IDLE);
    // Do not feed downstream ready into the upstream acceptance path.
    d_available = d_idle || (d_st_q == D_WAIT_B && (park_en_i || mp_rsp_valid_i));
    c_same_tail = ~c_empty & line_match_w & (pix_addr_i[5:3] == c_tail_idx_q);
    c_append    = ~c_empty & (c_cnt_q < MaxBurst) & ~c_line_end_q &
                  line_match_w & (pix_addr_i[5:3] == c_next_idx_q);
    c_can_take  = c_same_tail | c_append;
    c_flush_handoff = ~c_empty & d_available & flush_i;
  end

  // bank handoff this edge: collect -> drain.  Fires on flush (level,
  // held by barrier states until idle_o) or on a collect miss while the
  // drain slot is free — in the miss case the incoming pixel is accepted
  // into a fresh collect bank the SAME cycle (zero stall cycles).
  logic c_handoff;
  // Occupancy must not depend on flush/ready: the parent uses idle_o
  // to resolve cache snoops before deciding whether to flush.
  assign idle_o = (c_cnt_q == 0) && (d_st_q == D_IDLE);
  assign mp_busy_o = (d_st_q != D_IDLE);
  always_comb begin
    c_handoff = !c_empty && d_available &&
                (flush_i || (pix_valid_i && !c_can_take));
    // accept into the collect bank: always when empty (seed), always on
    // a merge/append, and on a miss whenever the drain slot is free
    // (handoff+seed).  Stall only on a miss while the drain bank is busy.
    // c_flush_handoff forces ready low so a flush never loses a pixel.
    pix_ready_o = !c_flush_handoff &&
                  (c_empty || c_can_take || (d_available && !flush_i));
  end

  // ==================================================================
  // downstream NR1 request: beats = drain-bank count, we=1, addr = base
  // (constant — apmem captures it once and auto-increments); wdata/wstrb
  // stream the buffered beat at d_idx_q.
  // ==================================================================
  always_comb begin
    mp_req_valid_o   = (d_st_q == D_ISSUE);
    mp_req_o.beats   = 4'(d_cnt_q);
    mp_req_o.dom     = d_dom_q;
    mp_req_o.we      = 1'b1;
    mp_req_o.addr    = d_base_q;
    mp_req_o.wdata   = d_data_q[d_idx_q];
    mp_req_o.wstrb   = d_strb_q[d_idx_q];
  end

  // ==================================================================
  // response / error / counter outputs
  // ==================================================================
  always_comb begin
    err_o            = err_q;
    perf_pix_in_o    = perf_pix_in_q;
    perf_beats_out_o = perf_beats_out_q;
    perf_bursts_out_o= perf_bursts_out_q;
  end

  // ==================================================================
  // main sequential: collect/merge, bank handoff, drain issue/wait,
  // error latch, counters
  // ==================================================================
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      d_st_q           <= D_IDLE;
      c_base_q         <= '0;
      c_dom_q          <= 1'b0;
      c_cnt_q          <= 0;
      c_tail_idx_q     <= 3'd0;
      c_next_idx_q     <= 3'd0;
      c_line_end_q     <= 1'b0;
      d_base_q         <= '0;
      d_dom_q          <= 1'b0;
      d_cnt_q          <= 0;
      d_idx_q          <= 0;
      for (int b = 0; b < MaxBurst; b++) begin
        c_data_q[b]    <= '0;
        c_strb_q[b]    <= '0;
        d_data_q[b]    <= '0;
        d_strb_q[b]    <= '0;
      end
      err_q            <= 1'b0;
      perf_pix_in_q    <= 32'd0;
      perf_beats_out_q <= 32'd0;
      perf_bursts_out_q<= 32'd0;
    end else begin
      // sticky downstream error (any B-beat fault on the NR1 port)
      if (mp_rsp_valid_i && mp_rsp_i.err) err_q <= 1'b1;
      if (pix_valid_i && pix_ready_o)
        perf_pix_in_q <= perf_pix_in_q + 32'd1;

      // ---- drain bank: handoff fill, burst issue, B-response wait ----
      if (d_st_q == D_ISSUE && mp_req_ready_i)
        perf_beats_out_q <= perf_beats_out_q + 32'd1;
      if (c_handoff) begin
        d_base_q <= c_base_q;
        d_dom_q  <= c_dom_q;
        d_cnt_q  <= c_cnt_q;
        for (int b = 0; b < MaxBurst; b++) begin
          d_data_q[b] <= c_data_q[b];
          d_strb_q[b] <= c_strb_q[b];
        end
        d_idx_q <= 0;
        d_st_q <= (d_idle || (d_st_q == D_WAIT_B && mp_rsp_valid_i)) ? D_ISSUE : D_PARK_B;
        perf_bursts_out_q <= perf_bursts_out_q + 32'd1;
      end else begin
        unique case (d_st_q)
          D_ISSUE: if (mp_req_ready_i) begin
            if (last_accept) d_st_q <= D_WAIT_B;
            else d_idx_q <= d_idx_q + 1;
          end
          D_WAIT_B: if (mp_rsp_valid_i) begin
            d_cnt_q <= 0;
            d_st_q <= D_IDLE;
          end
          D_PARK_B: if (mp_rsp_valid_i) d_st_q <= D_ISSUE;
          default: d_st_q <= D_IDLE;
        endcase
      end

      // ---- collect bank: handoff restart, or normal accept ----
      if (c_handoff) begin
        c_cnt_q <= 0;
        if (pix_valid_i && pix_ready_o) begin
          c_base_q     <= pix_addr_i;
          c_dom_q      <= pix_dom_i;
          c_tail_idx_q <= pix_addr_i[5:3];
          c_next_idx_q <= pix_addr_i[5:3] + 3'd1;
          c_line_end_q <= (pix_addr_i[5:3] == 3'd7);
          c_data_q[0]  <= pix_wdata_i;
          c_strb_q[0]  <= pix_wstrb_i;
          c_cnt_q      <= 1;
        end
      end else if (pix_valid_i && pix_ready_o) begin
        if (c_empty) begin
          c_base_q     <= pix_addr_i;
          c_dom_q      <= pix_dom_i;
          c_tail_idx_q <= pix_addr_i[5:3];
          c_next_idx_q <= pix_addr_i[5:3] + 3'd1;
          c_line_end_q <= (pix_addr_i[5:3] == 3'd7);
          c_data_q[0]  <= pix_wdata_i;
          c_strb_q[0]  <= pix_wstrb_i;
          c_cnt_q      <= 1;
        end else if (c_same_tail) begin
          c_data_q[c_cnt_q-1] <= merge8(c_data_q[c_cnt_q-1],
                                        pix_wdata_i, pix_wstrb_i);
          c_strb_q[c_cnt_q-1] <= c_strb_q[c_cnt_q-1] | pix_wstrb_i;
        end else if (c_append) begin
          c_data_q[c_cnt_q] <= pix_wdata_i;
          c_strb_q[c_cnt_q] <= pix_wstrb_i;
          c_tail_idx_q      <= c_next_idx_q;
          c_next_idx_q      <= c_next_idx_q + 3'd1;
          c_line_end_q      <= (c_next_idx_q == 3'd7);
          c_cnt_q           <= c_cnt_q + 1;
        end
      end
    end
  end

  // pragma translate_off
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      (d_st_q == D_PARK_B) |-> mp_busy_o && !idle_o && !mp_req_valid_o && !c_handoff);
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      (d_st_q == D_PARK_B && !mp_rsp_valid_i) |=> d_st_q == D_PARK_B && $stable(mp_req_o));
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      (d_st_q == D_PARK_B && mp_rsp_valid_i) |=> mp_req_valid_o && $stable(mp_req_o));
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      (mp_req_valid_o && !mp_req_ready_i) |=> mp_req_valid_o && $stable(mp_req_o));
  // pragma translate_on

  end : gen_on
endmodule : g6lc_apu_rop_wc
