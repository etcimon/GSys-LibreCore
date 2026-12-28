// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Modified by: Etienne Cimon (multi-channel drain-during-flush: committed
//   AXI beats buffered in the skid now drain to their bound slice instead
//   of being wiped, so a flush can no longer strand Storamic quiescence).
//
// Seam-3/3b multi-channel memory crossbar: MemChannels independent
// g6lc_apu_apmem slices behind address-interleaved AXI channels.
//
//   - MemChannels <= 1: zero-overhead pass-through to ONE g6lc_apu_apmem
//     (bit- and cycle-identical to the legacy single-slice design).
//   - MemChannels == 2: TWO slices (ch0/ch1) doubling aggregate
//     bandwidth 8 -> 16 B/clk; ==4: FOUR slices -> 32 B/clk and a
//     4x AXI id budget.  Only channel 0 owns the carve tc_sram (record
//     + vertex windows) and the vertex cache; channels 1.. are
//     instantiated with SramEn=0 / VtxCacheEntries=0.
//
// Channel select (per requester port, combinational on the request):
//   carve window (dom=1 aperture offsets inside the record/vertex
//   carve windows) -> channel 0 ALWAYS — the carve decode below is
//   identical to the slices' isrec/isvtx so the pick always agrees
//   with slice classification, and only ch0 has the SRAM;
//   dom=0 guest-absolute -> channel 0;
//   dom=1 aperture -> addr[6] (2ch) / addr[7:6] (4ch) 64-byte line
//   interleave, matching the 8-beat = 64 B ClearBurstBeats /
//   rop_wc bursts so a burst never crosses channels.
//
// Per-port ordering (RAW/WAW + multi-beat burst safety): while a port
// has open transactions (p_inf_q > 0) it stays bound to the channel it
// started on (p_ch_q): non-carve requests keep streaming onto the
// bound channel — preserving MemOutstPerPort pipelining with zero
// stalls — while a carve-window request arriving while bound to ch1
// stalls req_ready until the port drains, then lands on ch0.  A port's
// responses can therefore never interleave out of order: at most one
// channel carries a port's transactions at any time, the channel
// preserves per-port order itself, and a channel switch happens only
// after the previous group fully drained.  This is strictly stronger
// than stall-on-switch: same ordering guarantee, no drain bubbles.
//
// Open-transaction accounting per port: +1 per accepted header (single
// or burst first beat), +0 per write-burst beat accept (p_bln_q counts
// the remaining beats), -1 per last-flagged rsp.  flush_i clears the
// accounting — apmem drops selected-but-unissued work under flush and
// committed work drains before the flush releases, so the count
// restarts clean.
//
// Review checklist: strict always_ff/always_comb split, async
// active-low reset only, no latches, Enable=0 elaborates a
// constant-zero netlist, MemChannels<=1 adds zero cells.
module g6lc_apu_apmem_cluster
  import g6lc_apu_bus_pkg::*;
  import g6lc_apu_mp_pkg::*;
