// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Modified by: Etienne Cimon (AXI protocol repair: a sampled AR/AW/W
//   offer is irrevocable even with no READY — ar_hold_q/wr_hold_q/
//   offered_q pin the offered payload until accepted, so flush can only
//   drop work that never reached the wire; pooled ids reserve on OFFER).
// APU memory-port adapter (§6c Settled bullet 2 of
// architecture/uncore/apu-vulkan-engine.md): N fixed-priority `apu_mp`
// word requesters over ONE AXI4 master.  One outstanding transaction;
// every accepted request produces exactly one rsp_valid pulse (writes
// included, after the B beat).  dom=0 addresses are absolute guest
// byte addresses bounds-checked against the guest window; dom=1 are
// aperture-relative offsets checked against the aperture window and
// rebased.  Requests may be 4-byte aligned (wstrb/wdata pre-positioned
// by the requester); the AXI beat is issued at `phys & ~7` and the
// response carries the full 64-bit beat.  `addr[1:0] != 0`, an
// out-of-window address, or an AXI resp != OKAY answer with err=1 and
// zero data, count the fault, and issue no usable beat (classification
// faults issue none at all).
//
// `flush_i` (engine reset, §6c bullet 5): a selected-but-unissued
// request is dropped without a response, but only while no AXI beat has
// been sampled onto the wire — a presented AR/AW/W offer is irrevocable
// even when READY stays low, so it is held stable and runs to
// completion (B/R) with its response still delivered.  `outstanding_o`
// marks an accepted request not yet answered; `idle_o` is high only
// with no request and no transaction in flight.
//
// Priority: port index 0 is highest (pub > vq > ctl > pump > sh with
// the g6lc_apu_mp_pkg localparams).
//
// Timing impact: classification and grant are combinational on
// req_valid_i (one priority-encoded mux, two window compares); the AXI
// channels are registered-state driven, no new long path.  Single
// outstanding keeps the FSM small; the 5:1 request mux is the widest
// cone.  The held AR owner adds a PW-bit register and selection on the
// grant path.  Recheck grant, ID eligibility and flush-to-valid/ready
// timing.
// Review checklist: always_ff/always_comb split, async active-low
// reset only, no latches, no initial outside translate_off, Enable=0
// produces a constant-zero netlist.
module g6lc_apu_apmem
  import g6lc_apu_bus_pkg::*;
  import g6lc_apu_mp_pkg::*;
