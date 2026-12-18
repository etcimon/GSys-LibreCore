// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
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
// request is dropped without a response; an AXI transaction whose AW,
// W or AR beat was already accepted always runs to completion (B/R)
// and its response is still delivered.  `outstanding_o` marks an
// accepted request not yet answered; `idle_o` is high only with no
// request and no transaction in flight.
//
// Priority: port index 0 is highest (pub > vq > ctl > pump > sh with
// the g6lc_apu_mp_pkg localparams).
//
// Timing impact: classification and grant are combinational on
// req_valid_i (one priority-encoded mux, two window compares); the AXI
// channels are registered-state driven, no new long path.  Single
// outstanding keeps the FSM small; the 5:1 request mux is the widest
// cone.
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
  parameter bit          SlotsEn       = 1'b0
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

    // classification (combinational on the granted request)
    logic [63:0] sel_phys;
    logic        sel_in, sel_align;
    assign sel_align = sel_req.addr[1:0] == 2'b00;
    always_comb begin
      if (sel_req.dom) begin
        sel_in   = sel_req.addr < ap_bytes_i;
        sel_phys = ap_base_i + sel_req.addr;
      end else begin
        sel_in   = (sel_req.addr >= guest_base_i) &&
                   (sel_req.addr - guest_base_i < guest_bytes_i);
        sel_phys = sel_req.addr;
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
    assign isrec_w = rec_en_i && sel_req.dom && (sel_req.addr[63:32] == rec_base_i[63:32]) &&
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
    assign isvtx_w = vtx_en_i && (VtxCacheEntries != 0) && sel_req.dom &&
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

    // AXI channel drivers
    always_comb begin
      axi_req_o = '0;
      if (state_q == StWrIssue) begin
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
      if (state_q == StRdIssue && !ar_done_q) begin
        axi_req_o.ar_valid = 1'b1;
        axi_req_o.ar.id    = '0;
        axi_req_o.ar.addr  = phys_q & ~64'h7;
        axi_req_o.ar.len   = 8'd0;
        axi_req_o.ar.size  = 3'd3;
        axi_req_o.ar.burst = axi_pkg::BURST_INCR;
      end
      if (state_q == StRdR) axi_req_o.r_ready = 1'b1;
    end

    // a flush may only drop a request before any AXI beat left
    logic issued;
    assign issued = aw_done_q | w_done_q | ar_done_q;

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
            if (axi_rsp_i.aw_ready && !aw_done_q) aw_done_q <= 1'b1;
            if (axi_rsp_i.w_ready  && !w_done_q)  w_done_q  <= 1'b1;
            // a flush may drop the request only while nothing is on
            // the wire: `issued` is registered, so the acceptance of
            // an AW/W beat this cycle must veto the drop as well —
            // otherwise a flush arriving together with the ready
            // would strand an accepted beat (AW without W, or a
            // transaction whose B/R is never consumed).
            if (flush_i && !issued &&
                !axi_rsp_i.aw_ready && !axi_rsp_i.w_ready) begin
              // never issued: drop silently, no response
              state_q <= StIdle;
              out_q   <= 1'b0;
            end else if ((aw_done_q || axi_rsp_i.aw_ready) &&
                         (w_done_q  || axi_rsp_i.w_ready)) begin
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
            if (axi_rsp_i.ar_ready) ar_done_q <= 1'b1;
            // same flush/accept race as StWrIssue: an AR accepted this
            // cycle vetoes the drop and the read completes normally
            if (flush_i && !issued && !axi_rsp_i.ar_ready) begin
              state_q <= StIdle;
              out_q   <= 1'b0;
            end else if (axi_rsp_i.ar_ready) begin
              state_q <= StRdR;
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
    for (genvar b = 0; b < 2; b++) begin : g_recstore
      tc_sram #(.NumWords(4096), .DataWidth(64), .NumPorts(1),
                .SimInit("none")) i_recstore (
        .clk_i, .rst_ni,
        .req_i(sram_req && !vtx_q && (rec_idx_q[12] == 1'(b))),
        .we_i(sram_we), .addr_i(sram_addr),
        .wdata_i(sram_wdata), .be_i(sram_be),
        .rdata_o(sram_rdata_b[b]));
    end

    // ---- TP5 vertex cache: VTX_BANKS x 4096x64b tc_sram banks covering
    // the VTX_WORDS-word window ([vtx_base_i, +VTX_BYTES)).  Bank = the
    // 4096-word block of vtx_idx_q (bit 12); word = vtx_idx_q[11:0].
    // VtxCacheEntries==0 -> VTX_BANKS==0 -> no cells, isvtx_w never
    // matches, bit-identical to pre-TP5.
    assign vsram_addr = vtx_idx_q[11:0];
    assign vsram_rdata = (VTX_BANKS <= 1) ? vtx_rdata_b[0]
                         : (vtx_idx_q[12] ? vtx_rdata_b[1]
                                          : vtx_rdata_b[0]);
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
    localparam logic [3:0] OWN_NONE = 4'(N);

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
    logic [63:0] phys_q  [N];
    logic [63:0] wdata_q [N];
    logic [7:0]  wstrb_q [N];
    logic [12:0] cidx_q  [N];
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

    // ---- shared status vectors (bit p = slot p) ----------------------
    logic [N-1:0] st_idle, st_wriss, st_rdiss, st_wrb, st_rdr;
    logic [N-1:0] st_swr, st_srd, st_scp, st_done, busy_v, fault_v;
    logic [N-1:0] st_br, st_bwa, st_bww, st_cbr, st_cbw, st_cbd;
    logic [N-1:0] st_sramrd, st_sramwr;   // per-slot tc_sram read/write active
    logic [N-1:0] own_is;

    // ---- channel/sram drive view of the selected slots ---------------
    logic [63:0] aw_addr, w_data;
    logic [7:0]  aw_len, w_strb;
    logic [3:0]  aw_id;
    logic        aw_drv_v, w_drv_v, w_last;
    logic [63:0] ar_addr;
    logic [7:0]  ar_len;
    logic        ar_drv_v;
    logic [11:0] sram_addr;
    logic [63:0] sram_wdata;
    logic [7:0]  sram_be;
    logic        sram_bank, sram_vtx;
    logic        sram_req, sram_we;
    logic [3:0]  sram_own_q;
    logic        own_done_v;
    // AXI write-channel owner: W carries no ID, so AW-issue order must equal
    // W-beat order.  One slot owns the channel from AW accept through its
    // last W beat; singles hold it ~1 beat, bursts N.  B responses (which
    // do carry ID) trail independently in S_WR_B.
    logic [3:0]  wr_own_q;
    logic [N-1:0] wr_own_is;
    logic [63:0] sram_rdata, sram_rdata_b [1:0];
    logic [63:0] vtx_rdata_b [1:0];
    logic [31:0] fault_q;

    function automatic logic [3:0] lowest_set(input logic [N-1:0] v);
      logic [3:0] r;
      r = OWN_NONE;
      for (int unsigned i = 0; i < N; i++)
        if (v[i] && (r == OWN_NONE)) r = 4'(i);
      return r;
    endfunction

    wire [3:0] rd_drv    = lowest_set(st_rdiss);
    // carve bursts compete for the shared SRAM port alongside the singles
    wire [3:0] carve_drv = lowest_set(st_swr | st_srd | st_cbr | st_cbw);
    wire       carve_drv_v = |(st_swr | st_srd | st_cbr | st_cbw);

    assign outstanding_o = |busy_v;
    assign idle_o        = ~|busy_v;
    assign fault_cnt_o   = fault_q;

    // ---- per-port slot: classification, port wiring, FSM -------------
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
      // Classification is computed inside always_ff (blocking temps cl_*).
      // Continuous/always_comb cones reading this unpacked-array port do not
      // settle under Verilator (dom reads 1 in always_ff, 0 in comb logic),
      // so the accept path decodes rq_v bit-slices in-process instead.
      logic        cl_clsok, cl_isrec, cl_isvtx;
      logic [63:0] cl_phys;
      logic [31:0] cl_roff, cl_voff;
      logic [12:0] cl_cidx;
      logic [1:0]  cl_carve;
      logic [3:0]  cl_beats, cl_nb;
      logic        cl_burstok;   // carve burst stays inside its carve window
      logic        cf_q;   // registered classify-fault pulse (feeds fault_v)

      // status vectors
      assign st_idle[p]  = (st_q[p] == S_IDLE);
      assign st_wriss[p] = (st_q[p] == S_WR_ISS);
      assign st_rdiss[p] = (st_q[p] == S_RD_ISS);
      assign st_wrb[p]   = (st_q[p] == S_WR_B);
      assign st_rdr[p]   = (st_q[p] == S_RD_R);
      assign st_swr[p]   = (st_q[p] == S_SWR);
      assign st_srd[p]   = (st_q[p] == S_SRD);
      assign st_scp[p]   = (st_q[p] == S_SCP);
      assign st_done[p]  = (st_q[p] == S_DONE);
      assign st_br[p]    = (st_q[p] == S_B_R);
      assign st_bwa[p]   = (st_q[p] == S_BW_AW);
      assign st_bww[p]   = (st_q[p] == S_BW_W);
      assign st_cbr[p]   = (st_q[p] == S_CBR);
      assign st_cbw[p]   = (st_q[p] == S_CBW);
      assign st_cbd[p]   = (st_q[p] == S_CBD);
      assign busy_v[p]   = (st_q[p] != S_IDLE);
      assign own_is[p]   = (sram_own_q == 4'(p));
      assign wr_own_is[p]= (wr_own_q == 4'(p));

      // §14.1 write-burst beat accept: the slot owns the write channel, the
      // skid is empty and beats remain.  req_ready becomes a per-beat strobe.
      // bw_acc is a wire for the req_ready_o output; the S_BW_W capture below
      // recomputes the same condition in-process so it never samples a stale
      // comb value.
      wire bw_acc = st_bww[p] && wr_own_is[p] && !bw_v_q[p] &&
                    (bw_n_q[p] < nb_q[p]);

      // Burst-read inline response: while S_B_R captures beat bc_q, the
      // matching AXI R beat (this cycle) is forwarded as one rsp_valid
      // pulse.  last tracks the final beat; err folds resp and last-flag.
      wire b_rsp_now  = (st_q[p] == S_B_R) && axi_rsp_i.r_valid &&
                        (axi_rsp_i.r.id == 4'(p));
      wire b_last_exp = (bc_q[p] == (nb_q[p] - 4'd1));
      wire b_err_now  = b_rsp_now &&
                        ((axi_rsp_i.r.resp != axi_pkg::RESP_OKAY) ||
                         (b_last_exp != axi_rsp_i.r.last));

      // ---- carve bursts (§14.1) -------------------------------------
      // Read burst (S_CBR): beat bc_q is issued to tc_sram this cycle while
      // beat bc_q-1's registered rdata is captured as one rsp pulse.  The
      // capture must select the bank of the CAPTURED beat (bc_q-1), which
      // can differ from the issue beat's bank at a 4096-word crossing.
      wire [13:0] cb_cap_idx  = {1'b0, cidx_q[p]} + {10'b0, bc_q[p] - 4'd1};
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

      // requester port.  req_ready is a per-beat strobe during a write
      // burst (bw_acc for AXI, cbw_acc for carve).  Once AW is on the wire
      // the burst is committed, so bw_acc deliberately ignores flush_i —
      // only S_BW_AW (pre-AW) may drop.  A carve write burst is committed
      // once it owns the SRAM port.
      assign req_ready_o[p]  = (st_idle[p] && !flush_i) || bw_acc || cbw_acc;
      assign rsp_valid_o[p]  = (st_q[p] == S_DONE) || (st_q[p] == S_CLS) ||
                               b_rsp_now || cb_rsp_now;
      assign rsp_o[p].rdata  = b_rsp_now ? axi_rsp_i.r.data
                            : cb_rsp_now ? cb_rdata
                            : (err_q[p] ? 64'h0 : rdata_q[p]);
      assign rsp_o[p].err    = b_rsp_now ? b_err_now
                            : cb_rsp_now ? 1'b0 : err_q[p];
      assign rsp_o[p].last   = b_rsp_now ? b_last_exp
                            : cb_rsp_now ? cb_last : 1'b1;

      // fault events this cycle (shared counter below)
      assign fault_v[p] =
          cf_q || b_err_now ||
          (st_q[p] == S_WR_B && axi_rsp_i.b_valid &&
           axi_rsp_i.b.id == 4'(p) &&
           axi_rsp_i.b.resp != axi_pkg::RESP_OKAY) ||
          (st_q[p] == S_RD_R && axi_rsp_i.r_valid &&
           axi_rsp_i.r.id == 4'(p) &&
           (axi_rsp_i.r.resp != axi_pkg::RESP_OKAY || !axi_rsp_i.r.last));

      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          st_q[p]    <= S_IDLE;
          phys_q[p]  <= '0;
          wdata_q[p] <= '0;
          wstrb_q[p] <= '0;
          cidx_q[p]  <= '0;
          nb_q[p]    <= 4'd1;
          bc_q[p]    <= 4'd0;
          vtxf_q[p]  <= 1'b0;
          aw_d_q[p]  <= 1'b0;
          w_d_q[p]   <= 1'b0;
          rdata_q[p] <= '0;
          err_q[p]   <= 1'b0;
          cf_q       <= 1'b0;
          bw_v_q[p]  <= 1'b0;
          bw_d_q[p]  <= '0;
          bw_s_q[p]  <= '0;
          bw_i_q[p]  <= '0;
          bw_n_q[p]  <= '0;
          bw_m_q[p]  <= '0;
        end else begin
          cf_q <= 1'b0;
          if (st_q[p] == S_IDLE && req_valid_i[p] && !flush_i) begin
            cl_phys  = rq_v[RQ_DOM]
                         ? (ap_base_i + rq_v[RQ_ADDR -: 64])
                         : rq_v[RQ_ADDR -: 64];
            cl_clsok = (rq_v[RQ_ADDR -: 64][1:0] == 2'b00) &&
                (rq_v[RQ_DOM]
                   ? (rq_v[RQ_ADDR -: 64] < ap_bytes_i)
                   : ((rq_v[RQ_ADDR -: 64] >= guest_base_i) &&
                      (rq_v[RQ_ADDR -: 64] - guest_base_i < guest_bytes_i)));
            cl_roff  = rq_v[RQ_ADDR -: 64][31:0] - rec_base_i[31:0];
            cl_voff  = rq_v[RQ_ADDR -: 64][31:0] - vtx_base_i[31:0];
            cl_isrec = rec_en_i && rq_v[RQ_DOM] &&
                (rq_v[RQ_ADDR -: 64][63:32] == rec_base_i[63:32]) &&
                (rq_v[RQ_ADDR -: 64][31:0] >= rec_base_i[31:0]) &&
                (cl_roff < 32'(g6lc_apu_pkg::APU_REC_CARVE_BYTES));
            cl_isvtx = vtx_en_i && (VtxCacheEntries != 0) && rq_v[RQ_DOM] &&
                (rq_v[RQ_ADDR -: 64][63:32] == vtx_base_i[63:32]) &&
                (rq_v[RQ_ADDR -: 64][31:0] >= vtx_base_i[31:0]) &&
                (cl_voff < VTX_BYTES[31:0]);
            cl_carve = cl_isrec ? 2'd1 : (cl_isvtx ? 2'd2 : 2'd0);
            cl_cidx  = cl_isvtx ? cl_voff[15:3] : cl_roff[15:3];
            // §14.1: beats==0/1 is a single beat; >=2 is a burst.  AXI
            // reads take S_B_R and AXI writes take S_BW_AW/S_BW_W; carve
            // bursts take S_CBR/S_CBW.  A carve burst must stay inside its
            // carve window — the last beat's byte offset is checked, not
            // just the base, so a run cannot spill into the next carve.
            cl_beats = rq_v[RQ_BEATS -: 4];
            cl_nb    = (cl_beats < 4'd2) ? 4'd1 : cl_beats;
            cl_burstok = (cl_carve == 2'd0) ||
                ((cl_carve == 2'd1)
                   ? (64'(cl_roff) + 64'(cl_nb - 4'd1) * 64'd8 <
                      64'(g6lc_apu_pkg::APU_REC_CARVE_BYTES))
                   : (64'(cl_voff) + 64'(cl_nb - 4'd1) * 64'd8 < VTX_BYTES));
            phys_q[p]  <= cl_phys;
            wdata_q[p] <= rq_v[RQ_WDATA -: 64];
            wstrb_q[p] <= rq_v[7:0];
            cidx_q[p]  <= cl_cidx;
            nb_q[p]    <= cl_nb;
            bc_q[p]    <= 4'd0;
            vtxf_q[p]  <= (cl_carve == 2'd2);
            aw_d_q[p]  <= 1'b0;
            w_d_q[p]   <= 1'b0;
            rdata_q[p] <= '0;
            // write-burst skid: beat 0 (present at this accept) is staged
            // here for both AXI (S_BW_W) and carve (S_CBW) write bursts;
            // beats 1..N-1 stream in via req_ready.  Carve reads need no
            // skid — their beats come back on the SRAM read data path.
            bw_v_q[p]  <= (cl_nb > 4'd1) && rq_v[RQ_WE];
            bw_d_q[p]  <= rq_v[RQ_WDATA -: 64];
            bw_s_q[p]  <= rq_v[7:0];
            bw_i_q[p]  <= '0;
            bw_n_q[p]  <= 4'd1;
            bw_m_q[p]  <= '0;
            if (!cl_clsok || !cl_burstok) begin
              // classify fault, or a carve burst running past its window
              err_q[p] <= 1'b1;
              st_q[p]  <= S_CLS;
              cf_q     <= 1'b1;
            end else begin
              err_q[p] <= 1'b0;
              if (cl_carve != 2'd0) begin
                if (rq_v[RQ_WE])
                  st_q[p] <= (cl_nb > 4'd1) ? S_CBW : S_SWR;
                else
                  st_q[p] <= (cl_nb > 4'd1) ? S_CBR : S_SRD;
              end else if (rq_v[RQ_WE])
                st_q[p] <= (cl_nb > 4'd1) ? S_BW_AW : S_WR_ISS;
              else
                st_q[p] <= S_RD_ISS;   // S_RD_ISS issues len=nb-1; ->S_B_R if nb>1
            end
          end else begin
            unique case (st_q[p])
              S_WR_ISS: begin
                // write-channel owner drives AW+W; W order = AW order
                // because only one slot owns the channel at a time.
                if (wr_own_is[p]) begin
                  if (axi_rsp_i.aw_ready && !aw_d_q[p]) aw_d_q[p] <= 1'b1;
                  if (axi_rsp_i.w_ready  && !w_d_q[p])  w_d_q[p]  <= 1'b1;
                end
                // flush drops only while nothing reached the wire; an
                // AW/W accepted this cycle vetoes the drop.
                if (flush_i && !aw_d_q[p] && !w_d_q[p] &&
                    !(wr_own_is[p] &&
                      (axi_rsp_i.aw_ready || axi_rsp_i.w_ready))) begin
                  st_q[p] <= S_IDLE;
                end else if ((aw_d_q[p] || (wr_own_is[p] && axi_rsp_i.aw_ready)) &&
                             (w_d_q[p]  || (wr_own_is[p] && axi_rsp_i.w_ready))) begin
                  st_q[p] <= S_WR_B;
                end
              end
              S_WR_B: begin
                if (axi_rsp_i.b_valid && axi_rsp_i.b.id == 4'(p)) begin
                  if (axi_rsp_i.b.resp != axi_pkg::RESP_OKAY)
                    err_q[p] <= 1'b1;
                  st_q[p] <= S_DONE;
                end
              end
              S_RD_ISS: begin
                if (rd_drv == 4'(p) && axi_rsp_i.ar_ready) begin
                  // AR carried len=nb_q-1: a burst read (nb>1) collects
                  // N R beats in S_B_R; a single beat uses S_RD_R.
                  st_q[p] <= (nb_q[p] > 4'd1) ? S_B_R : S_RD_R;
                end else if (flush_i &&
                             !(rd_drv == 4'(p) && axi_rsp_i.ar_ready)) begin
                  st_q[p] <= S_IDLE;
                end
              end
              S_RD_R: begin
                if (axi_rsp_i.r_valid && axi_rsp_i.r.id == 4'(p)) begin
                  rdata_q[p] <= axi_rsp_i.r.data;
                  if (axi_rsp_i.r.resp != axi_pkg::RESP_OKAY || !axi_rsp_i.r.last)
                    err_q[p] <= 1'b1;
                  st_q[p] <= S_DONE;
                end
              end
              // §14.1 burst read: each accepted R beat is forwarded as one
              // rsp_valid (b_rsp_now); bc_q tracks the beat, last flags
              // the final one.  Exit on r.last OR the counted last beat so
              // a protocol-violating early/late last cannot hang the slot;
              // resp/last faults are counted via fault_v (b_err_now).
              S_B_R: begin
                if (axi_rsp_i.r_valid && axi_rsp_i.r.id == 4'(p)) begin
                  if (axi_rsp_i.r.last || bc_q[p] == nb_q[p] - 4'd1)
                    st_q[p] <= S_IDLE;
                  else
                    bc_q[p] <= bc_q[p] + 4'd1;
                end
              end
              // §14.1 write burst.  S_BW_AW waits for the write-channel
              // owner then issues AW(len=N-1); a flush before AW reaches
              // the wire drops the whole burst.  S_BW_W is committed (AW
              // is out) so flush is ignored — beats stream in on req_ready
              // and out on W until the last beat, then S_WR_B awaits B.
              S_BW_AW: begin
                if (wr_own_is[p] && axi_rsp_i.aw_ready) begin
                  st_q[p] <= S_BW_W;
                end else if (flush_i) begin
                  st_q[p] <= S_IDLE;
                end
              end
              S_BW_W: begin
                // capture the next requester beat into the skid.  The accept
                // condition is computed in-process off wr_own_q/bw_* regs —
                // never the bw_acc wire — so no stale comb is sampled.
                if (req_valid_i[p] && (wr_own_q == 4'(p)) &&
                    !bw_v_q[p] && (bw_n_q[p] < nb_q[p])) begin
                  bw_d_q[p] <= rq_v[RQ_WDATA -: 64];
                  bw_s_q[p] <= rq_v[7:0];
                  bw_i_q[p] <= bw_n_q[p];
                  bw_v_q[p] <= 1'b1;
                  bw_n_q[p] <= bw_n_q[p] + 4'd1;
                end
                // send the skid head on AXI W; last beat -> await B
                if ((wr_own_q == 4'(p)) && bw_v_q[p] && axi_rsp_i.w_ready) begin
                  bw_v_q[p] <= 1'b0;
                  bw_m_q[p] <= bw_m_q[p] + 4'd1;
                  if (bw_i_q[p] == nb_q[p] - 4'd1)
                    st_q[p] <= S_WR_B;
                end
              end
              // carve fast-path: wait for the shared SRAM owner, then
              // run the same 1-cycle write / issue+capture read timing
              // as the single-FSM StSram* states.
              S_SWR: if (sram_own_q == 4'(p)) st_q[p] <= S_DONE;
              S_SRD: if (sram_own_q == 4'(p)) st_q[p] <= S_SCP;
              S_SCP: if (sram_own_q == 4'(p)) begin
                       rdata_q[p] <= vtxf_q[p]
                           ? ((VTX_BANKS <= 1) ? vtx_rdata_b[0]
                              : (cidx_q[p][12] ? vtx_rdata_b[1] : vtx_rdata_b[0]))
                           : (cidx_q[p][12] ? sram_rdata_b[1] : sram_rdata_b[0]);
                       st_q[p] <= S_DONE;
                     end
              // §14.1 carve read burst: once the slot owns the SRAM port,
              // each cycle issues read beat bc_q (st_sramrd) while beat
              // bc_q-1's registered rdata is captured as one rsp pulse
              // (cb_rsp_now).  bc_q runs 0..nb_q — nb_q+1 cycles, nb_q
              // issues and nb_q responses — then S_CBD releases the port
              // with no extra response (all N already went out inline).
              S_CBR: if (own_is[p]) begin
                       bc_q[p] <= bc_q[p] + 4'd1;
                       if (bc_q[p] == nb_q[p]) st_q[p] <= S_CBD;
                     end
              // §14.1 carve write burst: the skid drains one beat per cycle
              // into tc_sram (a write commits unconditionally, no ready), so
              // a new requester beat is accepted whenever one remains —
              // req_ready stays a per-beat strobe.  The last written beat
              // drops to S_DONE for the single completion rsp.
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
                         st_q[p] <= S_DONE;
                     end
              // carve read burst finished: release the SRAM owner, no rsp
              S_CBD: st_q[p] <= S_IDLE;
              // S_CLS / S_DONE: one-cycle response pulse, then idle
              default: st_q[p] <= S_IDLE;
            endcase
          end
        end
      end
    end

    // ---- AXI channel drivers ------------------------------------------
    // AW+W are driven by the write-channel owner wr_own_q (W has no ID, so
    // AW-issue order must equal W-beat order — one owner at a time).  AW is
    // issued by an owner in S_WR_ISS (single, len=0) or S_BW_AW (burst,
    // len=N-1); W carries the single beat's wdata_q or the burst skid head.
    always_comb begin
      aw_addr = '0; aw_len = 8'd0; aw_id = '0; aw_drv_v = 1'b0;
      w_data = '0; w_strb = '0; w_last = 1'b1; w_drv_v = 1'b0;
      for (int p = N-1; p >= 0; p--) begin
        if (wr_own_is[p] && (st_wriss[p] || st_bwa[p])) begin
          aw_addr  = phys_q[p] & ~64'h7;
          aw_len   = st_bwa[p] ? 8'(nb_q[p] - 4'd1) : 8'd0;
          aw_id    = 4'(p);
          aw_drv_v = 1'b1;
        end
        if (wr_own_is[p] && st_wriss[p]) begin
          w_data  = wdata_q[p];
          w_strb  = wstrb_q[p];
          w_last  = 1'b1;
          w_drv_v = 1'b1;
        end else if (wr_own_is[p] && st_bww[p] && bw_v_q[p]) begin
          w_data  = bw_d_q[p];
          w_strb  = bw_s_q[p];
          w_last  = (bw_i_q[p] == (nb_q[p] - 4'd1));
          w_drv_v = 1'b1;
        end
      end
      ar_addr = '0; ar_len = 8'd0; ar_drv_v = 1'b0;
      for (int p = N-1; p >= 0; p--) begin
        if (st_rdiss[p]) begin
          ar_addr  = phys_q[p] & ~64'h7;
          // len = beats-1: 0 for a single beat, N-1 for a burst read.
          ar_len   = 8'(nb_q[p] - 4'd1);
          ar_drv_v = 1'b1;
        end
      end
    end

    always_comb begin
      axi_req_o = '0;
      if (aw_drv_v) begin
        axi_req_o.aw_valid = 1'b1;
        axi_req_o.aw.id    = aw_id;
        axi_req_o.aw.addr  = aw_addr;
        axi_req_o.aw.len   = aw_len;
        axi_req_o.aw.size  = 3'd3;
        axi_req_o.aw.burst = axi_pkg::BURST_INCR;
      end
      if (w_drv_v) begin
        axi_req_o.w_valid = 1'b1;
        axi_req_o.w.data  = w_data;
        axi_req_o.w.strb  = w_strb;
        axi_req_o.w.last  = w_last;
      end
      if (ar_drv_v) begin
        axi_req_o.ar_valid = 1'b1;
        axi_req_o.ar.id    = rd_drv;
        axi_req_o.ar.addr  = ar_addr;
        axi_req_o.ar.len   = ar_len;
        axi_req_o.ar.size  = 3'd3;
        axi_req_o.ar.burst = axi_pkg::BURST_INCR;
      end
      axi_req_o.b_ready = |st_wrb;
      axi_req_o.r_ready = |st_rdr | |st_br;
    end

    // ---- write-channel owner grant ------------------------------------
    // Granted to the lowest-index slot needing the channel; held until the
    // owner leaves the AW/W-pending set (reaches S_WR_B or terminal), so a
    // burst's N W beats can never be interleaved by a later AW.  pend and
    // own_pend are computed in-process straight off st_q — routing them
    // through continuous assigns leaves the grant reading stale slot state
    // under some Verilator schedulers (same hazard as the accept classify).
    always_ff @(posedge clk_i or negedge rst_ni) begin
      logic [N-1:0] pend;
      bit          own_pend;
      if (!rst_ni) begin
        wr_own_q <= OWN_NONE;
      end else begin
        for (int p = 0; p < N; p++)
          pend[p] = (st_q[p] == S_WR_ISS) || (st_q[p] == S_BW_AW) ||
                    (st_q[p] == S_BW_W);
        own_pend = 1'b0;
        for (int p = 0; p < N; p++)
          if (wr_own_q == 4'(p)) own_pend = pend[p];
        if (wr_own_q == OWN_NONE) begin
          if (|pend) wr_own_q <= lowest_set(pend);
        end else if (!own_pend) begin
          wr_own_q <= OWN_NONE;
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
          bidx       = {1'b0, cidx_q[p]} + {10'b0, boff};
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

    // ---- fault counter ------------------------------------------------
    logic [3:0] fault_n;
    always_comb begin
      fault_n = '0;
      for (int p = 0; p < N; p++) fault_n = fault_n + 4'(fault_v[p]);
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) fault_q <= '0;
      else         fault_q <= fault_q + {28'd0, fault_n};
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
endmodule