#(
  parameter bit          Enable = 1'b0,
  parameter int unsigned N      = APU_MP_N,
  parameter int unsigned VtxCacheEntries = 0,
  parameter bit          SlotsEn = 1'b0,
  parameter int unsigned MemOutstPerPort = 1,
  // Seam-3/3b: 1 = single apmem slice (legacy), 2/4 = address-
  // interleaved multi-channel.  Legal range {1,2,4} is enforced by
  // apu_cfg_legal.
  parameter int unsigned MemChannels = 1
) (
  input  logic                    clk_i,
  input  logic                    rst_ni,
  input  logic                    testmode_i,
  input  logic                    flush_i,
  input  logic [N-1:0]            req_valid_i,
  output logic [N-1:0]            req_ready_o,
  input  apu_mp_req_t [N-1:0]     req_i,
  output logic [N-1:0]            rsp_valid_o,
  output apu_mp_rsp_t [N-1:0]     rsp_o,
  input  logic [63:0]             guest_base_i,
  input  logic [63:0]             guest_bytes_i,
  input  logic [63:0]             ap_base_i,
  input  logic [63:0]             ap_bytes_i,
  // R3 record store carve window (aperture dom=1 offsets) — passed to
  // channel 0 only; channel 1 never sees carve traffic.
  input  logic [63:0]             rec_base_i,
  input  logic                    rec_en_i,
  input  logic [63:0]             vtx_base_i,
  input  logic                    vtx_en_i,
  output apu_dma_axi_req_t        axi_req_o [MemChannels-1:0],
  input  apu_dma_axi_resp_t       axi_rsp_i [MemChannels-1:0],
  output logic                    outstanding_o,
  output logic [31:0]             fault_cnt_o,
  output logic                    idle_o
);
  if (!Enable) begin : gen_off
    assign req_ready_o   = '0;
    assign rsp_valid_o   = '0;
    assign rsp_o         = '0;
    assign outstanding_o = 1'b0;
    assign fault_cnt_o   = '0;
    assign idle_o        = 1'b1;
    for (genvar c = 0; c < MemChannels; c++) begin : g_off_axi
      assign axi_req_o[c] = '0;
    end
    logic [MemChannels-1:0] rsp_unused;
    for (genvar c = 0; c < MemChannels; c++) begin : g_off_rsp
      assign rsp_unused[c] = (|axi_rsp_i[c]);
    end
    logic unused;
    assign unused = clk_i | rst_ni | testmode_i | flush_i |
                    (|req_valid_i) | (|req_i) |
                    (|guest_base_i) | (|guest_bytes_i) |
                    (|ap_base_i) | (|ap_bytes_i) |
                    (|rec_base_i) | rec_en_i |
                    (|vtx_base_i) | vtx_en_i | (|rsp_unused);
  end else if (MemChannels <= 1) begin : gen_single
    // zero-overhead pass-through: one slice owns the whole mp bus.
    g6lc_apu_apmem #(.Enable(1'b1), .N(N),
                     .VtxCacheEntries(VtxCacheEntries),
                     .SlotsEn(SlotsEn),
                     .MemOutstPerPort(MemOutstPerPort),
                     .SramEn(1'b1)) i_apmem (
      .clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(testmode_i),
      .flush_i(flush_i),
      .req_valid_i(req_valid_i), .req_ready_o(req_ready_o),
      .req_i(req_i),
      .rsp_valid_o(rsp_valid_o), .rsp_o(rsp_o),
      .guest_base_i(guest_base_i), .guest_bytes_i(guest_bytes_i),
      .ap_base_i(ap_base_i), .ap_bytes_i(ap_bytes_i),
      .rec_base_i(rec_base_i), .rec_en_i(rec_en_i),
      .vtx_base_i(vtx_base_i), .vtx_en_i(vtx_en_i),
      .axi_req_o(axi_req_o[0]), .axi_rsp_i(axi_rsp_i[0]),
      .outstanding_o(outstanding_o), .fault_cnt_o(fault_cnt_o),
      .idle_o(idle_o));
  end else begin : gen_multi
    // ---- MemChannels independent slices -------------------------------
    // ch0 owns the carve tc_sram (record + vertex windows) and the
    // vertex cache; channels 1..MemChannels-1 are SRAM-free
    // (SramEn=0, VtxCacheEntries=0, rec/vtx windows disabled) — the
    // cluster guarantees no carve-window request ever reaches them.
    // MemChannels==2 interleaves on addr[6]; ==4 on addr[7:6] — both
    // keep every 64 B (8-beat) burst inside one channel.
    localparam int unsigned CHW = $clog2(MemChannels);
    logic [N-1:0]        ch_req_v [MemChannels];
    logic [N-1:0]        ch_rdy   [MemChannels];
    logic [N-1:0]        ch_rsp_v [MemChannels];
    apu_mp_rsp_t [N-1:0] ch_rsp   [MemChannels];
    logic [MemChannels-1:0] ch_out, ch_idle;
    logic         [31:0] ch_fault [MemChannels];

    // Per-port 2-deep full-rate elastic skid.  The 1-deep shadow forced
    // req_ready_o low for a cycle after every slice accept (0.5 beat/clk
    // on back-to-back pipelined reads and NR1 write bursts); the 2-deep
    // skid streams them at 1.0 beat/clk.  sk_cnt_q[p] is the occupancy
    // {0,1,2} driving a REGISTERED req_ready_o (zero combinational path
    // from slice ch_rdy back to the requester — clean timing, no
    // UNOPTFLAT); sk_rd_q[p]/sk_wr_q[p] are the 1-bit head/tail pointers
    // into sk_mem_q[slot][p].  req_head[p] is the combinational head — a
    // 2:1 mux of two REGISTERED packed requests selected by registered
    // sk_rd_q[p], i.e. a settled FIFO output, never the live req_i[p]
    // port (the same unpacked-port settle hazard the 1-deep shadow
    // worked around).  Every channel decision below decodes req_head[p].
    logic [1:0]              sk_cnt_q [N-1:0];
    logic                    sk_rd_q  [N-1:0];
    logic                    sk_wr_q  [N-1:0];
    apu_mp_req_t [N-1:0]     sk_mem_q [2];
    apu_mp_req_t [N-1:0]     req_head;
    logic [N-1:0]            sk_pend;

    // skid head + pending-work view for every port.  req_head[p] is the
    // combinational head — a 2:1 mux of two REGISTERED packed requests
    // selected by registered sk_rd_q[p] (a settled FIFO output, never
    // the live req_i[p] port).  Driven in always_comb (not per-element
    // assign) so the unpacked array is unambiguously a variable.
    always_comb begin
      for (int p = 0; p < N; p++) begin
        req_head[p] = sk_rd_q[p] ? sk_mem_q[1][p] : sk_mem_q[0][p];
        // a buffered-but-unforwarded skid beat is pending work, so the
        // cluster is not idle (idle_o) until every skid drains.  Note
        // idle_o is NOT what holds drain_q — the drain lock waits on the
        // per-slice &ch_idle only, so skid remnants are discarded on the
        // final slice-idle edge rather than extending the drain.
        sk_pend[p]  = (sk_cnt_q[p] != 2'd0);
      end
    end

    // ---- post-flush drain lock (declared before g_ch: the slices see
    // `draining`, not raw flush_i) --------------------------------------
    // flush_i drops selected-but-unissued requests, but a write burst
    // whose AW is already on the wire is irrevocable — its remaining W
    // beats must still reach a slice or Storamic quiescence is stranded.
    // `draining` therefore stays high from flush_i until EVERY slice
    // reports idle: the slices keep their flush semantics (drop fresh
    // headers, accept only committed bw_acc/cbw_acc payload) while the
    // skid forwards buffered beats to the bound ready channel.  Only on
    // the final all-idle edge are unissued skid remnants discarded.
    // Trade-off vs. the old instant skid wipe: flush now waits for the
    // committed beats to drain instead of dropping them, in exchange for
    // never losing an accepted AXI beat.  There is NO latency bound on
    // this drain — under arbitrary AXI backpressure the slices can hold
    // `draining` (and thus flush_i into every slice) high for an
    // unbounded number of cycles until the committed work retires.
    logic drain_q;
    wire   draining = flush_i | drain_q;

    for (genvar c = 0; c < MemChannels; c++) begin : g_ch
      g6lc_apu_apmem #(.Enable(1'b1), .N(N),
                       .VtxCacheEntries((c == 0) ? VtxCacheEntries : 0),
                       .SlotsEn(SlotsEn),
                       .MemOutstPerPort(MemOutstPerPort),
                       .SramEn((c == 0) ? 1'b1 : 1'b0)) i_ch (
        .clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(testmode_i),
        .flush_i(draining),
        .req_valid_i(ch_req_v[c]), .req_ready_o(ch_rdy[c]), .req_i(req_head),
        .rsp_valid_o(ch_rsp_v[c]), .rsp_o(ch_rsp[c]),
        .guest_base_i(guest_base_i), .guest_bytes_i(guest_bytes_i),
        .ap_base_i(ap_base_i), .ap_bytes_i(ap_bytes_i),
        .rec_base_i(rec_base_i), .rec_en_i((c == 0) ? rec_en_i : 1'b0),
        .vtx_base_i(vtx_base_i), .vtx_en_i((c == 0) ? vtx_en_i : 1'b0),
        .axi_req_o(axi_req_o[c]), .axi_rsp_i(axi_rsp_i[c]),
        .outstanding_o(ch_out[c]), .fault_cnt_o(ch_fault[c]),
        .idle_o(ch_idle[c]));
    end

    assign outstanding_o = |ch_out;
    assign idle_o        = (&ch_idle) && ~(|sk_pend);
    // H-RL6: 2-bit dibit carry-pipelined fault_cnt_o (every adder <= 4 bits -> <= 5.50 FO4!)
    // Generate-guarded channel fault taps: ch_fault is [MemChannels] deep, so index
    // only the live channels and tie the rest off (avoids SELRANGE when MemChannels<4).
    wire [31:0] ch_f [4];
    for (genvar gc = 0; gc < 4; gc++) begin : g_chf
      if (gc < MemChannels) begin : g_chf_on
        assign ch_f[gc] = ch_fault[gc];
      end else begin : g_chf_off
        assign ch_f[gc] = 32'h0;
      end
    end
    logic [2:0] f_ab_q [16], f_cd_q [16];
    logic [3:0] f_m_q  [16];
    for (genvar gd = 0; gd < 16; gd++) begin : g_fcnt_dib
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) f_ab_q[gd] <= '0;
        else         f_ab_q[gd] <= {1'b0, ch_f[0][2*gd +: 2]} + {1'b0, ch_f[1][2*gd +: 2]};
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) f_cd_q[gd] <= '0;
        else         f_cd_q[gd] <= {1'b0, ch_f[2][2*gd +: 2]} + {1'b0, ch_f[3][2*gd +: 2]};
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) f_m_q[gd] <= '0;
        else         f_m_q[gd] <= {1'b0, f_ab_q[gd]} + {1'b0, f_cd_q[gd]};
      end
    end
    // 15-stage diagonal 2-bit ripple across the 16 dibits (<= 5.5 FO4 per stage!)
    logic [3:0]  f_p_q [1:15][0:15];
    logic [31:0] fcnt_out_q;
    for (genvar gs = 1; gs <= 15; gs++) begin : g_frip
      for (genvar gd = 0; gd < 16; gd++) begin : g_col
        wire [3:0] prev_w = (gs == 1) ? f_m_q[gd] : f_p_q[gs-1][gd];
        wire [1:0] cin_w  = (gs == 1) ? f_m_q[0][3:2] : f_p_q[gs-1][gs-1][3:2];
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) f_p_q[gs][gd] <= '0;
          else if (gd == gs) f_p_q[gs][gd] <= prev_w + {2'b0, cin_w};
          else               f_p_q[gs][gd] <= prev_w;
        end
      end
    end
    for (genvar gd = 0; gd < 16; gd++) begin : g_fout
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) fcnt_out_q[2*gd +: 2] <= '0;
        else         fcnt_out_q[2*gd +: 2] <= f_p_q[15][gd][1:0];
      end
    end
    assign fault_cnt_o = fcnt_out_q;

    // drain_q/draining are declared before g_ch (the slices' flush_i).
    // Hold until every SLICE is idle (&ch_idle), deliberately excluding
    // the skid: skid beats with unissued work are discarded on the final
    // idle edge rather than extending the drain.
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) drain_q <= 1'b0;
      else         drain_q <= flush_i | (drain_q & ~(&ch_idle));
    end

    // ---- per-port channel binding + forwarding ----------------------
    // Open-transaction accounting per port.  p_inf_q counts accepted
    // transactions not yet last-responded on the bound channel; p_bln_q
    // counts the remaining beat-accepts of an open write burst; p_ch_q
    // is the bound channel (re-latched whenever a group starts).
    localparam int unsigned RQ_TOT = $bits(apu_mp_req_t);   // 142
    // open txns per port can reach 2*MemOutstPerPort: the slice's
    // MemOutstPerPort-deep accept queue (rq_cnt, popped on AR/AW issue)
    // PLUS MemOutstPerPort issued-awaiting-response (rd_inf/wr_inf).
    // reads and writes never overlap in flight (q_ar_pend/q_wr_pend
    // guards), so 2*MOP is the bound — 3 bits would wrap at 8 for MOP=4.
    localparam int unsigned INF_W  = $clog2(2*MemOutstPerPort + 1);
    localparam logic [63:0] VTX_BYTES_L =
        g6lc_apu_pkg::APU_VTX_ENTRY_BYTES * 64'(VtxCacheEntries);

    for (genvar p = 0; p < N; p++) begin : g_port
      // Packed slice of the skid HEAD element (req_head[p]): all
      // channel decode below reads the settled registered head, never
      // the live unpacked req_i[p] port — see the skid comment above.
      // Layout (MSB->LSB): beats[3:0],dom,we,addr[63:0],wdata[63:0],wstrb[7:0].
      logic [RQ_TOT-1:0] rq_v;
      // head element + pending flag are driven by the gen_multi-level
      // always_comb above (req_head[p] / sk_pend[p]); rq_v is the packed
      // decode slice of the settled registered head.
      assign rq_v        = req_head[p];
      localparam int unsigned RQ_BEATS = RQ_TOT-1;    // 141 -> [141:138]
      localparam int unsigned RQ_DOM   = RQ_TOT-5;    // 137
      localparam int unsigned RQ_WE    = RQ_TOT-6;    // 136
      localparam int unsigned RQ_ADDR  = RQ_TOT-7;    // 135 -> [135:72]

      logic [INF_W-1:0] p_inf_q;
      logic [15:0]      p_bln_oh_q; // one-hot remaining beats: [0] = 0 left!
      logic [CHW-1:0]   p_ch_q;
      logic             p_rsplst;

      wire [3:0]  p_beats = rq_v[RQ_BEATS -: 4];
      wire        p_dom   = rq_v[RQ_DOM];
      wire        p_we    = rq_v[RQ_WE];
      wire [63:0] p_addr  = rq_v[RQ_ADDR -: 64];

      // carve-window decode — identical to the slices' isrec/isvtx so
      // the channel pick always agrees with slice classification.
      wire [31:0] p_roff = p_addr[31:0] - rec_base_i[31:0];
      wire [31:0] p_voff = p_addr[31:0] - vtx_base_i[31:0];
      wire        p_isrec = rec_en_i && p_dom &&
          (p_addr[63:32] == rec_base_i[63:32]) &&
          (p_addr[31:0] >= rec_base_i[31:0]) &&
          (p_roff < 32'(g6lc_apu_pkg::APU_REC_CARVE_BYTES));
      wire        p_isvtx = vtx_en_i && (VtxCacheEntries != 0) && p_dom &&
          (p_addr[63:32] == vtx_base_i[63:32]) &&
          (p_addr[31:0] >= vtx_base_i[31:0]) &&
          (p_voff < VTX_BYTES_L[31:0]);
      wire        p_carve = p_isrec | p_isvtx;

      // desired channel for a fresh group: carve + guest-absolute ->
      // ch0; aperture (dom=1, non-carve) -> 64B-line interleave on the
      // CHW low line bits (addr[6] for 2ch, addr[7:6] for 4ch).
      wire [CHW-1:0] p_chdes = p_carve ? '0 :
          (p_dom ? p_addr[6 +: CHW] : '0);

      wire        p_idle  = (p_inf_q == '0);
      // a carve request may only continue on ch0; bound to a non-zero
      // channel it must wait for the port to drain, then re-select
      // (chdes==0 for carve).
      wire        p_can   = p_idle | (!p_carve | (p_ch_q == '0));
      // effective channel this cycle: fresh group -> chdes; bound ->
      // sticky p_ch for non-carve, forced 0 for carve (can==0 covers
      // the non-ch0 carve stall, so p_eff is don't-care there).
      wire [CHW-1:0] p_eff = p_idle ? p_chdes : (p_carve ? '0 : p_ch_q);

      // drain override: while draining every skid head is forwarded to
      // the port's last-bound channel (ordering vs the still-draining
      // committed work).  The bound slice — itself in flush — accepts
      // only committed bw_acc/cbw_acc payload, so a fresh header pushed
      // during the drain cannot be committed there; it is NOT re-selected
      // to another channel — it sits in the skid until the all-idle edge
      // discards it (sk_rdy also refuses new pushes unless the bound
      // slice can take the beat).  A carve request is never mis-routed
      // because a non-ch0 bound slice cannot accept it under flush.
      wire        p_can_d = draining | p_can;
      wire [CHW-1:0] p_eff_d = draining ? p_ch_q : p_eff;

      // forwarding: only the effective channel sees the skid head, and
      // only while the port may proceed on it.  sk_cnt_q!=0 is the
      // registered valid that corresponds to req_head[p]'s payload —
      // the pair is held stable until the slice pops it on p_acc, so the
      // slice sees a consistent valid+payload.
      for (genvar c = 0; c < MemChannels; c++) begin : g_fwd
        assign ch_req_v[c][p] = (sk_cnt_q[p] != 2'd0) & p_can_d & (p_eff_d == CHW'(c));
      end
      // aggregated response: <=1 channel carries port p at a time, so
      // at most one rsp source asserts per cycle; the mux picks it.
      always_comb begin
        rsp_valid_o[p] = 1'b0;
        rsp_o[p]       = '0;
        p_rsplst       = 1'b0;
        for (int c = MemChannels-1; c >= 0; c--) begin
          if (ch_rsp_v[c][p]) begin
            rsp_valid_o[p] = 1'b1;
            rsp_o[p]       = ch_rsp[c][p];
            p_rsplst       = ch_rsp[c][p].last;
          end
        end
      end

      // ---- open-transaction accounting -------------------------------
      // p_acc is the cluster-level handshake — the cycle the selected
      // slice actually accepts the forwarded skid head, which is exactly
      // (sk_cnt_q!=0) & can_d & ch_rdy[p_eff_d].  It pops the head slot
      // and drives the transaction counters.  Computed as an unrolled OR
      // over constant channel indices: a variable-indexed ch_rdy[p_eff_d]
      // unpacked read does not settle reliably under Verilator (same
      // class as the req_i/enq hazards) and intermittently drops a pop,
      // leaving a phantom skid element that re-issues as a new burst.
      // Only c==p_eff_d can assert ch_req_v, so |p_cacc == the old net.
      wire [MemChannels-1:0] p_cacc;
      for (genvar c = 0; c < MemChannels; c++) begin : g_pacc
        assign p_cacc[c] = ch_req_v[c][p] & ch_rdy[c][p];
      end
      wire        p_acc    = (|p_cacc);
      // req_ready_o advertises skid capacity, not the slice accept:
      // the requester may push its offer into the 2-deep skid whenever
      // fewer than 2 beats are buffered; the slice pops the head
      // independently on p_acc.  sk_cnt_q is registered, so this is a
      // clean registered-ready handshake with no combinational path
      // back from ch_rdy — the requester streams back-to-back beats at
      // the full 1.0 beat/clk cadence the slices sustain.
      // skid-full view shared by the output ready and the push
      // condition: a single comb source off the registered sk_cnt_q so
      // enq never traverses the req_ready_o output port (an output
      // logic bit driven by continuous assign does not reliably feed
      // back into this port's own sequential logic).  Normal operation
      // keeps sk_rdy purely registered (sk_cnt_q<2) — no combinational
      // path from any slice's ch_rdy back to the requester.
      // While draining, sk_rdy instead requires the skid EMPTY and the
      // bound slice (p_ch_q) ready via tail_ready — a committed beat is
      // never pushed into a skid that cannot drain it before the
      // all-idle edge (which would discard it).  Unrolled OR over
      // constant channel indices: no variable unpacked index into ch_rdy.
      wire [MemChannels-1:0] tail_ready;
      for (genvar c = 0; c < MemChannels; c++) begin : g_tail_ready
        assign tail_ready[c] = (p_ch_q == CHW'(c)) && ch_rdy[c][p];
      end
      wire        sk_rdy  = draining ? ((sk_cnt_q[p] == 2'd0) && (|tail_ready))
                                     : (sk_cnt_q[p] < 2'd2);
      assign req_ready_o[p] = sk_rdy;
      wire        p_wb     = p_we & (p_beats >= 4'd2);  // write burst
      wire        p_newtx  = p_acc & (!p_wb |  p_bln_oh_q[0]);
      wire        p_beat   = p_acc &  p_wb & ~p_bln_oh_q[0];

      // 2-deep skid push/pop.  enq captures the requester offer into the
      // tail slot sk_wr_q[p]; deq (p_acc) pops the head slot sk_rd_q[p]
      // to the selected slice.  Simultaneous enq+deq only occurs at
      // cnt==1 — a full skid blocks enq (req_ready_o==0) and an empty
      // skid blocks deq (sk_cnt_q==0 -> p_acc==0) — so the write and
      // read slots never collide, and sk_cnt_q nets to the same value.
      // req_i is held by the requester until req_ready_o re-asserts, so
      // the captured payload is always the complete offered beat; a
      // just-pushed beat sits stable in sk_mem_q until it becomes head.
      // The push condition is evaluated inline in the always_ff below
      // (req_valid_i && skid-not-full) rather than through a module-level
      // `wire enq =` net: a net-declaration feeding this port's own
      // sequential next-state is mis-scheduled and drops the first beat.
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          sk_cnt_q[p] <= 2'd0;
          sk_rd_q[p]  <= 1'b0;
          sk_wr_q[p]  <= 1'b0;
        end else if (draining && (&ch_idle)) begin
          // Drain complete: every slice is idle, so any skid beat still
          // buffered was never committed — discard it (rd/wr reset
          // together so the empty invariant rd==wr holds).  While
          // draining with slices still busy the skid keeps its usual
          // push/pop and forwards committed beats; it is NOT wiped here.
          sk_cnt_q[p] <= 2'd0;
          sk_rd_q[p]  <= 1'b0;
          sk_wr_q[p]  <= 1'b0;
        end else begin
          if (req_valid_i[p] && sk_rdy) begin
            if (sk_wr_q[p] == 1'b0) sk_mem_q[0][p] <= req_i[p];
            else                    sk_mem_q[1][p] <= req_i[p];
            sk_wr_q[p] <= ~sk_wr_q[p];
          end
          if (p_acc) sk_rd_q[p] <= ~sk_rd_q[p];
          sk_cnt_q[p] <= sk_cnt_q[p] + {1'b0, (req_valid_i[p] && sk_rdy)} - {1'b0, p_acc};
        end
      end

      // H-PT1 + H-PT2: 16-bit one-hot shift register p_bln_oh_q eliminates
      // 4-bit subtractor & ==0/==1 comparators (closes apmem_cluster <= 7.50 FO4!)
      wire [INF_W-1:0] p_inf_p1_w  = p_inf_q + 1'b1;
      wire [INF_W-1:0] p_inf_m1_w  = p_inf_q - 1'b1;
      logic [15:0]     p_bln_init_oh;
      always_comb begin
        unique case (p_beats)
          4'd0, 4'd1: p_bln_init_oh = 16'h0001;
          4'd2:       p_bln_init_oh = 16'h0002;
          4'd3:       p_bln_init_oh = 16'h0004;
          4'd4:       p_bln_init_oh = 16'h0008;
          4'd5:       p_bln_init_oh = 16'h0010;
          4'd6:       p_bln_init_oh = 16'h0020;
          4'd7:       p_bln_init_oh = 16'h0040;
          4'd8:       p_bln_init_oh = 16'h0080;
          4'd9:       p_bln_init_oh = 16'h0100;
          4'd10:      p_bln_init_oh = 16'h0200;
          4'd11:      p_bln_init_oh = 16'h0400;
          4'd12:      p_bln_init_oh = 16'h0800;
          4'd13:      p_bln_init_oh = 16'h1000;
          4'd14:      p_bln_init_oh = 16'h2000;
          default:    p_bln_init_oh = 16'h4000;
        endcase
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni)       p_inf_q <= '0;
        else if (draining) p_inf_q <= '0;
        else if (p_newtx ^ (p_rsplst & (|p_inf_q)))
          p_inf_q <= p_newtx ? p_inf_p1_w : p_inf_m1_w;
      end
      for (genvar gbo = 0; gbo < 16; gbo++) begin : g_bln_oh
        wire nxt_sh = (gbo == 15) ? 1'b0 : p_bln_oh_q[gbo + 1];
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni)                       p_bln_oh_q[gbo] <= (gbo == 0);
          else if (draining || p_rsplst)     p_bln_oh_q[gbo] <= (gbo == 0);
          else if (p_acc && p_wb && p_bln_oh_q[0]) p_bln_oh_q[gbo] <= p_bln_init_oh[gbo];
          else if (p_beat)                         p_bln_oh_q[gbo] <= nxt_sh;
        end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni)               p_ch_q <= '0;
        else if (p_acc && p_idle && !draining) p_ch_q <= p_eff_d;
      end

    end
  end
endmodule
