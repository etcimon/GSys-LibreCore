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
// Collect rules (S_COLLECT, one upstream pixel_store beat per accept):
//   * empty buffer            -> seed slot 0 (base_addr, dom, data, strb)
//   * same tail beat + same dom-> per-byte merge into buf[tail] (disjoint
//                                lanes union; overlapping lanes the later
//                                pixel wins), cnt unchanged
//   * next beat + same dom + cnt<MaxBurst + same 64B line
//                              -> append slot cnt, cnt++
//   * anything else / flush_i  -> stall pix_ready_o and drain the buffer as
//                                one NR1 burst (S_ISSUE streams beats on the
//                                req_ready per-beat strobe, S_WAIT_B waits
//                                the single B-beat rsp), then re-collect.
//
// Downstream it emits apu_mp_req_t bursts: beats = buffered count,
// we = 1, addr = burst base (captured once — apmem auto-increments),
// wdata/wstrb streamed per beat through the req_valid/req_ready handshake.
// idle_o is high only with an empty buffer and no burst in flight.
// err_o is a sticky flag set on any mp_rsp_i.err.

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
    output logic               idle_o,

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
      mp_req_valid_o   = 1'b0;
      mp_req_o         = '0;
      err_o            = 1'b0;
      perf_pix_in_o    = 32'd0;
      perf_beats_out_o = 32'd0;
      perf_bursts_out_o= 32'd0;
    end
  end else begin : gen_on

  // ==================================================================
  // FSM: S_COLLECT gathers/merges pixels; S_ISSUE streams the burst;
  // S_WAIT_B waits the single response beat.
  // ==================================================================
  localparam int S_COLLECT = 0;
  localparam int S_ISSUE   = 1;
  localparam int S_WAIT_B  = 2;

  int unsigned        state_q;

  // coalescing buffer: up to MaxBurst consecutive 8-byte beats
  logic [63:0]        base_addr_q;
  logic               dom_q;
  logic [7:0]         buf_strb_q [0:MaxBurst-1];
  logic [63:0]        buf_data_q [0:MaxBurst-1];
  int unsigned        cnt_q;          // buffered beats (0..MaxBurst)
  int unsigned        issue_idx_q;    // beat currently on the NR1 port

  logic               err_q;
  logic [31:0]        perf_pix_in_q, perf_beats_out_q, perf_bursts_out_q;

  // ==================================================================
  // combinational collect decode (read of buffer + live pixel inputs)
  // ==================================================================
  logic [63:0]        tail_addr_c, next_addr_c;
  logic               same_tail_c, append_c, can_take_c;

  // per-byte merge: for each enabled lane the incoming byte wins; the
  // lane keeps its old value where the incoming strobe is clear.  This one
  // function covers both the disjoint-lane union (merge) and the
  // overlapping-lane overwrite (overdraw -> later pixel wins).
  function automatic logic [63:0] merge8(input logic [63:0] old_d,
                                          input logic [63:0] new_d,
                                          input logic [7:0]  strb);
    logic [63:0] r;
    for (int b = 0; b < 8; b++)
      r[b*8 +: 8] = strb[b] ? new_d[b*8 +: 8] : old_d[b*8 +: 8];
    return r;
  endfunction

  always_comb begin
    // tail = last buffered beat, next = where a new beat would append
    tail_addr_c = base_addr_q + (64'(cnt_q) << 3) - 64'd8;
    next_addr_c = base_addr_q + (64'(cnt_q) << 3);

    same_tail_c = (cnt_q != 0) && (pix_addr_i == tail_addr_c) &&
                  (pix_dom_i == dom_q);
    // append needs: a following beat, room, same domain, and staying inside
    // the burst's 64-byte cache line (keeps every NR1 burst 64B-contained
    // and AXI-4K-safe).
    append_c    = (cnt_q != 0) && (cnt_q < MaxBurst) &&
                  (pix_addr_i == next_addr_c) && (pix_dom_i == dom_q) &&
                  (pix_addr_i[63:6] == base_addr_q[63:6]);
    can_take_c  = same_tail_c || append_c;
  end

  // pix_ready_o: accept into an empty buffer, a same-beat merge/overdraw,
  // or an in-line append.  A discontinuity / full buffer / foreign domain
  // is not ready -> the caller stalls while we drain.
  always_comb begin
    pix_ready_o = (state_q == S_COLLECT) &&
                  ((cnt_q == 0) || can_take_c);
    idle_o      = (state_q == S_COLLECT) && (cnt_q == 0);
  end

  // drain request: explicit flush, or an incoming pixel that cannot be
  // merged/ appended while the buffer holds beats.
  logic drain_now;
  always_comb begin
    drain_now = (state_q == S_COLLECT) && (cnt_q != 0) &&
                (flush_i || (pix_valid_i && !can_take_c));
  end

  // ==================================================================
  // downstream NR1 request: beats = buffered count, we=1, addr = base
  // (constant — apmem captures it once and auto-increments); wdata/wstrb
  // stream the buffered beat at issue_idx_q.
  // ==================================================================
  always_comb begin
    mp_req_valid_o   = (state_q == S_ISSUE);
    mp_req_o.beats   = 4'(cnt_q);
    mp_req_o.dom     = dom_q;
    mp_req_o.we      = 1'b1;
    mp_req_o.addr    = base_addr_q;
    mp_req_o.wdata   = buf_data_q[issue_idx_q];
    mp_req_o.wstrb   = buf_strb_q[issue_idx_q];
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
  // main sequential: collect/merge, issue, wait, error latch, counters
  // ==================================================================
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q          <= S_COLLECT;
      base_addr_q      <= '0;
      dom_q            <= 1'b0;
      cnt_q            <= 0;
      issue_idx_q      <= 0;
      for (int b = 0; b < MaxBurst; b++) begin
        buf_data_q[b]  <= '0;
        buf_strb_q[b]  <= '0;
      end
      err_q            <= 1'b0;
      perf_pix_in_q    <= 32'd0;
      perf_beats_out_q <= 32'd0;
      perf_bursts_out_q<= 32'd0;
    end else begin
      // sticky downstream error (any B-beat fault on the NR1 port)
      if (mp_rsp_valid_i && mp_rsp_i.err) err_q <= 1'b1;

      case (state_q)
        S_COLLECT: begin
          if (drain_now) begin
            // start draining the buffered run as one NR1 burst
            issue_idx_q       <= 0;
            perf_bursts_out_q <= perf_bursts_out_q + 32'd1;
            state_q           <= S_ISSUE;
          end else if (pix_valid_i && pix_ready_o) begin
            perf_pix_in_q <= perf_pix_in_q + 32'd1;
            if (cnt_q == 0) begin
              // seed the burst
              base_addr_q      <= pix_addr_i;
              dom_q            <= pix_dom_i;
              buf_data_q[0]    <= pix_wdata_i;
              buf_strb_q[0]    <= pix_wstrb_i;
              cnt_q            <= 1;
            end else if (same_tail_c) begin
              // same-beat merge / overdraw: later pixel wins per byte lane
              buf_data_q[cnt_q-1] <= merge8(buf_data_q[cnt_q-1],
                                            pix_wdata_i, pix_wstrb_i);
              buf_strb_q[cnt_q-1] <= buf_strb_q[cnt_q-1] | pix_wstrb_i;
            end else if (append_c) begin
              // consecutive-beat append
              buf_data_q[cnt_q] <= pix_wdata_i;
              buf_strb_q[cnt_q] <= pix_wstrb_i;
              cnt_q             <= cnt_q + 1;
            end
          end
        end

        S_ISSUE: begin
          // stream beats on the per-beat req_ready accept strobe
          if (mp_req_valid_o && mp_req_ready_i) begin
            perf_beats_out_q <= perf_beats_out_q + 32'd1;
            if (issue_idx_q == (cnt_q - 1)) begin
              state_q <= S_WAIT_B;         // last beat accepted
            end else begin
              issue_idx_q <= issue_idx_q + 1;
            end
          end
        end

        S_WAIT_B: begin
          if (mp_rsp_valid_i) begin
            cnt_q   <= 0;                    // buffer fully drained
            state_q <= S_COLLECT;
          end
        end

        default: state_q <= S_COLLECT;
      endcase
    end
  end

  end : gen_on
endmodule : g6lc_apu_rop_wc