#(
  parameter bit          Enable = 0,
  parameter int unsigned N      = APU_MP_N,
  // TP5 vertex reuse: post-transform cache record slots served from a
  // second on-chip window (isvtx_w) parallel to the R3 record carve.
  // 0 = no vertex-cache SRAM (bit-identical to pre-TP5).
  parameter int unsigned VtxCacheEntries = 0,
  // NR1 (§14): one transaction slot per mp port instead of the single
  // global FSM.  Default 0 keeps the original one-outstanding path
  // bit-identical; 1 gives every port an independent slot so DRAM
  // latency overlaps across engines.  gen_slots implements the §14.1
  // burst protocol (req.beats / rsp.last) on AXI and tc_sram carve hits;
  // gen_single (!SlotsEn) remains single-beat and ignores req.beats.
  parameter bit          SlotsEn       = 1'b0,
  // CS-7: per-port multi-outstanding for single-beat non-carve AXI
  // requests.  1 = legacy one-outstanding-per-port (bit- and
  // cycle-identical); 2/4 pipeline up to that many same-id AXI
  // transactions per port.  Only meaningful with SlotsEn=1.
  parameter int unsigned MemOutstPerPort = 1,
  // Seam-3: carve tc_sram (record + vertex windows) enable.  The
  // dual-channel cluster routes every carve-window request to channel 0
  // and instantiates channel 1 with SramEn=0, so the second slice needs
  // no SRAM at all.  Default 1 = unchanged (carve decode + tc_sram).
  parameter bit          SramEn        = 1'b1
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
  // R3 record store: aperture (dom=1) byte offset of the rasteriser's
  // record/clip carve + its valid strobe.  While rec_en_i is high,
  // dom=1 requests inside [rec_base_i, rec_base_i + APU_REC_CARVE_BYTES)
  // are served from the on-chip tc_sram banks instead of the AXI master.
  // Driven from the rasteriser scratch base once S_ALLOC_W latches it;
  // tied off (rec_en_i=0) until that plumbing lands.
  input  logic [63:0]             rec_base_i,
  input  logic                    rec_en_i,
  // TP5 vertex reuse: aperture (dom=1) byte offset of the vertex-cache
  // window + valid strobe, parallel to rec_base_i/rec_en_i.  While
  // vtx_en_i is high, dom=1 requests inside
  // [vtx_base_i, vtx_base_i + VtxCacheEntries*21*8) are served from the
  // vertex-cache tc_sram banks.  Tied off (vtx_en_i=0) until the
  // rasteriser allocates the region; 0 entries = window never matches.
  input  logic [63:0]             vtx_base_i,
  input  logic                    vtx_en_i,
  output apu_dma_axi_req_t        axi_req_o,
  input  apu_dma_axi_resp_t       axi_rsp_i,
  output logic                    outstanding_o,
  output logic [31:0]             fault_cnt_o,
  output logic                    idle_o
);
  if (!Enable) begin : gen_off
    assign req_ready_o    = '0;
    assign rsp_valid_o    = '0;
    assign rsp_o          = '0;
    assign axi_req_o      = '0;
    assign outstanding_o  = 1'b0;
    assign fault_cnt_o    = '0;
    assign idle_o         = 1'b1;
    logic unused;
    assign unused = clk_i | rst_ni | testmode_i | flush_i |
                    (|req_valid_i) | (|req_i) | (|axi_rsp_i) |
                    (|guest_base_i) | (|guest_bytes_i) |
                    (|ap_base_i) | (|ap_bytes_i) |
                    (|rec_base_i) | rec_en_i |
                    (|vtx_base_i) | vtx_en_i;
  end
  if (Enable && !SlotsEn) begin : gen_single
    typedef enum logic [3:0] {
      StIdle,    // grant + classify
      StResp,    // classification fault: err response, no AXI
      StWrIssue, // AW + W together, independent acceptance
      StWrB,     // wait B
      StRdIssue, // AR
      StRdR,     // wait R
      StDone,    // response pulse
      // R3 record store fast-path (no AXI): write commits in one cycle,
      // read issues then captures the tc_sram data beat the next cycle.
      StSramWr,  // tc_sram write (we=1), commits this edge -> StDone
      StSramRd,  // tc_sram read issue (we=0) -> StSramCap
      StSramCap  // capture sram rdata -> StDone
    } state_e;
    state_e state_q;

    // fixed priority: lowest index wins
    logic [$clog2(N)-1:0] sel;
    logic                 sel_v;
    always_comb begin
      sel   = '0;
      sel_v = 1'b0;
      for (int unsigned i = N; i > 0; i--) begin
        if (req_valid_i[i-1]) begin
          sel   = $clog2(N)'(i-1);
          sel_v = 1'b1;
        end
      end
    end

    apu_mp_req_t sel_req;
    assign sel_req = req_i[sel];

    // classification (BalanceMux: compute ap_base_i + addr per port in parallel
    // with priority select so the 64b adder does not serialize after req_i[sel]!)
    wire [63:0] port_phys_w [N];
    for (genvar gi = 0; gi < N; gi++) begin : g_sng_phys
      apu_mp_req_t ri;
      assign ri = req_i[gi];
      assign port_phys_w[gi] = ri.dom ? (ap_base_i + ri.addr) : ri.addr;
    end
    logic [63:0] sel_phys;
    logic        sel_in, sel_align;
    assign sel_align = sel_req.addr[1:0] == 2'b00;
    assign sel_phys  = port_phys_w[sel];
    always_comb begin
      if (sel_req.dom) begin
        sel_in = sel_req.addr < ap_bytes_i;
      end else begin
        sel_in = (sel_req.addr >= guest_base_i) &&
                 (sel_req.addr - guest_base_i < guest_bytes_i);
      end
    end

    // R3 record store: dom=1 aperture requests inside the record/clip
    // carve window are served from the on-chip tc_sram banks below
    // instead of the AXI master.  The window base arrives on rec_base_i
    // (the rasteriser's dynamic scratch-carve base); rec_en_i gates it
    // until the carve is allocated.  The window is a strict subset of
    // the aperture window, so sel_in already covers it; the requester
    // still sees one rsp_valid pulse per accepted request.
    // H-RL3 single shared subtract per carve window (32-bit aperture offsets!)
    logic        isrec_w;
    logic [12:0] rec_idx_d;
    wire  [31:0] rec_off_w = sel_req.addr[31:0] - rec_base_i[31:0];
    assign isrec_w = SramEn && rec_en_i && sel_req.dom &&
                     (sel_req.addr[63:32] == rec_base_i[63:32]) &&
                     (sel_req.addr[31:0] >= rec_base_i[31:0]) &&
                     (rec_off_w < 32'(g6lc_apu_pkg::APU_REC_CARVE_BYTES));
    assign rec_idx_d = rec_off_w[15:3];

    localparam int unsigned VTX_ENTRY_W  = g6lc_apu_pkg::APU_VTX_ENTRY_WORDS;
    localparam int unsigned VTX_WORDS    = VtxCacheEntries * VTX_ENTRY_W;
    localparam logic [63:0] VTX_BYTES    = g6lc_apu_pkg::APU_VTX_ENTRY_BYTES *
                                           64'(VtxCacheEntries);
    // two 4096-word banks = 8192 words max -> VtxCacheEntries <= 390
    localparam int unsigned VTX_BANKS    = (VTX_WORDS + 4095) / 4096;
    logic        isvtx_w;
    logic [12:0] vtx_idx_d;
    wire  [31:0] vtx_off_w = sel_req.addr[31:0] - vtx_base_i[31:0];
    assign isvtx_w = SramEn && vtx_en_i && (VtxCacheEntries != 0) &&
                     sel_req.dom &&
                     (sel_req.addr[63:32] == vtx_base_i[63:32]) &&
                     (sel_req.addr[31:0] >= vtx_base_i[31:0]) &&
                     (vtx_off_w < VTX_BYTES[31:0]);
    assign vtx_idx_d = vtx_off_w[15:3];

    logic        accept;
    assign accept = state_q == StIdle && sel_v && !flush_i;

    // latched request + issue progress
    logic [$clog2(N)-1:0] port_q;
    logic [63:0]          phys_q;
    logic [63:0]          wdata_q;
    logic [7:0]           wstrb_q;
    logic [12:0]          rec_idx_q;   // R3: sram word index (8192 x 64b)
    // TP5: vertex-cache sram word index + which store the in-flight
    // SRAM op targets (0 = record carve, 1 = vertex cache)
    logic [12:0]          vtx_idx_q;
    logic                 vtx_q;
    logic                 aw_done_q, w_done_q, ar_done_q;
    logic [63:0]          rdata_q;
    logic                 err_q;
    logic                 out_q;
    logic [31:0]          fault_q;

    assign outstanding_o = out_q;
    assign idle_o        = state_q == StIdle && !out_q;
    assign fault_cnt_o   = fault_q;

    // req_ready_o: only the granted port, only while Idle and not flushing
    always_comb begin
      req_ready_o = '0;
      if (accept) req_ready_o[sel] = 1'b1;
    end

    // response pulse: one cycle, only to the granted port
    always_comb begin
      rsp_valid_o = '0;
      rsp_o       = '{default: '0};
      if (state_q == StResp || state_q == StDone) begin
        rsp_valid_o[port_q]   = 1'b1;
        rsp_o[port_q].rdata   = err_q ? 64'h0 : rdata_q;
        rsp_o[port_q].err     = err_q;
        rsp_o[port_q].last    = 1'b1;   // single-beat stream is complete
      end
    end

    // A sampled AXI offer is irrevocable even with no READY: offered_q
    // latches the first presented beat so flush_i can drop only work
    // that never reached the wire (issue_ok stays high once offered).
    logic offered_q;
    wire  issue_ok = !flush_i | offered_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) offered_q <= 1'b0;
      else         offered_q <= issue_ok & (state_q == StWrIssue |
                                           state_q == StRdIssue);
    end

    // AXI channel drivers
    always_comb begin
      axi_req_o = '0;
      if (state_q == StWrIssue && issue_ok) begin
        if (!aw_done_q) begin
          axi_req_o.aw_valid = 1'b1;
          axi_req_o.aw.id    = '0;
          axi_req_o.aw.addr  = phys_q & ~64'h7;
          axi_req_o.aw.len   = 8'd0;
          axi_req_o.aw.size  = 3'd3;
          axi_req_o.aw.burst = axi_pkg::BURST_INCR;
        end
        if (!w_done_q) begin
          axi_req_o.w_valid = 1'b1;
          axi_req_o.w.data  = wdata_q;
          axi_req_o.w.strb  = wstrb_q;
          axi_req_o.w.last  = 1'b1;
        end
      end
      if (state_q == StWrB) axi_req_o.b_ready = 1'b1;
      if (state_q == StRdIssue && !ar_done_q && issue_ok) begin
        axi_req_o.ar_valid = 1'b1;
        axi_req_o.ar.id    = '0;
        axi_req_o.ar.addr  = phys_q & ~64'h7;
        axi_req_o.ar.len   = 8'd0;
        axi_req_o.ar.size  = 3'd3;
        axi_req_o.ar.burst = axi_pkg::BURST_INCR;
      end
      if (state_q == StRdR) axi_req_o.r_ready = 1'b1;
    end

    // R3 record store: tc_sram control (declared before the FSM that
    // reads sram_rdata; instances + assigns follow the always_ff).
    logic        sram_req, sram_we;
    logic [11:0] sram_addr;
    logic [63:0] sram_wdata;
    logic [7:0]  sram_be;
    logic [63:0] sram_rdata;
    logic [63:0] sram_rdata_b [1:0];
    // TP5 vertex-cache store (parallel tc_sram array, same StSram* path)
    logic [11:0] vsram_addr;
    logic [63:0] vsram_rdata;
    logic [63:0] vtx_rdata_b [1:0];

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q   <= StIdle;
        port_q    <= '0;
        phys_q    <= '0;
        wdata_q   <= '0;
        wstrb_q   <= '0;
        rec_idx_q <= '0;
        vtx_idx_q <= '0;
        vtx_q     <= 1'b0;
        aw_done_q <= 1'b0;
        w_done_q  <= 1'b0;
        ar_done_q <= 1'b0;
        rdata_q   <= '0;
        err_q     <= 1'b0;
        out_q     <= 1'b0;
        fault_q   <= '0;
      end else begin
        unique case (state_q)
          StIdle: begin
            if (accept) begin
              port_q    <= sel;
              phys_q    <= sel_phys;
              wdata_q   <= sel_req.wdata;
              wstrb_q   <= sel_req.wstrb;
              rec_idx_q <= rec_idx_d;
              vtx_idx_q <= vtx_idx_d;
              vtx_q     <= isvtx_w;
              aw_done_q <= 1'b0;
              w_done_q  <= 1'b0;
              ar_done_q <= 1'b0;
              rdata_q   <= '0;
              err_q     <= 1'b0;
              out_q     <= 1'b1;
              if (!sel_align || !sel_in) begin
                err_q   <= 1'b1;
                fault_q <= fault_q + 32'd1;
                state_q <= StResp;
              end else if (isrec_w || isvtx_w) begin
                // R3/TP5: record + vertex carve -> on-chip tc_sram,
                // no AXI beats; vtx_q picks which store the beat hits
                state_q <= sel_req.we ? StSramWr : StSramRd;
              end else if (sel_req.we) begin
                state_q <= StWrIssue;
              end else begin
                state_q <= StRdIssue;
              end
            end
          end
          StResp: begin
            // err pulse emitted; request consumed
            state_q <= StIdle;
            out_q   <= 1'b0;
          end
          StWrIssue: begin
            // early drop only while the write never reached the wire
            // (!issue_ok == flush with nothing offered yet); once an
            // AW/W offer was sampled it is irrevocable and completes.
            if (!issue_ok) begin
              state_q <= StIdle;
              out_q   <= 1'b0;
            end else begin
              if (axi_rsp_i.aw_ready && !aw_done_q) aw_done_q <= 1'b1;
              if (axi_rsp_i.w_ready  && !w_done_q)  w_done_q  <= 1'b1;
              if ((aw_done_q || axi_rsp_i.aw_ready) &&
                  (w_done_q  || axi_rsp_i.w_ready))
                state_q <= StWrB;
            end
          end
          StWrB: begin
            if (axi_rsp_i.b_valid) begin
              if (axi_rsp_i.b.resp != axi_pkg::RESP_OKAY) begin
                err_q   <= 1'b1;
                fault_q <= fault_q + 32'd1;
              end
              state_q <= StDone;
            end
          end
          StRdIssue: begin
            // same irrevocable-offer rule as StWrIssue: drop only while
            // the AR was never offered (!issue_ok); a sampled offer is
            // held until accepted and the read completes normally.
            if (!issue_ok) begin
              state_q <= StIdle;
              out_q   <= 1'b0;
            end else begin
              if (axi_rsp_i.ar_ready) begin
                ar_done_q <= 1'b1;
                state_q   <= StRdR;
              end
            end
          end
          StRdR: begin
            if (axi_rsp_i.r_valid) begin
              rdata_q <= axi_rsp_i.r.data;
              if (axi_rsp_i.r.resp != axi_pkg::RESP_OKAY ||
                  !axi_rsp_i.r.last) begin
                err_q   <= 1'b1;
                fault_q <= fault_q + 32'd1;
              end
              state_q <= StDone;
            end
          end
          StDone: begin
            state_q <= StIdle;
            out_q   <= 1'b0;
          end
          // ---- R3 record store: tc_sram fast-path, no AXI ----------
          StSramWr: begin
            // write committed at the edge ending this state; the beat
            // is resident before the StDone response pulse, preserving
            // the producer->consumer ordering the AXI path implied.
            state_q <= StDone;
          end
          StSramRd: begin
            // read issued last cycle; rdata_o is valid now (Latency=1)
            state_q <= StSramCap;
          end
          StSramCap: begin
            // TP5: vtx_q selects the vertex-cache store's read data;
            // record carve and vertex cache share the StSram* timing
            rdata_q <= vtx_q ? vsram_rdata : sram_rdata;
            state_q <= StDone;
          end
          default: state_q <= StIdle;
        endcase
      end
    end

    // ---- R3 record store: 64 KiB carve as two 4096x64b tc_sram banks.
    // rec_idx_q[12] selects the bank (keeps each array inside the
    // depth<=4096 envelope); rec_idx_q[11:0] is the word address.  A
    // record access is one 8-byte beat; a 4-byte record word rides the
    // request's wstrb/wdata exactly as it did on the AXI beat.
    // TP5: the vertex-cache store is a parallel tc_sram array reached
    // through the same StSram* timing; vtx_q picks which array a beat
    // targets and which index/addr it uses.  sram_req/we/wdata/be are
    // shared; each bank's req_i is qualified by the store select.
    assign sram_req   = (state_q == StSramWr) || (state_q == StSramRd);
    assign sram_we    = (state_q == StSramWr);
    assign sram_addr  = rec_idx_q[11:0];
    assign sram_wdata = wdata_q;
    assign sram_be    = wstrb_q;
    assign sram_rdata = rec_idx_q[12] ? sram_rdata_b[1] : sram_rdata_b[0];
    // ---- TP5 vertex cache: VTX_BANKS x 4096x64b tc_sram banks covering
    // the VTX_WORDS-word window ([vtx_base_i, +VTX_BYTES)).  Bank = the
    // 4096-word block of vtx_idx_q (bit 12); word = vtx_idx_q[11:0].
    // VtxCacheEntries==0 -> VTX_BANKS==0 -> no cells, isvtx_w never
    // matches, bit-identical to pre-TP5.  SramEn==0 (Seam-3 channel 1)
    // removes every carve bank — the cluster guarantees no carve-window
    // request ever reaches this slice.
    assign vsram_addr = vtx_idx_q[11:0];
    assign vsram_rdata = (VTX_BANKS <= 1) ? vtx_rdata_b[0]
                         : (vtx_idx_q[12] ? vtx_rdata_b[1]
                                          : vtx_rdata_b[0]);
    if (SramEn) begin : g_sram_on
      for (genvar b = 0; b < 2; b++) begin : g_recstore
        tc_sram #(.NumWords(4096), .DataWidth(64), .NumPorts(1),
                  .SimInit("none")) i_recstore (
          .clk_i, .rst_ni,
          .req_i(sram_req && !vtx_q && (rec_idx_q[12] == 1'(b))),
          .we_i(sram_we), .addr_i(sram_addr),
          .wdata_i(sram_wdata), .be_i(sram_be),
          .rdata_o(sram_rdata_b[b]));
      end
      for (genvar b = 0; b < 2; b++) begin : g_vtxstore
        if (b < VTX_BANKS) begin : g_vtxbank
          tc_sram #(.NumWords(4096), .DataWidth(64), .NumPorts(1),
                    .SimInit("none")) i_vtxstore (
            .clk_i, .rst_ni,
            .req_i(sram_req && vtx_q && (vtx_idx_q[12] == 1'(b))),
            .we_i(sram_we), .addr_i(vsram_addr),
            .wdata_i(sram_wdata), .be_i(sram_be),
            .rdata_o(vtx_rdata_b[b]));
        end else begin : g_vtxbank_off
          assign vtx_rdata_b[b] = 64'h0;
        end
      end
    end else begin : g_sram_off
      for (genvar b = 0; b < 2; b++) begin : g_sram_off_b
        assign sram_rdata_b[b] = 64'h0;
        assign vtx_rdata_b[b]  = 64'h0;
      end
    end

    logic unused;
    assign unused = testmode_i;

    `ifndef SYNTHESIS
    // TP5: the vertex store is two 4096-word banks = 8192 words, so
    // VtxCacheEntries*APU_VTX_ENTRY_WORDS must fit — fail loudly at
    // time-0 rather than let an oversized window alias onto low words.
    initial begin
      if (VtxCacheEntries * g6lc_apu_pkg::APU_VTX_ENTRY_WORDS > 8192)
        $fatal(1, "APU APMEM: VtxCacheEntries=%0d exceeds the 8192-word vertex store (max %0d)",
               VtxCacheEntries, 8192 / g6lc_apu_pkg::APU_VTX_ENTRY_WORDS);
    end
    // Protocol assertions: one outstanding, rsp only for the port in
    // flight, single-cycle pulse.
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      state_q == StResp |=> !rsp_valid_o[port_q])
      else $fatal(1, "APU APMEM: rsp pulse wider than one cycle");
    `endif
  end

  // ================= NR1: per-port transaction slots ==================
  // specs/architecture/performance-area-scalability.md §14.  Every mp
  // port owns an independent single-beat FSM; ports accept, issue and
  // retire concurrently so DRAM latency overlaps across engines.  AXI
  // ID = port index (the xfer legs must move off IDs 0/1 before this is
  // enabled on the joined master — tracked at integration).  Writes
  // serialise AW+W issue: the W channel carries no ID, so only the
  // lowest-index issuing slot drives AW/W at once, preserving AW->W
  // order; reads pipeline ARs and B/R demultiplex by ID.  §14.1 bursts
  // (apu_mp_req_t.beats / rsp.last) are implemented here: AXI read
  // bursts stream N inline rsps, AXI write bursts stream per-beat
  // wdata through the write lock, and tc_sram carve hits burst directly
  // (S_CBR/S_CBW/S_CBD).  Carve (record/vertex tc_sram) hits never
  // reach AXI and share the SRAM port through sram_own_q.
  if (Enable && SlotsEn) begin : gen_slots
    localparam int unsigned VTX_ENTRY_W = g6lc_apu_pkg::APU_VTX_ENTRY_WORDS;
    localparam int unsigned VTX_WORDS   = VtxCacheEntries * VTX_ENTRY_W;
    localparam logic [63:0] VTX_BYTES   = g6lc_apu_pkg::APU_VTX_ENTRY_BYTES *
                                           64'(VtxCacheEntries);
    localparam int unsigned VTX_BANKS   = (VTX_WORDS + 4095) / 4096;
    // Wave-32 Seam B2: internal port-index width must represent 0..N
    // (N+1 values incl. OWN_NONE).  PW==4 for N<=15 keeps every legacy
    // 4'(p) comparison bit-identical; N in 16..31 widens to PW==5 so the
    // slot can address all ports.  AXI IDs stay 4-bit: for N<=15 the id
    // is the port index itself; for N>15 a 16-entry pool maps each
    // port's outstanding read/write stream onto a shared 4-bit id.
    localparam int unsigned PW         = $clog2(N + 1);
    localparam bit          UseIdPool  = (N > 15);
    localparam logic [PW-1:0] OWN_NONE = PW'(N);

    // CS-7 multi-outstanding: packed single-beat queue entry.  Layout
    // (MSB->LSB): we, phys[63:0], wdata[63:0], wstrb[7:0] = 137 bits,
    // matching the apu_mp_req_t field order used by rq_v.
    localparam int unsigned QE_TOT   = 137;
    localparam int unsigned QE_WE    = QE_TOT - 1;    // 136
    localparam int unsigned QE_PHYS  = QE_TOT - 65;   //  72 -> [135:72]
    localparam int unsigned QE_WDATA = QE_TOT - 129;  //   8 -> [ 71: 8]
    localparam int unsigned QE_WSTRB = 0;             // [  7: 0]

    localparam logic [4:0] S_IDLE  = 5'd0,  S_CLS   = 5'd1,
                          S_WR_ISS = 5'd2,  S_WR_B  = 5'd3,
                          S_RD_ISS = 5'd4,  S_RD_R  = 5'd5,
                          S_DONE   = 5'd6,  S_SWR   = 5'd7,
                          S_SRD    = 5'd8,  S_SCP   = 5'd9,
                          // §14.1 bursts.  S_B_R captures an AXI read burst,
                          // emitting one rsp_valid per R beat.  S_BW_AW issues
                          // a write burst's AW (len=N-1); S_BW_W streams the
                          // captured beats onto W (one req_ready accept per
                          // beat, one rsp after B).  S_CBR/S_CBW are the carve
                          // (tc_sram) burst paths; S_CBD releases the SRAM
                          // owner after a carve read burst with no extra rsp.
                          S_B_R    = 5'd10, S_BW_AW  = 5'd11,
                          S_BW_W   = 5'd12, S_CBR   = 5'd13,
                          S_CBW    = 5'd14, S_CBD   = 5'd15;

    // ---- per-slot state + registered request fields ------------------
    logic [4:0]  st_q    [N];
    logic        st_idle_q [N], st_wriss_q [N], st_bwa_q [N], st_bww_q [N];
    logic [63:0] phys_q  [N];
    logic [63:0] wdata_q [N];
    logic [7:0]  wstrb_q [N];
    logic [12:0] roff13_q [N], voff13_q [N];
    logic [3:0]  nb_q    [N];   // total beats (1 = single, N = burst)
    logic [3:0]  bc_q    [N];   // beat index within the burst
    logic        vtxf_q  [N];
    logic        aw_d_q  [N];
    logic        w_d_q   [N];
    logic [63:0] rdata_q [N];
    logic        err_q   [N];
    // write-burst per-slot beat skid + counters (S_BW_AW/S_BW_W)
    logic        bw_v_q  [N];   // skid valid: a captured beat awaits W
    logic [63:0] bw_d_q  [N];   // skid wdata
    logic [7:0]  bw_s_q  [N];   // skid wstrb
    logic [3:0]  bw_i_q  [N];   // skid beat index (for w.last)
    logic [3:0]  bw_n_q  [N];   // beats captured from the requester
    logic [3:0]  bw_m_q  [N];   // beats already sent on AXI W
    // Wave-31 Seam B1: second skid stage (tail) behind the bw_* head so
    // S_BW_W streams AXI W at a full 1 beat/clk — a simultaneous
    // pop+push keeps the head fed every cycle and the tail absorbs
    // w_ready/requester bubbles.  bw_*_q stays the W-facing head; only
    // S_BW_W reads bw2_*_q (S_CBW keeps its own unconditional head drain).
    logic        bw2_v_q [N];   // tail skid valid
    logic [63:0] bw2_d_q [N];   // tail skid wdata
    logic [7:0]  bw2_s_q [N];   // tail skid wstrb
    logic [3:0]  bw2_i_q [N];   // tail skid beat index

    // ---- CS-7 multi-outstanding per-port single-beat path ------------
    // Active only when MemOutstPerPort > 1 (dead logic at 1).  Single-
    // beat non-carve AXI requests are captured into a per-port
    // MemOutstPerPort-deep shift queue (rq_ent_q[p][0] = head) and issued
    // as same-id AXI transactions; rd_inf_q/wr_inf_q count the issued-
    // but-unanswered transactions.  Bursts and carve traffic keep the
    // legacy FSM once the port has fully drained.
    localparam int unsigned QD = MemOutstPerPort;
    localparam int          QDM1 = int'(QD) - 1;   // signed shift bound
    logic [QE_TOT-1:0] rq_ent_q [N][QD];  // shift FIFO, element 0 = head
    logic [2:0]  rq_cnt_q  [N];           // queued (accepted, unissued)
    logic [2:0]  rd_inf_q  [N];           // reads issued, awaiting R
    logic [2:0]  wr_inf_q  [N];           // writes issued, awaiting B
    // eligibility shadow: a registered copy of "the request on req_i[p]
    // is a queue-eligible single-beat non-carve AXI access".  req_ready
    // cannot classify the live port combinationally (unpacked-array port
    // reads do not settle under Verilator), so the classification is
    // computed in always_ff one cycle after req_valid rises.
    logic        sh_ok_q   [N];
    logic        sh_elig_q [N];
    // queued-write issue tracking (AW/W channel owner handshake)
    logic        qw_act_q  [N];           // a queued write holds W chan
    logic        qw_aw_d_q [N];           // its AW was accepted
    logic        qw_w_d_q  [N];           // its W  was accepted
    logic [63:0] qw_addr_q [N];           // latched aw addr (phys)
    logic [63:0] qw_wdata_q[N];           // latched wdata
    logic [7:0]  qw_wstrb_q[N];           // latched wstrb

    // ---- shared status vectors (bit p = slot p) ----------------------
    logic [N-1:0] st_idle, st_wriss, st_rdiss, st_wrb, st_rdr;
    logic [N-1:0] st_swr, st_srd, st_scp, st_done, busy_v, fault_v;
    logic [N-1:0] st_br, st_bwa, st_bww, st_cbr, st_cbw, st_cbd;
    logic [N-1:0] st_sramrd, st_sramwr;   // per-slot tc_sram read/write active
    logic [N-1:0] own_is;
    // CS-7: per-port queued-issue pending + in-flight vectors
    logic [N-1:0] q_ar_pend;    // queue head is an issuable read
    logic [N-1:0] q_wr_pend;    // queue head is an issuable write (W chan)
    logic [N-1:0] rd_pend_v;    // rd_inf_q[p] != 0 (R expected)
    logic [N-1:0] wr_pend_v;    // wr_inf_q[p] != 0 (B expected)

    // ---- channel/sram drive view of the selected slots ---------------
    logic [63:0] aw_addr, w_data;
    logic [7:0]  aw_len, w_strb;
    logic [3:0]  aw_id;
    logic        aw_drv_v, w_drv_v, w_last;
    logic [63:0] ar_addr;
    logic [7:0]  ar_len;
    logic        ar_drv_v;
    logic [3:0]  ar_id;
    logic [11:0] sram_addr;
    logic [63:0] sram_wdata;
    logic [7:0]  sram_be;
    logic        sram_bank, sram_vtx;
    logic        sram_req, sram_we;
    logic [PW-1:0] sram_own_q;
    logic        own_done_v;
    // AXI write-channel owner: W carries no ID, so AW-issue order must equal
    // W-beat order.  One slot owns the channel from AW accept through its
    // last W beat; singles hold it ~1 beat, bursts N.  B responses (which
    // do carry ID) trail independently in S_WR_B.
    logic        wr_own_v_q;
    logic [N-1:0] wr_own_oh_q, wr_own_is;
    logic [63:0] sram_rdata, sram_rdata_b [1:0];
    logic [63:0] vtx_rdata_b [1:0];
    logic [31:0] fault_q;

    // ---- Wave-32 B2: parameter-gated 16-entry AXI-ID pool -------------
    // Active only when UseIdPool (N>15).  Each port holds at most ONE
    // outstanding read id and ONE outstanding write id; a port reuses its
    // id for every AR/AW it issues while that direction has work in
    // flight, which preserves the same-id in-order response semantics the
    // CS-7 queue and burst collectors rely on.  rd_id_busy_q/wr_id_busy_q
    // mark which of the 16 4-bit ids are checked out; rd_port_id_q /
    // wr_port_id_q record which id each port currently owns.  Response
    // matching is per-port (r.id==rd_port_id_q[p] && has_id) so no
    // ID->port reverse table is needed.  For N<=15 UseIdPool==0 folds
    // this whole block away and the legacy id==port-index path is kept.
    logic [15:0]   rd_id_busy_q, wr_id_busy_q;
    logic          rd_port_has_id_q [N], wr_port_has_id_q [N];
    logic [3:0]    rd_port_id_q    [N], wr_port_id_q    [N];
    // pool status: any free id + lowest free id (16-entry space)
    wire           rd_free_any = |(~rd_id_busy_q);
    wire           wr_free_any = |(~wr_id_busy_q);
    wire [3:0]     rd_low_id   = lowest_free_id(rd_id_busy_q);
    wire [3:0]     wr_low_id   = lowest_free_id(wr_id_busy_q);
    // AR eligibility: a port may win ar_win only if it already owns a
    // read id (reuse) or a free id exists to allocate.  For !UseIdPool
    // every port is eligible (its id is the fixed port index).
    logic [N-1:0]  rd_elig_v;

    function automatic logic [PW-1:0] lowest_set(input logic [N-1:0] v);
      logic [5:0] c;
      c = (N <= 16) ? {1'b0, g6lc_apu_bitops_pkg::f_ctz16(16'(v))}
                    : g6lc_apu_bitops_pkg::f_ctz32(32'(v));
      return (|v) ? c[PW-1:0] : OWN_NONE;
    endfunction

    // lowest free (busy==0) index in a 16-entry id-busy vector; returns
    // 0 when none is free (callers gate on *_free_any so it is never used).
    function automatic logic [3:0] lowest_free_id(input logic [15:0] busy);
      logic [4:0] c;
      c = g6lc_apu_bitops_pkg::f_ctz16(~busy);
      return c[3:0];
    endfunction

    always_comb begin
      for (int p = 0; p < N; p++)
        rd_elig_v[p] = UseIdPool ? (rd_port_has_id_q[p] | rd_free_any)
                                 : 1'b1;
    end

    // CS-7: the AR channel is shared between FSM burst reads (st_rdiss)
    // and queued single-beat reads (q_ar_pend); lowest index wins.  At
    // MemOutstPerPort==1, q_ar_pend is all-zero so this reduces to the
    // legacy lowest_set(st_rdiss).  Wave-32: the candidate set is masked
    // by rd_elig_v so a port cannot win the AR channel for an id it has
    // no way to obtain (no owned id and pool exhausted).
    // A sampled AR offer is irrevocable: once ar_win selects a port and
    // its AR valid is presented, ar_hold_q pins that port until the AR
    // channel accepts — flush cannot withdraw a stalled offer or re-pick
    // a different port mid-handshake.
    logic [PW-1:0] ar_hold_q;
    wire [PW-1:0]  ar_pick = lowest_set((st_rdiss | q_ar_pend) & rd_elig_v);
    wire [PW-1:0]  ar_win  = (ar_hold_q != OWN_NONE) ? ar_hold_q
                             : (flush_i ? OWN_NONE : ar_pick);
    // Write side mirrors the AR hold: wr_hold_q records that the write
    // owner has presented an AW or W offer not yet accepted, so flush_i
    // may drop only a write that never reached the wire.
    logic wr_hold_q;
    wire  wr_issue_ok = !flush_i | wr_hold_q;
    wire  aw_acc = aw_drv_v & axi_rsp_i.aw_ready;
    wire  w_acc  = w_drv_v  & axi_rsp_i.w_ready;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        ar_hold_q <= OWN_NONE;
        wr_hold_q <= 1'b0;
      end else begin
        ar_hold_q <= axi_rsp_i.ar_ready ? OWN_NONE : ar_win;
        wr_hold_q <= (aw_drv_v & ~axi_rsp_i.aw_ready) |
                     (w_drv_v  & ~axi_rsp_i.w_ready);
      end
    end
    // carve bursts compete for the shared SRAM port alongside the singles
    wire [PW-1:0] carve_drv = lowest_set(st_swr | st_srd | st_cbr | st_cbw);
    wire          carve_drv_v = |(st_swr | st_srd | st_cbr | st_cbw);

    assign outstanding_o = |busy_v;
    assign idle_o        = ~|busy_v;
    assign fault_cnt_o   = fault_q;

    // ---- per-port slot: classification, port wiring, FSM -------------
    wire [15:0] rec_hi16_p1_w = rec_base_i[31:16] + 16'd1;
    for (genvar p = 0; p < N; p++) begin : g_slot
      // classification, port wiring, FSM. The packed request is bit-sliced
      // rather than member-selected: member reads of req_i[p].field
      // mis-elaborate under Verilator for this unpacked-array port.
      // Layout (MSB->LSB): beats[3:0],dom,we,addr[63:0],wdata[63:0],wstrb[7:0].
      localparam int unsigned RQ_TOT = $bits(apu_mp_req_t);   // 142
      logic [RQ_TOT-1:0] rq_v;
      assign rq_v = req_i[p];
      localparam int unsigned RQ_BEATS = RQ_TOT-1;    // 141 -> [141:138]
      localparam int unsigned RQ_DOM   = RQ_TOT-5;    // 137
      localparam int unsigned RQ_WE    = RQ_TOT-6;    // 136
      localparam int unsigned RQ_ADDR  = RQ_TOT-7;    // 135 -> [135:72]
      localparam int unsigned RQ_WDATA = RQ_TOT-71;   //  71 -> [ 71:8 ]
      // Classification is computed in-process inside always_ff via pure
      // automatic functions (no module-scope blocking temporaries, while
      // keeping rq_v sampling strictly in the always_ff evaluation region).
      logic        cf_q;   // registered classify-fault pulse (feeds fault_v)
      logic        axif_q; // registered AXI-response fault pulse (feeds fault_v)

      function automatic logic [63:0] f_cl_phys(input logic [RQ_TOT-1:0] rqv);
        logic [63:0] a;
        a = rqv[RQ_ADDR -: 64];
        return rqv[RQ_DOM] ? (ap_base_i + a) : a;
      endfunction

      function automatic logic [3:0] f_cl_nb(input logic [RQ_TOT-1:0] rqv);
        logic [3:0] b;
        b = rqv[RQ_BEATS -: 4];
        return (b < 4'd2) ? 4'd1 : b;
      endfunction

      function automatic logic [1:0] f_cl_carve(input logic [RQ_TOT-1:0] rqv);
        logic [63:0] a;
        logic [32:0] roff33, voff33;
        logic        isrec, isvtx;
        a      = rqv[RQ_ADDR -: 64];
        roff33 = {1'b0, a[31:0]} - {1'b0, rec_base_i[31:0]};
        voff33 = {1'b0, a[31:0]} - {1'b0, vtx_base_i[31:0]};
        isrec  = SramEn && rec_en_i && rqv[RQ_DOM] &&
                 (a[47:32] == rec_base_i[47:32]) && (a[63:48] == rec_base_i[63:48]) &&
                 (roff33[32:16] == 17'd0);
        isvtx  = SramEn && vtx_en_i && (VtxCacheEntries != 0) && rqv[RQ_DOM] &&
                 (a[47:32] == vtx_base_i[47:32]) && (a[63:48] == vtx_base_i[63:48]) &&
                 (voff33[32:16] == 17'd0) && (voff33[15:0] < ((VtxCacheEntries == 0) ? 16'd1 : VTX_BYTES[15:0]));
        return isrec ? 2'd1 : (isvtx ? 2'd2 : 2'd0);
      endfunction

      function automatic logic f_cl_isrec(input logic [RQ_TOT-1:0] rqv);
        logic [63:0] a;
        logic        b0, hit32;
        a     = rqv[RQ_ADDR -: 64];
        b0    = (a[15:0] < rec_base_i[15:0]);
        hit32 = (!b0 && (a[31:16] == rec_base_i[31:16])) ||
                ( b0 && (rec_base_i[31:16] != 16'hFFFF) && (a[31:16] == rec_hi16_p1_w));
        return SramEn && rec_en_i && rqv[RQ_DOM] && hit32 &&
               (a[47:32] == rec_base_i[47:32]) && (a[63:48] == rec_base_i[63:48]);
      endfunction

      wire [12:0] cidx_p_w = vtxf_q[p] ? voff13_q[p] : roff13_q[p];

      function automatic logic f_cl_ok(input logic [RQ_TOT-1:0] rqv,
                                       input logic [1:0]        carve,
                                       input logic [3:0]        nb);
        logic [63:0] a;
        logic [64:0] gdiff;
        logic [16:0] roff17, voff17, btail17;
        logic        clsok, burstok;
        a       = rqv[RQ_ADDR -: 64];
        gdiff   = {1'b0, a} - {1'b0, guest_base_i};
        roff17  = {1'b0, 16'(a[15:0] - rec_base_i[15:0])}; // modulo after full hit check
        voff17  = {1'b0, 16'(a[15:0] - vtx_base_i[15:0])};
        btail17 = {10'h0, (nb - 4'd1), 3'b000};
        clsok = (a[1:0] == 2'b00) &&
                (rqv[RQ_DOM]
                   ? (a < ap_bytes_i)
                   : (!gdiff[64] && (gdiff[63:0] < guest_bytes_i)));
        burstok = (carve == 2'd0) ||
                  ((carve == 2'd1)
                     ? ((roff17 + btail17) < 17'(g6lc_apu_pkg::APU_REC_CARVE_BYTES))
                     : ((voff17 + btail17) < ((VtxCacheEntries == 0) ? 17'd1 : VTX_BYTES[16:0])));
        return clsok && burstok;
      endfunction

      // status vectors (pre-decoded registered state bits cut launch_fo4 8.40 -> 0.35!)
      assign st_idle[p]  = st_idle_q[p];
      assign st_wriss[p] = st_wriss_q[p];
      assign st_rdiss[p] = (st_q[p] == S_RD_ISS);
      assign st_wrb[p]   = (st_q[p] == S_WR_B);
      assign st_rdr[p]   = (st_q[p] == S_RD_R);
      assign st_swr[p]   = (st_q[p] == S_SWR);
      assign st_srd[p]   = (st_q[p] == S_SRD);
      assign st_scp[p]   = (st_q[p] == S_SCP);
      assign st_done[p]  = (st_q[p] == S_DONE);
      assign st_br[p]    = (st_q[p] == S_B_R);
      assign st_bwa[p]   = st_bwa_q[p];
      assign st_bww[p]   = st_bww_q[p];
      assign st_cbr[p]   = (st_q[p] == S_CBR);
      assign st_cbw[p]   = (st_q[p] == S_CBW);
      assign st_cbd[p]   = (st_q[p] == S_CBD);
      assign busy_v[p]   = (st_q[p] != S_IDLE) ||
                           (rq_cnt_q[p] != 0) || (rd_inf_q[p] != 0) ||
                           (wr_inf_q[p] != 0) || qw_act_q[p];
      assign own_is[p]   = (sram_own_q == PW'(p));
      assign wr_own_is[p]= wr_own_oh_q[p];

      // Wave-32 B2: per-port AXI response id match.  For N<=15 the id is
      // the fixed port index (bit-identical to the legacy 4'(p) compare);
      // for N>15 the port's allocated pool id must match AND the port must
      // currently own it (has_id guards the stale id left after release).
      // Constant genvar index into the per-port id regs keeps this free of
      // the unpacked-variable-index elaboration hazard.
      wire [3:0] rd_id_exp = UseIdPool ? rd_port_id_q[p] : 4'(p);
      wire       rd_idok  = UseIdPool ? rd_port_has_id_q[p] : 1'b1;
      wire [3:0] wr_id_exp = UseIdPool ? wr_port_id_q[p] : 4'(p);
      wire       wr_idok  = UseIdPool ? wr_port_has_id_q[p] : 1'b1;
      wire       rd_idm   = rd_idok && (axi_rsp_i.r.id == rd_id_exp);
      wire       wr_idm   = wr_idok && (axi_rsp_i.b.id == wr_id_exp);

      // §14.1 write-burst beat accept: the slot owns the write channel and
      // a skid slot is free with beats remaining.  Wave-31 B1: the skid is
      // 2-deep (head bw_*_q + tail bw2_*_q), so req_ready stays high while
      // EITHER stage is empty — a full 1 beat/clk stream needs the tail to
      // absorb the beat behind the one on the wire.  req_ready reads only
      // registered skid/occupancy state — never axi_rsp_i.w_ready — so the
      // pop side cannot create a comb path back to the requester.
      // bw_acc is a wire for the req_ready_o output; the S_BW_W capture below
      // recomputes the same condition in-process so it never samples a stale
      // comb value.
      // Committed S_BW_W always drains; a still-uncommitted S_BW_AW burst
      // accepts beats only once it can actually be offered (wr_issue_ok
      // and a write id available) so beats are never captured ahead of
      // the AW/W offer they depend on.
      wire bw_acc = (st_bww[p] ||
                     (st_bwa[p] && wr_issue_ok && (wr_idok || wr_free_any)))
                    && wr_own_is[p] &&
                    (!bw_v_q[p] || !bw2_v_q[p]) &&
                    (bw_n_q[p] < nb_q[p]);

      // Burst-read inline response: while S_B_R captures beat bc_q, the
      // matching AXI R beat (this cycle) is forwarded as one rsp_valid
      // pulse.  last tracks the final beat; err folds resp and last-flag.
      wire b_rsp_now  = (st_q[p] == S_B_R) && axi_rsp_i.r_valid && rd_idm;
      wire b_last_exp = (bc_q[p] == (nb_q[p] - 4'd1));
      wire b_err_now  = b_rsp_now &&
                        ((axi_rsp_i.r.resp != axi_pkg::RESP_OKAY) ||
                         (b_last_exp != axi_rsp_i.r.last));

      // ---- carve bursts (§14.1) -------------------------------------
      // Read burst (S_CBR): beat bc_q is issued to tc_sram this cycle while
      // beat bc_q-1's registered rdata is captured as one rsp pulse.  The
      // capture must select the bank of the CAPTURED beat (bc_q-1), which
      // can differ from the issue beat's bank at a 4096-word crossing.
      wire [13:0] cb_cap_idx  = {1'b0, cidx_p_w} + {10'b0, bc_q[p] - 4'd1};
      wire        cb_cap_bank = cb_cap_idx[12];
      wire [63:0] cb_rdata    = vtxf_q[p]
          ? ((VTX_BANKS <= 1) ? vtx_rdata_b[0]
                             : (cb_cap_bank ? vtx_rdata_b[1] : vtx_rdata_b[0]))
          : (cb_cap_bank ? sram_rdata_b[1] : sram_rdata_b[0]);
      wire cb_rsp_now = st_cbr[p] && own_is[p] &&
                        (bc_q[p] >= 4'd1) && (bc_q[p] <= nb_q[p]);
      wire cb_last    = (bc_q[p] == nb_q[p]);
      // Write burst (S_CBW): the skid drains every cycle (a tc_sram write
      // commits unconditionally), so a beat is accepted whenever one
      // remains — req_ready stays a per-beat strobe for the burst.
      wire cbw_acc = st_cbw[p] && own_is[p] && (bw_n_q[p] < nb_q[p]);
      // per-slot SRAM port activity (shared req/we vectors below)
      assign st_sramrd[p] = st_srd[p] || (st_cbr[p] && (bc_q[p] < nb_q[p]));
      assign st_sramwr[p] = st_swr[p] || (st_cbw[p] && bw_v_q[p]);

      // ---- CS-7 multi-outstanding (MemOutstPerPort > 1 only) ----------
      // Queue head is rq_ent_q[p][0] (constant index -> safe comb read of
      // the registered shift FIFO).  All queue/counter regs stay 0 when
      // MemOutstPerPort == 1 so every term below folds to the legacy net.
      wire        qh_ok    = (rq_cnt_q[p] != 0);
      wire        qh_we    = rq_ent_q[p][0][QE_WE];
      wire [63:0] qh_phys  = rq_ent_q[p][0][QE_PHYS  +: 64];
      wire [63:0] qh_wdata = rq_ent_q[p][0][QE_WDATA +: 64];
      wire [7:0]  qh_wstrb = rq_ent_q[p][0][QE_WSTRB +: 8];
      wire        qh_is_rd = qh_ok && !qh_we;
      wire        qh_is_wr = qh_ok &&  qh_we;
      wire        q_room   = (rq_cnt_q[p] < QD);
      wire        q_empty  = (rq_cnt_q[p] == 0);
      wire        q_infl_r = (rd_inf_q[p] != 0);
      wire        q_infl_w = (wr_inf_q[p] != 0);
      // fully drained: nothing queued, nothing in flight, no write
      // mid-issue on the W channel — required before a burst/carve may
      // enter the FSM so same-id responses can never interleave.
      wire        q_drained= q_empty && !q_infl_r && !q_infl_w && !qw_act_q[p];
      // issue pending: only the FIFO head may issue (same-id in-order).
      // reads need no write in flight (RAW); writes need no read in
      // flight (WAR); each direction caps at MemOutstPerPort in flight.
      assign q_ar_pend[p] = (MemOutstPerPort > 1) && qh_is_rd &&
                            !q_infl_w && (rd_inf_q[p] < QD) &&
                            (!flush_i || (ar_hold_q == PW'(p)));
      assign q_wr_pend[p] = (MemOutstPerPort > 1) && qh_is_wr &&
                            !q_infl_r && (wr_inf_q[p] < QD) && !flush_i;
      assign rd_pend_v[p] = q_infl_r;
      assign wr_pend_v[p] = q_infl_w;
      // queued single-beat responses: same AXI id as the port, in-order.
      wire q_rsp_rd = (MemOutstPerPort > 1) && q_infl_r &&
                      axi_rsp_i.r_valid && (rd_idm);
      wire q_rsp_wr = (MemOutstPerPort > 1) && q_infl_w &&
                      axi_rsp_i.b_valid && (wr_idm);
      wire q_rsp_err_rd = q_rsp_rd &&
                          ((axi_rsp_i.r.resp != axi_pkg::RESP_OKAY) || !axi_rsp_i.r.last);
      wire q_rsp_err_wr = q_rsp_wr &&
                          (axi_rsp_i.b.resp != axi_pkg::RESP_OKAY);

      // requester port.  req_ready is a per-beat strobe during a write
      // burst (bw_acc for AXI, cbw_acc for carve).  bw_acc accepts beats
      // only while the burst can be offered: committed S_BW_W always
      // drains; S_BW_AW only while wr_issue_ok and a write id is
      // available, so beats are never captured ahead of an offer flush
      // could still drop.  A sampled AW or W offer is irrevocable — only
      // a never-offered S_BW_AW burst may drop, and a burst whose W
      // already reached the wire ahead of AW is NOT dropped by flush; it
      // drains to B.  A carve write burst is committed once it owns the
      // SRAM port.
      // CS-7: at MemOutstPerPort>1 the header accept is arbitrated by the
      // registered eligibility shadow — a queue-eligible single needs
      // queue room, anything else (burst/carve/fault) needs a full drain
      // before it may enter the FSM.  MemOutstPerPort==1 keeps the exact
      // legacy st_idle accept.
      assign req_ready_o[p]  = bw_acc || cbw_acc ||
          (!flush_i && st_idle[p] &&
           ((MemOutstPerPort == 1) ? 1'b1 :
            (sh_ok_q[p] &&
             ((sh_elig_q[p] && q_room) ||
              (!sh_elig_q[p] && q_drained)))));
      assign rsp_valid_o[p]  = (st_q[p] == S_DONE) || (st_q[p] == S_CLS) ||
                               b_rsp_now || cb_rsp_now || q_rsp_rd || q_rsp_wr;
      // The MP contract forbids exposing unusable data on a faulted beat.
      assign rsp_o[p].rdata  = q_rsp_rd ? (q_rsp_err_rd ? 64'h0 : axi_rsp_i.r.data)
                            : q_rsp_wr ? 64'h0
                            : b_rsp_now ? (b_err_now ? 64'h0 : axi_rsp_i.r.data)
                            : cb_rsp_now ? cb_rdata
                            : (err_q[p] ? 64'h0 : rdata_q[p]);
      assign rsp_o[p].err    = q_rsp_rd ? q_rsp_err_rd
                            : q_rsp_wr ? q_rsp_err_wr
                            : b_rsp_now ? b_err_now
                            : cb_rsp_now ? 1'b0 : err_q[p];
      assign rsp_o[p].last   = q_rsp_rd ? 1'b1
                            : q_rsp_wr ? 1'b1
                            : b_rsp_now ? b_last_exp
                            : cb_rsp_now ? cb_last : 1'b1;

      // AXI-response fault events, captured into axif_q (registered below)
      // so the deep resp/ID decode does not lengthen the shared
      // countones+accumulate cone.  cf_q (classify fault) stays same-cycle.
      wire axif_now =
          b_err_now || q_rsp_err_rd || q_rsp_err_wr ||
          (st_q[p] == S_WR_B && axi_rsp_i.b_valid &&
           wr_idm &&
           axi_rsp_i.b.resp != axi_pkg::RESP_OKAY) ||
          (st_q[p] == S_RD_R && axi_rsp_i.r_valid &&
           rd_idm &&
           (axi_rsp_i.r.resp != axi_pkg::RESP_OKAY || !axi_rsp_i.r.last));
      // fault events this cycle (shared counter below); cf_q and axif_q are
      // mutually exclusive per port (different FSM states), so the OR is exact.
      assign fault_v[p] = cf_q || axif_q;

      // H-PT1 + A146: Replicated 1-bit st_idle_q slices cap select-broadcast load
      // to <=32 bits per flop (no compound predicate; frozen once st_q leaves S_IDLE!)
      logic idle_ph0_q, idle_ph1_q, idle_wd0_q, idle_wd1_q, idle_cidx_q, idle_vtx_q, idle_meta_q;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          phys_q[p][31:0]  <= '0;
        end else if (idle_ph0_q) begin
          phys_q[p][31:0]  <= 32'(f_cl_phys(rq_v));
        end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          phys_q[p][63:32] <= '0;
        end else if (idle_ph1_q) begin
          phys_q[p][63:32] <= 32'(f_cl_phys(rq_v) >> 32);
        end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          wdata_q[p][31:0]  <= '0;
        end else if (idle_wd0_q) begin
          wdata_q[p][31:0]  <= rq_v[RQ_WDATA-32 -: 32];
        end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          wdata_q[p][63:32] <= '0;
        end else if (idle_wd1_q) begin
          wdata_q[p][63:32] <= rq_v[RQ_WDATA -: 32];
        end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          roff13_q[p] <= '0;
          voff13_q[p] <= '0;
        end else if (idle_cidx_q) begin
          roff13_q[p] <= 13'(16'(rq_v[RQ_ADDR-48 -: 16] - rec_base_i[15:0]) >> 3);
          voff13_q[p] <= 13'(16'(rq_v[RQ_ADDR-48 -: 16] - vtx_base_i[15:0]) >> 3);
        end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) vtxf_q[p] <= 1'b0;
        else if (idle_vtx_q)
          vtxf_q[p] <= !rec_en_i ||
                       ((rq_v[RQ_ADDR-48 -: 16] < rec_base_i[15:0])
                         ? ((rec_base_i[31:16] == 16'hFFFF) || (rq_v[RQ_ADDR-32 -: 16] != rec_hi16_p1_w))
                         : (rq_v[RQ_ADDR-32 -: 16] != rec_base_i[31:16])) ||
                       (rq_v[RQ_ADDR -: 32] != rec_base_i[63:32]);
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          wstrb_q[p] <= '0;
          nb_q[p]    <= 4'd1;
        end else if (idle_meta_q) begin
          wstrb_q[p] <= rq_v[7:0];
          nb_q[p]    <= f_cl_nb(rq_v);
        end
      end

      task automatic t_set_st(input logic [4:0] ns);
        st_q[p]       <= ns;
        st_idle_q[p]  <= (ns == S_IDLE);
        idle_ph0_q    <= (ns == S_IDLE);
        idle_ph1_q    <= (ns == S_IDLE);
        idle_wd0_q    <= (ns == S_IDLE);
        idle_wd1_q    <= (ns == S_IDLE);
        idle_cidx_q   <= (ns == S_IDLE);
        idle_vtx_q    <= (ns == S_IDLE);
        idle_meta_q   <= (ns == S_IDLE);
        st_wriss_q[p] <= (ns == S_WR_ISS);
        st_bwa_q[p]   <= (ns == S_BW_AW);
        st_bww_q[p]   <= (ns == S_BW_W);
      endtask

      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          st_q[p]       <= S_IDLE;
          st_idle_q[p]  <= 1'b1;
          idle_ph0_q    <= 1'b1;
          idle_ph1_q    <= 1'b1;
          idle_wd0_q    <= 1'b1;
          idle_wd1_q    <= 1'b1;
          idle_cidx_q   <= 1'b1;
          idle_vtx_q    <= 1'b1;
          idle_meta_q   <= 1'b1;
          st_wriss_q[p] <= 1'b0;
          st_bwa_q[p]   <= 1'b0;
          st_bww_q[p]   <= 1'b0;
          bc_q[p]    <= 4'd0;
          aw_d_q[p]  <= 1'b0;
          w_d_q[p]   <= 1'b0;
          rdata_q[p] <= '0;
          err_q[p]   <= 1'b0;
          cf_q       <= 1'b0;
          axif_q     <= 1'b0;
          bw_v_q[p]  <= 1'b0;
          bw_d_q[p]  <= '0;
          bw_s_q[p]  <= '0;
          bw_i_q[p]  <= '0;
          bw_n_q[p]  <= '0;
          bw_m_q[p]  <= '0;
          bw2_v_q[p] <= 1'b0;
          bw2_d_q[p] <= '0;
          bw2_s_q[p] <= '0;
          bw2_i_q[p] <= '0;
        end else begin
          cf_q    <= 1'b0;
          axif_q  <= axif_now;
          // A22: Put S_IDLE inside unique case (st_q[p]) so non-idle states
          // never inherit the negated 10-term CS-7 accept predicate!
          unique case (st_q[p])
            S_IDLE: begin
              if (req_valid_i[p] && !flush_i &&
                  ((MemOutstPerPort == 1) ? 1'b1 :
                   (sh_ok_q[p] &&
                    ((sh_elig_q[p] && (rq_cnt_q[p] < QD)) ||
                     (!sh_elig_q[p] && (rq_cnt_q[p] == 0) &&
                      (rd_inf_q[p] == 0) && (wr_inf_q[p] == 0) &&
                      !qw_act_q[p]))))) begin
                if (!(MemOutstPerPort > 1 && sh_elig_q[p])) begin
                  bc_q[p]    <= 4'd0;
                  aw_d_q[p]  <= 1'b0;
                  w_d_q[p]   <= 1'b0;
                  rdata_q[p] <= '0;
                  bw_v_q[p]  <= (f_cl_nb(rq_v) > 4'd1) && rq_v[RQ_WE];
                  bw_d_q[p]  <= rq_v[RQ_WDATA -: 64];
                  bw_s_q[p]  <= rq_v[7:0];
                  bw_i_q[p]  <= '0;
                  bw_n_q[p]  <= 4'd1;
                  bw_m_q[p]  <= '0;
                  bw2_v_q[p] <= 1'b0;
                  bw2_d_q[p] <= '0;
                  bw2_s_q[p] <= '0;
                  bw2_i_q[p] <= '0;
                  if (!f_cl_ok(rq_v, f_cl_carve(rq_v), f_cl_nb(rq_v))) begin
                    err_q[p] <= 1'b1;
                    t_set_st(S_CLS);
                    cf_q     <= 1'b1;
                  end else begin
                    err_q[p] <= 1'b0;
                    if (f_cl_carve(rq_v) != 2'd0) begin
                      if (rq_v[RQ_WE])
                        t_set_st((f_cl_nb(rq_v) > 4'd1) ? S_CBW : S_SWR);
                      else
                        t_set_st((f_cl_nb(rq_v) > 4'd1) ? S_CBR : S_SRD);
                    end else if (rq_v[RQ_WE])
                      t_set_st((f_cl_nb(rq_v) > 4'd1) ? S_BW_AW : S_WR_ISS);
                    else
                      t_set_st(S_RD_ISS);
                  end
                end
              end
            end
            S_WR_ISS: begin
              if (flush_i && !(wr_own_is[p] && wr_hold_q)) begin
                t_set_st(S_IDLE);
              end else if (wr_own_is[p]) begin
                if (aw_acc && !aw_d_q[p]) aw_d_q[p] <= 1'b1;
                if (w_acc  && !w_d_q[p])  w_d_q[p]  <= 1'b1;
                if ((aw_d_q[p] || aw_acc) && (w_d_q[p] || w_acc))
                  t_set_st(S_WR_B);
              end
            end
            S_WR_B: begin
              if (axi_rsp_i.b_valid && wr_idm) begin
                if (axi_rsp_i.b.resp != axi_pkg::RESP_OKAY)
                  err_q[p] <= 1'b1;
                t_set_st(S_DONE);
              end
            end
            S_RD_ISS: begin
              if (ar_win == PW'(p) && axi_rsp_i.ar_ready) begin
                t_set_st((nb_q[p] > 4'd1) ? S_B_R : S_RD_R);
              end else if (flush_i && ar_hold_q != PW'(p)) begin
                t_set_st(S_IDLE);
              end
            end
            S_RD_R: begin
              if (axi_rsp_i.r_valid && rd_idm) begin
                rdata_q[p] <= axi_rsp_i.r.data;
                if (axi_rsp_i.r.resp != axi_pkg::RESP_OKAY || !axi_rsp_i.r.last)
                  err_q[p] <= 1'b1;
                t_set_st(S_DONE);
              end
            end
            S_B_R: begin
              if (axi_rsp_i.r_valid && rd_idm) begin
                if (axi_rsp_i.r.last || bc_q[p] == nb_q[p] - 4'd1)
                  t_set_st(S_IDLE);
                else
                  bc_q[p] <= bc_q[p] + 4'd1;
              end
            end
            S_BW_AW, S_BW_W: begin
              if (st_bwa[p] && flush_i &&
                  !(wr_own_is[p] && wr_hold_q)) begin
                t_set_st(S_IDLE);
              end else if (wr_own_is[p]) begin
                if ((st_bww[p] || aw_acc) &&
                    (w_d_q[p] || (w_acc && w_last)))
                  t_set_st(S_WR_B);
                else if (aw_acc)
                  t_set_st(S_BW_W);
                if (w_acc && w_last) w_d_q[p] <= 1'b1;
                if (w_acc) begin
                  bw_m_q[p] <= bw_m_q[p] + 4'd1;
                  if (req_valid_i[p] &&
                      (!bw_v_q[p] || !bw2_v_q[p]) &&
                      (bw_n_q[p] < nb_q[p])) begin
                    bw_d_q[p]  <= rq_v[RQ_WDATA -: 64];
                    bw_s_q[p]  <= rq_v[7:0];
                    bw_i_q[p]  <= bw_n_q[p];
                    bw_v_q[p]  <= 1'b1;
                    bw2_v_q[p] <= 1'b0;
                    bw_n_q[p]  <= bw_n_q[p] + 4'd1;
                  end else if (bw2_v_q[p]) begin
                    bw_d_q[p]  <= bw2_d_q[p];
                    bw_s_q[p]  <= bw2_s_q[p];
                    bw_i_q[p]  <= bw2_i_q[p];
                    bw_v_q[p]  <= 1'b1;
                    bw2_v_q[p] <= 1'b0;
                  end else begin
                    bw_v_q[p]  <= 1'b0;
                    bw2_v_q[p] <= 1'b0;
                  end
                end else if (req_valid_i[p] &&
                             (!bw_v_q[p] || !bw2_v_q[p]) &&
                             (bw_n_q[p] < nb_q[p]) &&
                             (st_bww[p] ||
                              (wr_issue_ok && (wr_idok || wr_free_any)))) begin
                  bw_n_q[p] <= bw_n_q[p] + 4'd1;
                  if (!bw_v_q[p]) begin
                    bw_d_q[p]  <= rq_v[RQ_WDATA -: 64];
                    bw_s_q[p]  <= rq_v[7:0];
                    bw_i_q[p]  <= bw_n_q[p];
                    bw_v_q[p]  <= 1'b1;
                    bw2_v_q[p] <= 1'b0;
                  end else begin
                    bw2_d_q[p] <= rq_v[RQ_WDATA -: 64];
                    bw2_s_q[p] <= rq_v[7:0];
                    bw2_i_q[p] <= bw_n_q[p];
                    bw2_v_q[p] <= 1'b1;
                  end
                end
              end
            end
            S_SWR: if (sram_own_q == PW'(p)) t_set_st(S_DONE);
            S_SRD: if (sram_own_q == PW'(p)) t_set_st(S_SCP);
            S_SCP: if (sram_own_q == PW'(p)) begin
                     rdata_q[p] <= vtxf_q[p]
                         ? ((VTX_BANKS <= 1) ? vtx_rdata_b[0]
                            : (cidx_p_w[12] ? vtx_rdata_b[1] : vtx_rdata_b[0]))
                         : (cidx_p_w[12] ? sram_rdata_b[1] : sram_rdata_b[0]);
                     t_set_st(S_DONE);
                   end
            S_CBR: if (own_is[p]) begin
                     bc_q[p] <= bc_q[p] + 4'd1;
                     if (bc_q[p] == nb_q[p]) t_set_st(S_CBD);
                   end
            S_CBW: if (own_is[p]) begin
                     if (bw_v_q[p]) bw_m_q[p] <= bw_m_q[p] + 4'd1;
                     if (req_valid_i[p] && (bw_n_q[p] < nb_q[p])) begin
                       bw_d_q[p] <= rq_v[RQ_WDATA -: 64];
                       bw_s_q[p] <= rq_v[7:0];
                       bw_i_q[p] <= bw_n_q[p];
                       bw_n_q[p] <= bw_n_q[p] + 4'd1;
                       bw_v_q[p] <= 1'b1;
                     end else begin
                       bw_v_q[p] <= 1'b0;
                     end
                     if (bw_v_q[p] && (bw_m_q[p] == nb_q[p] - 4'd1))
                       t_set_st(S_DONE);
                   end
            S_CBD:   t_set_st(S_IDLE);
            default: t_set_st(S_IDLE);
          endcase
        end
      end

      // ---- CS-7 multi-outstanding sequential engine -------------------
      // Active only when MemOutstPerPort > 1 (constant-folds to a
      // reset-only block at 1 -> 100% legacy identical).  Captures the
      // header request's queue-eligibility one cycle after req_valid
      // rises (the live port cannot be classified in comb — the same
      // limitation the FSM accept path works around), pushes eligible
      // single-beat non-carve AXI requests into the per-port shift FIFO,
      // issues the FIFO head onto AXI as same-id transactions pipelined
      // up to MemOutstPerPort in flight per direction, and retires the
      // in-order responses.
      always_ff @(posedge clk_i or negedge rst_ni) begin
        // blocking temps for this cycle's classification / issue state
        logic [63:0]       s_addr;
        logic [31:0]       s_roff;
        logic [31:0]       s_voff;
        logic              s_clsok;
        logic              s_isrec;
        logic              s_isvtx;
        logic [1:0]        s_carve;
        logic [3:0]        s_beats;
        logic [3:0]        s_nb;
        logic              s_elig;
        logic [QE_TOT-1:0] s_entry;
        logic [63:0]       s_phys;
        logic [63:0]       s_wdata;
        logic [7:0]        s_wstrb;
        logic              s_acc;
        logic              s_room;
        logic              s_drained;
        logic              s_push;
        logic              s_pop;
        logic              s_rd_issue;
        logic              s_rd_resp;
        logic              s_wr_done;
        logic              s_wr_resp;
        int                s_push_idx;
        if (!rst_ni) begin
          rq_cnt_q[p]   <= 0;
          rd_inf_q[p]   <= 0;
          wr_inf_q[p]   <= 0;
          sh_ok_q[p]    <= 1'b0;
          sh_elig_q[p]  <= 1'b0;
          qw_act_q[p]   <= 1'b0;
          qw_aw_d_q[p]  <= 1'b0;
          qw_w_d_q[p]   <= 1'b0;
          qw_addr_q[p]  <= '0;
          qw_wdata_q[p] <= '0;
          qw_wstrb_q[p] <= '0;
          for (int i = 0; i < QD; i++) rq_ent_q[p][i] <= '0;
        end else if (MemOutstPerPort > 1) begin
          // ---- eligibility shadow: classify the header request -------
          // Same decode as the FSM accept path, computed one cycle early
          // so req_ready can pick queue-vs-FSM before the handshake.
          s_addr  = rq_v[RQ_ADDR -: 64];
          s_clsok = (s_addr[1:0] == 2'b00) &&
              (rq_v[RQ_DOM]
                 ? (s_addr < ap_bytes_i)
                 : ((s_addr >= guest_base_i) &&
                    (s_addr - guest_base_i < guest_bytes_i)));
          s_roff  = s_addr[31:0] - rec_base_i[31:0];
          s_voff  = s_addr[31:0] - vtx_base_i[31:0];
          s_isrec = SramEn && rec_en_i && rq_v[RQ_DOM] &&
              (s_addr[63:32] == rec_base_i[63:32]) &&
              (s_addr[31:0] >= rec_base_i[31:0]) &&
              (s_roff < 32'(g6lc_apu_pkg::APU_REC_CARVE_BYTES));
          s_isvtx = SramEn && vtx_en_i && (VtxCacheEntries != 0) &&
              rq_v[RQ_DOM] &&
              (s_addr[63:32] == vtx_base_i[63:32]) &&
              (s_addr[31:0] >= vtx_base_i[31:0]) &&
              (s_voff < VTX_BYTES[31:0]);
          s_carve = s_isrec ? 2'd1 : (s_isvtx ? 2'd2 : 2'd0);
          s_beats = rq_v[RQ_BEATS -: 4];
          s_nb    = (s_beats < 4'd2) ? 4'd1 : s_beats;
          // queue-eligible: exactly one beat, not a carve window, and a
          // class-ok address (faults and carve keep the FSM path).
          s_elig  = (s_nb == 4'd1) && (s_carve == 2'd0) && s_clsok;
          if (st_q[p] == S_IDLE && req_valid_i[p] && !sh_ok_q[p] &&
              !flush_i) begin
            sh_elig_q[p] <= s_elig;
            sh_ok_q[p]   <= 1'b1;
          end else if (!req_valid_i[p] || flush_i) begin
            sh_ok_q[p]   <= 1'b0;
            sh_elig_q[p] <= 1'b0;
          end

          // ---- header accept (same condition as req_ready_o / FSM) ---
          s_room    = (rq_cnt_q[p] < QD);
          s_drained = (rq_cnt_q[p] == 0) && (rd_inf_q[p] == 0) &&
                      (wr_inf_q[p] == 0) && !qw_act_q[p];
          s_acc     = (st_q[p] == S_IDLE) && req_valid_i[p] && !flush_i &&
                      sh_ok_q[p] &&
                      ((sh_elig_q[p] && s_room) ||
                       (!sh_elig_q[p] && s_drained));
          s_push    = s_acc && sh_elig_q[p];
          // consumed shadow on any accept (eligible or FSM-bound)
          if (s_acc) begin
            sh_ok_q[p]   <= 1'b0;
            sh_elig_q[p] <= 1'b0;
          end

          // ---- issue / response bookkeeping ---------------------------
          s_pop      = 1'b0;
          s_rd_issue = 1'b0;
          s_wr_done  = 1'b0;
          // AR issue: this port won the shared AR channel for a queued
          // read (q_ar_pend[p] already encodes head-is-read + RAW guard
          // + rd_inf cap + !flush).  Pop head, count the in-flight read.
          if (q_ar_pend[p] && (ar_win == PW'(p)) && axi_rsp_i.ar_ready) begin
            s_rd_issue = 1'b1;
            s_pop      = 1'b1;
          end
          // W-channel write issue, owned via wr_own_q (serialized like
          // the FSM writes; qw_act_q holds ownership mid-handshake).
          if (wr_own_is[p]) begin
            if (!qw_act_q[p]) begin
              // start a queued write: head is a write, WAR guard ok,
              // wr_inf has room, not flushing.  AW/W valid is driven
              // from qw_* starting next cycle (qw_act_q == 1).
              if (q_wr_pend[p]) begin
                qw_addr_q[p]  <= rq_ent_q[p][0][QE_PHYS  +: 64];
                qw_wdata_q[p] <= rq_ent_q[p][0][QE_WDATA +: 64];
                qw_wstrb_q[p] <= rq_ent_q[p][0][QE_WSTRB +: 8];
                qw_act_q[p]   <= 1'b1;
                qw_aw_d_q[p]  <= 1'b0;
                qw_w_d_q[p]   <= 1'b0;
              end else begin
                qw_act_q[p]  <= 1'b0;
                qw_aw_d_q[p] <= 1'b0;
                qw_w_d_q[p]  <= 1'b0;
              end
            end else begin
              // mid-issue: abort only while the write never reached the
              // wire (!wr_issue_ok == flush with nothing held); an
              // accepted half vetoes the drop.  Track real handshakes —
              // w_acc, never bare w_ready — so an undriven W cannot fake
              // an accept (mirrors the FSM S_WR_ISS rule).
              if (!wr_issue_ok && !qw_aw_d_q[p] && !qw_w_d_q[p] &&
                  !(aw_acc || w_acc)) begin
                qw_act_q[p]  <= 1'b0;
                qw_aw_d_q[p] <= 1'b0;
                qw_w_d_q[p]  <= 1'b0;
              end else begin
                // track AW/W accepts; complete when both landed
                if (aw_acc && !qw_aw_d_q[p])
                  qw_aw_d_q[p] <= 1'b1;
                if (w_acc && !qw_w_d_q[p])
                  qw_w_d_q[p] <= 1'b1;
                if ((qw_aw_d_q[p] || aw_acc) &&
                    (qw_w_d_q[p]  || w_acc)) begin
                  // AW+W both on the wire -> transaction will B -> wr_inf++
                  s_wr_done = 1'b1;
                  s_pop     = 1'b1;
                  qw_act_q[p]  <= 1'b0;
                  qw_aw_d_q[p] <= 1'b0;
                  qw_w_d_q[p]  <= 1'b0;
                end
              end
            end
          end else begin
            // not the W owner: only a fully-uncommitted issue may abort
            // (a partially-accepted AW/W is on the wire and must finish;
            // wr_own_q cannot actually be lost mid-issue because qw_act_q
            // keeps this port in the grant's pend set).
            if (!qw_aw_d_q[p] && !qw_w_d_q[p]) begin
              qw_act_q[p]  <= 1'b0;
              qw_aw_d_q[p] <= 1'b0;
              qw_w_d_q[p]  <= 1'b0;
            end
          end

          // ---- in-flight counters (issue ++ , response --; both can
          // coincide when pipelined -> explicit 4-way delta) -----------
          s_rd_resp = (rd_inf_q[p] != 0) && axi_rsp_i.r_valid &&
                      (rd_idm);
          s_wr_resp = (wr_inf_q[p] != 0) && axi_rsp_i.b_valid &&
                      (wr_idm);
          if (s_rd_issue && s_rd_resp)      rd_inf_q[p] <= rd_inf_q[p];
          else if (s_rd_issue)              rd_inf_q[p] <= rd_inf_q[p] + 1;
          else if (s_rd_resp)               rd_inf_q[p] <= rd_inf_q[p] - 1;
          else                              rd_inf_q[p] <= rd_inf_q[p];
          if (s_wr_done && s_wr_resp)       wr_inf_q[p] <= wr_inf_q[p];
          else if (s_wr_done)               wr_inf_q[p] <= wr_inf_q[p] + 1;
          else if (s_wr_resp)               wr_inf_q[p] <= wr_inf_q[p] - 1;
          else                              wr_inf_q[p] <= wr_inf_q[p];

          // ---- FIFO push/pop -------------------------------------------
          // flush drops every selected-but-unissued queue entry except a
          // held AR or active write head that still consumes on issue
          // (mirrors the FSM's pre-wire abort); committed/in-flight work
          // is NOT touched here — rd_inf/wr_inf keep draining via
          // responses and a mid-issue write still completes into wr_inf.
          if (flush_i) begin
            // A held AR or an active write still consumes its queue head
            // on issue, so keep just that head (count=1) and drop every
            // younger entry by count — no shift on flush.
            rq_cnt_q[p] <= (!s_pop &&
                            ((ar_hold_q == PW'(p) && q_ar_pend[p]) ||
                             (qw_act_q[p] && wr_hold_q && wr_own_is[p])))
                           ? 3'd1 : 3'd0;
          end else begin
            if (s_push) begin
              s_phys  = rq_v[RQ_DOM] ? (ap_base_i + s_addr) : s_addr;
              s_wdata = rq_v[RQ_WDATA -: 64];
              s_wstrb = rq_v[7:0];
              s_entry = '0;
              s_entry[QE_WE]         = rq_v[RQ_WE];
              s_entry[QE_PHYS  +: 64] = s_phys;
              s_entry[QE_WDATA +: 64] = s_wdata;
              s_entry[QE_WSTRB +: 8]  = s_wstrb;
              // tail index: appends at rq_cnt normally, but when a pop
              // also happens this cycle the head shift frees one slot so
              // the new entry lands at rq_cnt-1 (verified: [A,B,C]+D-popA
              // -> [B,C,D]).
              s_push_idx = rq_cnt_q[p] - (s_pop ? 3'd1 : 3'd0);
            end
            if (s_pop) begin
              for (int i = 0; i < QDM1; i++)
                rq_ent_q[p][i] <= rq_ent_q[p][i+1];
              rq_ent_q[p][QD-1] <= '0;
            end
            if (s_push)
              rq_ent_q[p][s_push_idx] <= s_entry;
            rq_cnt_q[p] <= rq_cnt_q[p] + (s_push ? 3'd1 : 3'd0) -
                                    (s_pop   ? 3'd1 : 3'd0);
          end
        end
      end
    end

    // ---- AXI channel drivers ------------------------------------------
    // AW+W are driven by the write-channel owner wr_own_q (W has no ID, so
    // AW-issue order must equal W-beat order — one owner at a time).  AW is
    // issued by an owner in S_WR_ISS (single, len=0) or S_BW_AW (burst,
    // len=N-1); W carries the single beat's wdata_q or the burst skid head.
    // aw_acc/w_acc — the REAL AW/W handshakes (driven-valid && ready) —
    // are declared beside ar_win/ar_hold_q above so the hold flops and
    // the ID pool can use them; every accept site uses them, never a
    // bare *_ready, so an undriven channel cannot fake an accept.
    // H-PT2 + A20: Parallel one-hot AXI channel gather (replaces N-iteration
    // procedural priority loops over wr_own_is / ar_win -> cuts 26.01 FO4 to <14 FO4).
    wire [63:0] aw_addr_p [N], w_data_p [N], ar_addr_p [N];
    wire [7:0]  aw_len_p  [N], w_strb_p [N], ar_len_p  [N];
    wire [3:0]  aw_id_p   [N], ar_id_p  [N];
    wire [N-1:0] aw_v_p, w_v_p, w_last_p, ar_v_p;
    for (genvar gp = 0; gp < N; gp++) begin : g_axi_drv
      wire can_start_p = wr_issue_ok && (!UseIdPool || wr_port_has_id_q[gp] || wr_free_any);
      wire aw_fsm_p    = (st_wriss[gp] && !aw_d_q[gp]) || st_bwa[gp];
      wire aw_q_p      = !aw_fsm_p && qw_act_q[gp] && !qw_aw_d_q[gp];
      wire aw_sel_p    = wr_own_oh_q[gp] && (aw_fsm_p || aw_q_p);
      wire [3:0] wid_p = UseIdPool ? (wr_port_has_id_q[gp] ? wr_port_id_q[gp] : wr_low_id) : 4'(gp);
      assign aw_v_p[gp]    = aw_sel_p && can_start_p;
      assign aw_addr_p[gp] = aw_sel_p ? ((aw_fsm_p ? phys_q[gp] : qw_addr_q[gp]) & ~64'h7) : 64'h0;
      assign aw_len_p[gp]  = (aw_sel_p && st_bwa[gp]) ? 8'(nb_q[gp] - 4'd1) : 8'd0;
      assign aw_id_p[gp]   = aw_sel_p ? wid_p : 4'd0;

      wire w_single_p  = st_wriss[gp];
      wire w_burst_p   = !w_single_p && (st_bww[gp] || st_bwa[gp]) && bw_v_q[gp];
      wire w_queue_p   = !w_single_p && !w_burst_p && qw_act_q[gp];
      wire w_sel_p     = wr_own_oh_q[gp] && (w_single_p || w_burst_p || w_queue_p);
      assign w_v_p[gp] = wr_own_oh_q[gp] &
                         ((w_single_p & can_start_p & ~w_d_q[gp]) |
                          (w_burst_p  & (st_bww[gp] | can_start_p)) |
                          (w_queue_p  & can_start_p & ~qw_w_d_q[gp]));
      assign w_data_p[gp] = w_sel_p ? (w_single_p ? wdata_q[gp]
                                     : w_burst_p  ? bw_d_q[gp] : qw_wdata_q[gp]) : 64'h0;
      assign w_strb_p[gp] = w_sel_p ? (w_single_p ? wstrb_q[gp]
                                     : w_burst_p  ? bw_s_q[gp] : qw_wstrb_q[gp]) : 8'h0;
      assign w_last_p[gp] = w_sel_p ? (w_burst_p ? (bw_i_q[gp] == (nb_q[gp] - 4'd1)) : 1'b1) : 1'b0;

      wire ar_win_p    = (ar_win == PW'(gp));
      wire ar_fsm_p    = st_rdiss[gp];
      wire ar_q_p      = !ar_fsm_p && q_ar_pend[gp];
      wire ar_sel_p    = ar_win_p && (ar_fsm_p || ar_q_p);
      wire [3:0] rid_p = UseIdPool ? (rd_port_has_id_q[gp] ? rd_port_id_q[gp] : rd_low_id) : 4'(gp);
      assign ar_v_p[gp]    = ar_sel_p;
      assign ar_addr_p[gp] = ar_sel_p ? ((ar_fsm_p ? phys_q[gp] : rq_ent_q[gp][0][QE_PHYS +: 64]) & ~64'h7) : 64'h0;
      assign ar_len_p[gp]  = (ar_sel_p && ar_fsm_p) ? 8'(nb_q[gp] - 4'd1) : 8'd0;
      assign ar_id_p[gp]   = ar_sel_p ? rid_p : 4'd0;
    end

    assign aw_drv_v = |aw_v_p;
    assign w_drv_v  = |w_v_p;
    assign w_last   = (|wr_own_oh_q) ? (|w_last_p) : 1'b1;
    assign ar_drv_v = |ar_v_p;
    always_comb begin
      aw_addr = '0; aw_len = 8'd0; aw_id = '0;
      w_data  = '0; w_strb = '0;
      ar_addr = '0; ar_len = 8'd0; ar_id = '0;
      for (int p = 0; p < N; p++) begin
        aw_addr |= aw_addr_p[p];
        aw_len  |= aw_len_p[p];
        aw_id   |= aw_id_p[p];
        w_data  |= w_data_p[p];
        w_strb  |= w_strb_p[p];
        ar_addr |= ar_addr_p[p];
        ar_len  |= ar_len_p[p];
        ar_id   |= ar_id_p[p];
      end
    end

    // A20: aw_addr/w_data/ar_addr are already zeroed on unselected lanes, so
    // drive payload fields directly without wrapping them in if (*_drv_v)
    // (eliminates 73-bit mux broadcast load on aw_drv_v / w_drv_v / ar_drv_v!).
    always_comb begin
      axi_req_o          = '0;
      axi_req_o.aw_valid = aw_drv_v;
      axi_req_o.aw.id    = aw_id;
      axi_req_o.aw.addr  = aw_addr;
      axi_req_o.aw.len   = aw_len;
      axi_req_o.aw.size  = aw_drv_v ? 3'd3 : 3'd0;
      axi_req_o.aw.burst = aw_drv_v ? axi_pkg::BURST_INCR : '0;
      axi_req_o.w_valid  = w_drv_v;
      axi_req_o.w.data   = w_data;
      axi_req_o.w.strb   = w_strb;
      axi_req_o.w.last   = w_drv_v & w_last;
      axi_req_o.ar_valid = ar_drv_v;
      axi_req_o.ar.id    = ar_id;
      axi_req_o.ar.addr  = ar_addr;
      axi_req_o.ar.len   = ar_len;
      axi_req_o.ar.size  = ar_drv_v ? 3'd3 : 3'd0;
      axi_req_o.ar.burst = ar_drv_v ? axi_pkg::BURST_INCR : '0;
      axi_req_o.b_ready  = |st_wrb | |wr_pend_v;
      axi_req_o.r_ready  = |st_rdr | |st_br | |rd_pend_v;
    end

    // ---- write-channel owner grant ------------------------------------
    // Granted to the lowest-index slot needing the channel; held until the
    // owner leaves the AW/W-pending set (reaches S_WR_B or terminal), so a
    // burst's N W beats can never be interleaved by a later AW.  pend and
    // own_pend are computed in-process straight off st_q — routing them
    // through continuous assigns leaves the grant reading stale slot state
    // under some Verilator schedulers (same hazard as the accept classify).
    function automatic logic [N-1:0] f_wr_pend(input logic unused_arg);
      logic [N-1:0] pend;
      for (int p = 0; p < N; p++)
        pend[p] = (st_q[p] == S_WR_ISS) || (st_q[p] == S_BW_AW) ||
                  (st_q[p] == S_BW_W) || qw_act_q[p] ||
                  ((MemOutstPerPort > 1) && (rq_cnt_q[p] != 0) &&
                   rq_ent_q[p][0][QE_WE] && (rd_inf_q[p] == 0) &&
                   (wr_inf_q[p] < QD) && !flush_i);
      return pend & {N{~unused_arg | unused_arg}};
    endfunction

    wire [N-1:0] wr_pend_w = f_wr_pend(1'b0);
    wire [N-1:0] wr_pend_oh_w;
    for (genvar gp = 0; gp < N; gp++) begin : g_wr_pend_oh
      if (gp == 0) begin : g_p0
        assign wr_pend_oh_w[gp] = wr_pend_w[0];
      end else begin : g_pn
        assign wr_pend_oh_w[gp] = wr_pend_w[gp] & ~(|wr_pend_w[gp-1:0]);
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        wr_own_v_q  <= 1'b0;
        wr_own_oh_q <= '0;
      end else if (!wr_own_v_q) begin
        wr_own_v_q  <= |wr_pend_w;
        wr_own_oh_q <= wr_pend_oh_w;
      end else if (!(|(wr_own_oh_q & wr_pend_w))) begin
        wr_own_v_q  <= 1'b0;
        wr_own_oh_q <= '0;
      end
    end

    // ---- Wave-32 B2: AXI-ID pool alloc/release ------------------------
    // A port reserves a read id on its read-AR OFFER and a write id on its
    // write-AW OFFER — the first cycle the channel valid is driven, not the
    // handshake — so a stalled offer keeps its id pinned even if a lower id
    // retires underneath it.  The id is reused for every further request
    // while the direction still has work in flight — queued single-beats
    // via rd_inf_q/wr_inf_q, CS-7 mid-issue via qw_act_q, FSM bursts via
    // their collect/issue states.  The id is released only after a full
    // cycle with no in-flight work AND no same-cycle AR/AW offer, so a
    // request that retires the last beat and immediately re-arms the port
    // keeps the id checked out.  Committed AXI work is never flushed (the
    // FSM and CS-7 collectors ignore flush once on the wire), so every
    // checked out id always drains back through its own R/B responses —
    // flush_i needs no special pool handling and a late response can never
    // be re-routed to a different port's id.
    // H-PT2: row-local per-port & per-ID pool flops (eliminates dynamic LHS demux
    // rd_id_busy_q[rd_low_id] / rd_id_busy_q[rd_port_id_q[p]] inside N-port loop!)
    wire [N-1:0] rd_id_alloc_w, rd_id_free_w;
    wire [N-1:0] wr_id_alloc_w, wr_id_free_w;
    for (genvar gp = 0; gp < N; gp++) begin : g_id_port
      // Offer (not handshake) predicates: rd_claim is this port winning the
      // AR drive this cycle; wr_claim is this port owning AW and driving a
      // valid AW.  Reserving on the offer pins the id for the whole stall.
      wire rd_claim = (ar_win == PW'(gp));
      wire wr_claim = wr_own_is[gp] && aw_drv_v;
      assign rd_id_alloc_w[gp] = UseIdPool && rd_claim && !rd_port_has_id_q[gp];
      assign rd_id_free_w[gp]  = UseIdPool && !rd_claim &&
                                 rd_port_has_id_q[gp] && (rd_inf_q[gp] == 0) &&
                                 (st_q[gp] != S_RD_ISS) && (st_q[gp] != S_RD_R) && (st_q[gp] != S_B_R);
      assign wr_id_alloc_w[gp] = UseIdPool && wr_claim && !wr_port_has_id_q[gp];
      assign wr_id_free_w[gp]  = UseIdPool && !wr_claim &&
                                 wr_port_has_id_q[gp] && (wr_inf_q[gp] == 0) && !qw_act_q[gp] &&
                                 (st_q[gp] != S_WR_ISS) && (st_q[gp] != S_BW_AW) &&
                                 (st_q[gp] != S_BW_W) && (st_q[gp] != S_WR_B);
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          rd_port_has_id_q[gp] <= 1'b0;
          rd_port_id_q[gp]     <= '0;
          wr_port_has_id_q[gp] <= 1'b0;
          wr_port_id_q[gp]     <= '0;
        end else if (UseIdPool) begin
          if (rd_claim) begin
            if (!rd_port_has_id_q[gp]) rd_port_id_q[gp] <= rd_low_id;
            rd_port_has_id_q[gp] <= 1'b1;
          end else if (rd_id_free_w[gp]) begin
            rd_port_has_id_q[gp] <= 1'b0;
          end
          if (wr_claim) begin
            if (!wr_port_has_id_q[gp]) wr_port_id_q[gp] <= wr_low_id;
            wr_port_has_id_q[gp] <= 1'b1;
          end else if (wr_id_free_w[gp]) begin
            wr_port_has_id_q[gp] <= 1'b0;
          end
        end
      end
    end
    for (genvar gid = 0; gid < 16; gid++) begin : g_id_busy
      logic [N-1:0] rd_rel_match, wr_rel_match;
      for (genvar gp = 0; gp < N; gp++) begin : g_rel_m
        assign rd_rel_match[gp] = rd_id_free_w[gp] && (rd_port_id_q[gp] == 4'(gid));
        assign wr_rel_match[gp] = wr_id_free_w[gp] && (wr_port_id_q[gp] == 4'(gid));
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          rd_id_busy_q[gid] <= 1'b0;
          wr_id_busy_q[gid] <= 1'b0;
        end else if (UseIdPool) begin
          if ((|rd_id_alloc_w) && (rd_low_id == 4'(gid))) rd_id_busy_q[gid] <= 1'b1;
          else if (|rd_rel_match)                         rd_id_busy_q[gid] <= 1'b0;
          if ((|wr_id_alloc_w) && (wr_low_id == 4'(gid))) wr_id_busy_q[gid] <= 1'b1;
          else if (|wr_rel_match)                         wr_id_busy_q[gid] <= 1'b0;
        end
      end
    end

    // ---- shared SRAM port: record carve + vertex cache ----------------
    // Owner grant: lowest-index slot waiting in S_SWR/S_SRD/S_CBR/S_CBW
    // takes the port; held until that slot reaches a terminal state
    // (S_DONE for singles + write bursts, S_CBD for read bursts, which
    // emit all N responses inline and need no trailing S_DONE pulse).
    assign own_done_v = |(own_is & (st_done | st_cbd));
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) sram_own_q <= OWN_NONE;
      else if (sram_own_q == OWN_NONE) begin
        if (carve_drv_v) sram_own_q <= carve_drv;
      end else if (own_done_v) begin
        sram_own_q <= OWN_NONE;
      end
    end

    // SRAM drive view of the owning slot (fields are stable regs).  For a
    // burst the beat offset is added to the carve base index: S_CBR issues
    // read beat bc_q, S_CBW writes the skid beat bw_i_q; singles use beat 0
    // (plain cidx_q).  bank = index[12], word = index[11:0] — the same
    // 4096-word bank split the singles use, so a burst crossing a bank
    // boundary simply increments the bank bit.
    always_comb begin
      logic [13:0] bidx;
      logic [3:0]  boff;
      sram_addr = '0; sram_wdata = '0; sram_be = '0;
      sram_bank = 1'b0; sram_vtx = 1'b0;
      sram_req  = 1'b0; sram_we = 1'b0;
      boff = 4'd0; bidx = '0;
      for (int p = N-1; p >= 0; p--) begin
        if (own_is[p]) begin
          boff       = st_cbr[p] ? bc_q[p] : (st_cbw[p] ? bw_i_q[p] : 4'd0);
          bidx       = {1'b0, vtxf_q[p] ? voff13_q[p] : roff13_q[p]} + {10'b0, boff};
          sram_addr  = bidx[11:0];
          sram_bank  = bidx[12];
          sram_wdata = st_cbw[p] ? bw_d_q[p] : wdata_q[p];
          sram_be    = st_cbw[p] ? bw_s_q[p] : wstrb_q[p];
          sram_vtx   = vtxf_q[p];
        end
      end
      sram_req = |(own_is & (st_sramrd | st_sramwr));
      sram_we  = |(own_is & st_sramwr);
    end

    assign sram_rdata = sram_bank ? sram_rdata_b[1] : sram_rdata_b[0];
    // SramEn==0 (Seam-3 channel 1): no carve banks — the cluster routes
    // every carve-window request to channel 0, so this slice never sees
    // one; the rdata ties keep the read mux defined.
    if (SramEn) begin : g_sram_on
      for (genvar b = 0; b < 2; b++) begin : g_recstore
        tc_sram #(.NumWords(4096), .DataWidth(64), .NumPorts(1),
                  .SimInit("none")) i_recstore (
          .clk_i, .rst_ni,
          .req_i(sram_req && !sram_vtx && (sram_bank == 1'(b))),
          .we_i(sram_we), .addr_i(sram_addr),
          .wdata_i(sram_wdata), .be_i(sram_be),
          .rdata_o(sram_rdata_b[b]));
      end

      // TP5 vertex-cache store: parallel tc_sram array, same timing.
      for (genvar b = 0; b < 2; b++) begin : g_vtxstore
        if (b < VTX_BANKS) begin : g_vtxbank
          tc_sram #(.NumWords(4096), .DataWidth(64), .NumPorts(1),
                    .SimInit("none")) i_vtxstore (
            .clk_i, .rst_ni,
            .req_i(sram_req && sram_vtx && (sram_bank == 1'(b))),
            .we_i(sram_we), .addr_i(sram_addr),
            .wdata_i(sram_wdata), .be_i(sram_be),
            .rdata_o(vtx_rdata_b[b]));
        end else begin : g_vtxbank_off
          assign vtx_rdata_b[b] = 64'h0;
        end
      end
    end else begin : g_sram_off
      for (genvar b = 0; b < 2; b++) begin : g_sram_off_b
        assign sram_rdata_b[b] = 64'h0;
        assign vtx_rdata_b[b]  = 64'h0;
      end
    end

    // ---- fault counter (H-PT6 4-LUT popcount + 16-bit split carry, <16 FO4) ----
    wire [5:0]  flt_pop_w = g6lc_apu_bitops_pkg::f_pop32(32'(fault_v));
    wire [16:0] flt_lo_w  = {1'b0, fault_q[15:0]} + {11'd0, flt_pop_w};
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) fault_q <= '0;
      else         fault_q <= {fault_q[31:16] + {15'd0, flt_lo_w[16]}, flt_lo_w[15:0]};
    end

    logic unused;
    assign unused = testmode_i;

    `ifndef SYNTHESIS
    initial begin
      if (VtxCacheEntries * g6lc_apu_pkg::APU_VTX_ENTRY_WORDS > 8192)
        $fatal(1, "APU APMEM: VtxCacheEntries=%0d exceeds the 8192-word vertex store (max %0d)",
               VtxCacheEntries, 8192 / g6lc_apu_pkg::APU_VTX_ENTRY_WORDS);
    end
    // Per-port protocol: rsp_valid_o[p] is a single-cycle pulse only —
    // a slot in S_DONE/S_CLS must reach S_IDLE (rsp off) next cycle.
    for (genvar p = 0; p < N; p++) begin : g_assert
      assert property (@(posedge clk_i) disable iff (!rst_ni)
        (st_q[p] == S_DONE || st_q[p] == S_CLS) |=> !rsp_valid_o[p])
        else $fatal(1, "APU APMEM: slot %0d rsp pulse wider than one cycle", p);
    end
    `endif
  end

  // pragma translate_off
  // Module-scope protocol checks for the repaired offer/hold ownership —
  // a sampled AXI offer is irrevocable, so a stalled channel offer must be
  // held stable (payload and valid), never withdrawn, until accepted.
  assert property (@(posedge clk_i) disable iff (!rst_ni)
    axi_req_o.ar_valid && !axi_rsp_i.ar_ready |=>
    axi_req_o.ar_valid && $stable(axi_req_o.ar))
    else $fatal(1, "APU APMEM: stalled AR offer not held");
  assert property (@(posedge clk_i) disable iff (!rst_ni)
    axi_req_o.aw_valid && !axi_rsp_i.aw_ready |=>
    axi_req_o.aw_valid && $stable(axi_req_o.aw))
    else $fatal(1, "APU APMEM: stalled AW offer not held");
  assert property (@(posedge clk_i) disable iff (!rst_ni)
    axi_req_o.w_valid && !axi_rsp_i.w_ready |=>
    axi_req_o.w_valid && $stable(axi_req_o.w))
    else $fatal(1, "APU APMEM: stalled W offer not held");
  // pragma translate_on
endmodule
