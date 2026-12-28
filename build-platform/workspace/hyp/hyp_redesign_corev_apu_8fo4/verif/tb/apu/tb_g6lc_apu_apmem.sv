// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps
// NR1 §14 unit bench for g6lc_apu_apmem SlotsEn: one transaction slot per
// mp port.  Drives concurrent mp requests on the 8 ports and answers the
// AXI4 master side with a multi-outstanding slave (tb_apu_axi4_slv) so
// per-port ordering, cross-port overlap, carve hits, classification
// faults and flush are all exercised in isolation.
//
// Protocol notes exercised here:
//  - req/req_ready is a level handshake; the request is captured at the
//    posedge where req_valid && req_ready.  rsp_valid is a single-cycle
//    pulse per accepted request (writes included, after the B beat).
//  - dom=1 addr is an aperture offset [0,ap_bytes); the record carve
//    [rec_base, rec_base+64KiB) is served from tc_sram with no AXI.
//  - dom=0 addr is an absolute guest byte address in
//    [guest_base, guest_base+guest_bytes); phys == addr (no rebase).
//  - classify fault = !4-byte-aligned (addr[1:0]!=0) or out-of-window.
//  - the AXI id is the mp port index; B/R are routed back by id.
module tb_g6lc_apu_apmem;
  import g6lc_apu_mp_pkg::*;
  import g6lc_apu_bus_pkg::*;

  // CS-7: per-port multi-outstanding depth.  Override with
  // -GMEMOUTST=<1|2|4> (APU_APMEM_VLFLAGS) to exercise the queue path;
  // the default 1 is the legacy one-outstanding regression.
  parameter int unsigned MEMOUTST = 1;

  // Wave-32 B2 directed pool test: -GNP=<n> widens the slot array past
  // the 4-bit AXI id space so the pooled-id path (UseIdPool) is exercised.
  // Defaults keep the stock APU_MP_N regression bit-identical.  The slave
  // depth/latency params are raised for the NP>15 run so >16 reads can be
  // genuinely in flight at once (pool-full back-pressure) — the defaults
  // are the stock regression values.
  parameter int unsigned NP        = APU_MP_N;
  parameter int unsigned SLV_DEPTH = 8;
  parameter int unsigned SLV_RDLAT = 8;
  parameter int unsigned SLV_WRLAT = 4;

  localparam int unsigned N   = NP;
  localparam bit            SLOTS = 1'b1;   // exercise the per-port path
  localparam int unsigned MEMW  = 8192;     // 64 KiB AXI window, 8 B/word

  bit clk = 0, rst_n = 0;
  always #5 clk = ~clk;
  int unsigned cyc = 0;                 // free-running cycle counter (CS-7)
  always @(posedge clk) cyc = cyc + 1;

  logic [N-1:0]        req_valid, req_ready, rsp_valid;
  apu_mp_req_t  [N-1:0] req;
  apu_mp_rsp_t  [N-1:0] rsp;
  logic                flush = 1'b0;
  logic                ar_hold = 1'b0, wr_hold = 1'b0;
  logic         [63:0] guest_base, guest_bytes, ap_base, ap_bytes;
  logic         [63:0] rec_base, vtx_base;
  logic                rec_en, vtx_en;
  apu_dma_axi_req_t    areq;
  apu_dma_axi_resp_t   arsp;
  logic                outstanding, idle;
  logic         [31:0] fault_cnt;

  // dom=1 aperture: ap_base=0 so phys == aperture offset.  AXI-visible
  // region is [0,0x10000); the record carve occupies [0x10000,0x20000)
  // (rec_base=0x10000, 64 KiB carve) and the vertex cache window is
  // appended at +64 KiB -> [0x20000,0x20000+VTX_BYTES) (vtx_base=0x20000,
  // VtxCacheEntries=8 -> VTX_BYTES=1216).  Neither carve reaches the slave.
  assign guest_base  = 64'h0000_0100_0000_0000;
  assign guest_bytes = 64'h0000_0000_0010_0000;   // 1 MiB guest window
  assign ap_base     = 64'h0;
  assign ap_bytes    = 64'h0000_0000_0002_1000;   // 132 KiB aperture
  assign rec_base    = 64'h0000_0000_0001_0000;   // carve at +64 KiB
  assign rec_en      = 1'b1;
  assign vtx_base    = 64'h0000_0000_0002_0000;   // vertex at +128 KiB
  assign vtx_en      = 1'b1;

  g6lc_apu_apmem #(.Enable(1'b1), .SlotsEn(SLOTS), .N(N),
                   .VtxCacheEntries(8), .MemOutstPerPort(MEMOUTST)) dut (
    .clk_i(clk), .rst_ni(rst_n), .testmode_i(1'b0), .flush_i(flush),
    .req_valid_i(req_valid), .req_ready_o(req_ready), .req_i(req),
    .rsp_valid_o(rsp_valid), .rsp_o(rsp),
    .guest_base_i(guest_base), .guest_bytes_i(guest_bytes),
    .ap_base_i(ap_base), .ap_bytes_i(ap_bytes),
    .rec_base_i(rec_base), .rec_en_i(rec_en),
    .vtx_base_i(vtx_base), .vtx_en_i(vtx_en),
    .axi_req_o(areq), .axi_rsp_i(arsp),
    .outstanding_o(outstanding), .fault_cnt_o(fault_cnt), .idle_o(idle));

  tb_apu_axi4_slv #(.MEMW(MEMW), .RD_LAT(SLV_RDLAT), .WR_LAT(SLV_WRLAT),
                    .DEPTH(SLV_DEPTH)) slv (
    .clk_i(clk), .rst_ni(rst_n),
    .ar_hold_i(ar_hold), .wr_hold_i(wr_hold),
    .areq(areq), .arsp(arsp));

  // ---- response recorder ------------------------------------------------
  // rsp_valid is a one-cycle pulse; responses may complete out of order
  // across ports, so an always-block logs every pulse into a per-port
  // FIFO the tasks then consume.  Captures on the trailing edge of the
  // pulse (st_q leaves S_DONE/S_CLS there) exactly once.
  apu_mp_rsp_t  rsp_hist [N][8];
  int unsigned  rsp_cnt  [N];
  int unsigned  rsp_used [N];
  always @(posedge clk) begin
    for (int p = 0; p < N; p++)
      if (rsp_valid[p]) begin
        rsp_hist[p][rsp_cnt[p] % 8] = rsp[p];
        rsp_cnt[p] = rsp_cnt[p] + 1;
      end
  end

  // ---- scoreboard ------------------------------------------------------
  int unsigned n_checks = 0, n_fail = 0;
  task automatic check(input bit ok, input string msg);
    n_checks++;
    if (!ok) begin n_fail++; $display("FAIL: %s", msg); end
  endtask

  // expected 64-bit AXI beat for the aperture word holding byte a.
  // The slave aliases addr[15:3]; for the [0,0x10000) AXI window this is
  // the plain word index, and 4-aligned (non-8) reads land on a&~7.
  function automatic logic [63:0] expw(input logic [63:0] a);
    return {32'h9e37_0000 + 32'(a[15:3]), 32'h1234_0000 + 32'(a[15:3])};
  endfunction

  // issue one mp request; returns after the accept edge
  task automatic issue(input int p, input logic dom, input logic we,
                       input logic [63:0] a, input logic [63:0] d,
                       input logic [7:0] s);
    @(negedge clk);
    req[p].dom   = dom;
    req[p].we    = we;
    req[p].beats = 4'd0;   // single beat (beats 0/1 both mean one beat)
    req[p].addr  = a;
    req[p].wdata = d;
    req[p].wstrb = s;
    req_valid[p] = 1'b1;
    while (!req_ready[p]) @(negedge clk);
    @(posedge clk);
    @(negedge clk);
    req_valid[p] = 1'b0;
  endtask

  // consume the next recorded response for port p (any completion order)
  task automatic wait_rsp(input int p, output apu_mp_rsp_t r);
    @(negedge clk);
    while (rsp_cnt[p] == rsp_used[p]) @(negedge clk);
    r = rsp_hist[p][rsp_used[p] % 8];
    rsp_used[p] = rsp_used[p] + 1;
  endtask

  task automatic wrq(input int p, input logic [63:0] a,
                     input logic [63:0] d, input logic [7:0] s);
    apu_mp_rsp_t tmp;
    issue(p, 1'b1, 1'b1, a, d, s);
    wait_rsp(p, tmp);
  endtask
  task automatic rdq(input int p, input logic [63:0] a,
                     output apu_mp_rsp_t r);
    issue(p, 1'b1, 1'b0, a, '0, '0);
    wait_rsp(p, r);
  endtask

  // issue a burst request: beats = total beat count (1 = single beat,
  // matching beats=0).  Same accept handshake as issue().
  task automatic issue_b(input int p, input logic dom, input logic we,
                         input logic [3:0] beats, input logic [63:0] a,
                         input logic [63:0] d, input logic [7:0] s);
    @(negedge clk);
    req[p].dom   = dom;
    req[p].we    = we;
    req[p].beats = beats;
    req[p].addr  = a;
    req[p].wdata = d;
    req[p].wstrb = s;
    req_valid[p] = 1'b1;
    while (!req_ready[p]) @(negedge clk);
    @(posedge clk);
    @(negedge clk);
    req_valid[p] = 1'b0;
  endtask

  // §14.1 read burst: issue nb beats at 8-aligned base a and check every
  // returned rsp — beat i carries expw(a+i*8), only the final beat has
  // last=1, none has err.
  task automatic rd_burst(input int p, input logic [63:0] a, input int nb);
    apu_mp_rsp_t r;
    issue_b(p, 1'b1, 1'b0, 4'(nb), a, '0, '0);
    for (int i = 0; i < nb; i++) begin
      wait_rsp(p, r);
      check(r.err   === 1'b0, "burst read beat err");
      check(r.rdata === expw(a + 64'(i) * 64'd8), "burst read rdata");
      check(r.last  === (i == nb-1), "burst read last flag");
    end
  endtask

  // §14.1 write burst: hold req_valid and stream nb {wdata,wstrb} beats —
  // one per req_ready pulse — then collect the single completion rsp.
  // Beat i writes d0+i at word (base>>3)+i.
  task automatic wr_burst(input int p, input logic [63:0] base, input int nb,
                          input logic [63:0] d0);
    apu_mp_rsp_t r;
    int i;
    bit acc;
    i = 0;
    @(negedge clk);
    // whole-struct write every beat: under fork, member-assigns to the
    // unpacked req[] array can lose narrow fields on some schedulers.
    req[p] = '{dom:1'b1, we:1'b1, beats:4'(nb), addr:base,
               wdata:d0, wstrb:8'hff};
    req_valid[p] = 1'b1;
    // Wave-31: stream at full rate.  The 2-deep S_BW_W skid accepts on EVERY
    // valid&&ready posedge, so req_i must carry a fresh beat at each accept —
    // sampled at posedge, advanced at the following negedge (the
    // wr_burst_pair / cluster-bench discipline).  The old while(!req_ready)
    // per-beat loop only worked because the 1-deep skid dropped req_ready
    // after each capture; with bw_acc staying high across consecutive
    // accepts a held beat would be double-captured and a stale beat could be
    // captured before the next wdata is presented.
    while (i < nb) begin
      @(posedge clk);
      acc = req_valid[p] && req_ready[p];
      @(negedge clk);
      if (acc) begin
        i = i + 1;
        if (i < nb)
          req[p] = '{dom:1'b1, we:1'b1, beats:4'(nb), addr:base,
                     wdata:d0 + 64'(i), wstrb:8'hff};
        else
          req_valid[p] = 1'b0;
      end
    end
    @(negedge clk);
    req_valid[p] = 1'b0;
    wait_rsp(p, r);
    check(r.err  === 1'b0, "write burst rsp err");
    check(r.last === 1'b1, "write burst single rsp last");
  endtask

  // Two write bursts driven from ONE process.  fork/join on the unpacked
  // req[] array loses the narrow we/beats fields under some Verilator
  // schedulers, so concurrency is exercised by holding both req_valid lines
  // and advancing each port's wdata on its own req_ready strobe.
  //
  // Accepts are counted at POSEDGE: req_ready (bw_acc / cbw_acc / the
  // header term) is exactly the DUT accept predicate and is high at
  // precisely the posedge that captures a beat — header included — at
  // both MemOutstPerPort==1 (immediate st_idle) and >1 (shadow-delayed),
  // so each req_ready&&req_valid posedge is one captured beat.  req[] and
  // req_valid are only mutated at NEGEDGE, so the just-accepted beat's
  // wdata / the last beat's req_valid are never raced by a blocking write
  // in the capture slot.  iX counts accepts; beat iX's wdata is dX+iX.
  task automatic wr_burst_pair(
      input int pA, input logic [63:0] baseA, input int nbA, input logic [63:0] dA,
      input int pB, input logic [63:0] baseB, input int nbB, input logic [63:0] dB);
    apu_mp_rsp_t rA, rB;
    int iA, iB;
    @(negedge clk);
    req[pA] = '{dom:1'b1, we:1'b1, beats:4'(nbA), addr:baseA,
               wdata:dA, wstrb:8'hff};
    req[pB] = '{dom:1'b1, we:1'b1, beats:4'(nbB), addr:baseB,
               wdata:dB, wstrb:8'hff};
    req_valid[pA] = 1'b1;
    req_valid[pB] = 1'b1;
    iA = 0; iB = 0;
    while ((iA < nbA) || (iB < nbB)) begin
      @(posedge clk);              // count this posedge's accept(s)
      if (iA < nbA && req_valid[pA] && req_ready[pA]) iA = iA + 1;
      if (iB < nbB && req_valid[pB] && req_ready[pB]) iB = iB + 1;
      @(negedge clk);              // present next beat's wdata / drop valid
      if (iA < nbA) req[pA].wdata = dA + 64'(iA);
      else          req_valid[pA] = 1'b0;   // burst streamed: drop valid
      if (iB < nbB) req[pB].wdata = dB + 64'(iB);
      else          req_valid[pB] = 1'b0;   // before the slot can idle
    end
    @(negedge clk);
    req_valid[pA] = 1'b0;
    req_valid[pB] = 1'b0;
    wait_rsp(pA, rA);
    wait_rsp(pB, rB);
    check(rA.err === 1'b0 && rA.last === 1'b1, "T11b pA write rsp");
    check(rB.err === 1'b0 && rB.last === 1'b1, "T11b pB write rsp");
  endtask

  // §14.1 carve write burst (single port): stream nb beats into tc_sram.
  // Unlike the AXI write burst the carve skid drains every cycle (a
  // tc_sram write commits unconditionally), so req_ready stays high for
  // the whole burst and wdata must advance on EVERY req_ready strobe —
  // holding a stale beat would be captured as the next beat whenever the
  // SRAM grant is delayed.  Same negedge-sample / post-capture-advance
  // discipline as wr_burst_pair, and req_valid drops the moment the last
  // beat is accepted so an idle-returning slot cannot re-accept the stale
  // header.  Beat i writes d0+i at carve word (base-carve_base)/8 + i.
  task automatic wr_cburst(input int p, input logic [63:0] base, input int nb,
                           input logic [63:0] d0);
    apu_mp_rsp_t r;
    int c;
    @(negedge clk);
    req[p] = '{dom:1'b1, we:1'b1, beats:4'(nb), addr:base, wdata:d0, wstrb:8'hff};
    req_valid[p] = 1'b1;
    // Same accept discipline as wr_burst_pair: count each req_ready-high
    // posedge (header + every cbw_acc beat) and present beat c's wdata at
    // negedge only, so the captured data is never raced.  c counts accepts.
    c = 0;
    while (c < nb) begin
      @(posedge clk);              // this posedge's accept (header or beat)
      if (c < nb && req_valid[p] && req_ready[p]) c = c + 1;
      @(negedge clk);              // present next beat's wdata / drop valid
      if (c < nb) req[p].wdata = d0 + 64'(c);
      else        req_valid[p] = 1'b0;   // burst streamed: drop valid
    end
    @(negedge clk);
    req_valid[p] = 1'b0;
    wait_rsp(p, r);
    check(r.err === 1'b0, "carve write burst rsp err");
    check(r.last === 1'b1, "carve write burst single rsp last");
  endtask

  // ---- stimulus ---------------------------------------------------------
  initial begin
    req = '{default: '0};          // beats=0 -> single beat for all ports
    repeat (4) @(posedge clk);
    rst_n = 1;
    repeat (4) @(posedge clk);
    check(idle === 1'b1, "idle after reset");
    check(outstanding === 1'b0, "no outstanding after reset");

    // T1: four concurrent reads on ports 0,1,2,5 issued in one cycle —
    // all ARs must be accepted before the first R returns (proves the
    // per-port slots overlap instead of serialising on one FSM).
    begin
      @(negedge clk);
      req[0].dom=1'b1; req[0].we=1'b0; req[0].addr=64'h0000; req[0].wdata='0; req[0].wstrb='0;
      req[1].dom=1'b1; req[1].we=1'b0; req[1].addr=64'h0040; req[1].wdata='0; req[1].wstrb='0;
      req[5].dom=1'b1; req[5].we=1'b0; req[5].addr=64'h0080; req[5].wdata='0; req[5].wstrb='0;
      req[2].dom=1'b1; req[2].we=1'b0; req[2].addr=64'h0100; req[2].wdata='0; req[2].wstrb='0;
      req_valid = 8'h27;              // ports 0,1,2,5
      // CS-7: req_ready now carries a 1-cycle eligibility-shadow latency,
      // so hold req_valid until every port's req_ready has pulsed; the
      // following posedge is the accept edge for all four slots at once.
      while ((req_ready & 8'h27) != 8'h27) @(negedge clk);
      @(posedge clk);                // all four accept (slots idle)
      @(negedge clk);
      req_valid = 8'h00;
      // wait until all four ARs are on the wire
      @(negedge clk);
      while (slv.ar_n < 4) @(negedge clk);
      check(slv.r_n == 0, "T1 all 4 ARs before first R (overlap)");
      begin
        automatic apu_mp_rsp_t r0, r1, r5, r2;
        wait_rsp(0, r0); check(r0.err === 1'b0 && r0.rdata === expw(64'h0000), "T1 p0 data");
        wait_rsp(1, r1); check(r1.err === 1'b0 && r1.rdata === expw(64'h0040), "T1 p1 data");
        wait_rsp(5, r5); check(r5.err === 1'b0 && r5.rdata === expw(64'h0080), "T1 p5 data");
        wait_rsp(2, r2); check(r2.err === 1'b0 && r2.rdata === expw(64'h0100), "T1 p2 data");
      end
      check(slv.ar_n == 4 && slv.r_n == 4, "T1 AR/R count");
    end

    // T2: per-port ordering — two reads on port 3; the second must wait
    // for the first's slot, and responses keep request order.
    begin
      automatic apu_mp_rsp_t r1, r2;
      issue(3, 1'b1, 1'b0, 64'h0200, '0, '0);
      issue(3, 1'b1, 1'b0, 64'h0240, '0, '0);   // held until slot frees
      wait_rsp(3, r1);
      wait_rsp(3, r2);
      check(r1.err === 1'b0 && r2.err === 1'b0, "T2 no err");
      check(r1.rdata === expw(64'h0200) && r2.rdata === expw(64'h0240),
            "T2 per-port order/data");
    end

    // T3: write/read overlap — write port0, read port4 concurrently.
    begin
      automatic apu_mp_rsp_t rw, rr, rb;
      issue(0, 1'b1, 1'b1, 64'h0300, 64'hdead_beef_cafe_f00d, 8'hff);
      issue(4, 1'b1, 1'b0, 64'h0340, '0, '0);
      wait_rsp(0, rw);
      wait_rsp(4, rr);
      check(rw.err === 1'b0 && rr.err === 1'b0, "T3 no err");
      rdq(6, 64'h0300, rb);
      check(rb.err === 1'b0 && rb.rdata === 64'hdead_beef_cafe_f00d,
            "T3 write committed");
    end

    // T4: record carve — write+read inside [0x10000,0x20000) must be
    // served from tc_sram with ZERO AXI transactions.
    begin
      automatic int unsigned ar0 = slv.ar_n, aw0 = slv.aw_n;
      automatic apu_mp_rsp_t rc;
      wrq(1, 64'h0001_0000, 64'ha5a5_5a5a_1234_5678, 8'hff);
      wrq(6, 64'h0001_0040, 64'h0f0f_f0f0_aaaa_5555, 8'hff);
      rdq(1, 64'h0001_0000, rc);
      check(rc.err === 1'b0 && rc.rdata === 64'ha5a5_5a5a_1234_5678,
            "T4 carve write/read data");
      rdq(6, 64'h0001_0040, rc);
      check(rc.err === 1'b0 && rc.rdata === 64'h0f0f_f0f0_aaaa_5555,
            "T4 carve 2nd port");
      check(slv.ar_n == ar0 && slv.aw_n == aw0,
            "T4 carve produced no AXI traffic");
    end

    // T4b: vertex-cache carve — write+read inside [0x20000,0x204c0)
    // (vtx_base=0x20000, VtxCacheEntries=8 -> VTX_BYTES=1216) must be
    // served from the vertex tc_sram banks with ZERO AXI transactions and
    // land in a different store than the record carve.
    begin
      automatic int unsigned ar0 = slv.ar_n, aw0 = slv.aw_n;
      automatic apu_mp_rsp_t vc;
      wrq(4, 64'h0002_0000, 64'hc0de_f00d_1234_5678, 8'hff);
      wrq(0, 64'h0002_0020, 64'h5a5a_a5a5_dead_beef, 8'hff);
      rdq(4, 64'h0002_0000, vc);
      check(vc.err === 1'b0 && vc.rdata === 64'hc0de_f00d_1234_5678,
            "T4b vertex carve write/read data");
      rdq(0, 64'h0002_0020, vc);
      check(vc.err === 1'b0 && vc.rdata === 64'h5a5a_a5a5_dead_beef,
            "T4b vertex carve 2nd port");
      check(slv.ar_n == ar0 && slv.aw_n == aw0,
            "T4b vertex carve produced no AXI traffic");
    end

    // T4c: concurrent carve — four ports carve at once (record read p2,
    // vertex read p6, record write p4, vertex write p7) and must serialize
    // through the single shared SRAM port (sram_own_q lowest-index grant)
    // with no AXI traffic and no cross-store corruption.
    begin
      automatic int unsigned ar0 = slv.ar_n, aw0 = slv.aw_n;
      automatic apu_mp_rsp_t r2, r4, r6, r7, rb;
      // seed the two read locations (sequential, before the burst)
      wrq(3, 64'h0001_00c0, 64'h1111_2222_3333_4444, 8'hff);  // record
      wrq(5, 64'h0002_0030, 64'h5555_6666_7777_8888, 8'hff);  // vertex
      @(negedge clk);
      req[2].dom=1'b1; req[2].we=1'b0; req[2].addr=64'h0001_00c0; req[2].wdata='0; req[2].wstrb='0;
      req[6].dom=1'b1; req[6].we=1'b0; req[6].addr=64'h0002_0030; req[6].wdata='0; req[6].wstrb='0;
      req[4].dom=1'b1; req[4].we=1'b1; req[4].addr=64'h0001_00e0; req[4].wdata=64'haaaa_bbbb_cccc_dddd; req[4].wstrb=8'hff;
      req[7].dom=1'b1; req[7].we=1'b1; req[7].addr=64'h0002_0050; req[7].wdata=64'h1234_5678_9abc_def0; req[7].wstrb=8'hff;
      req_valid = 8'hD4;                       // ports 2,4,6,7
      // CS-7: hold req_valid until all four req_ready pulse (eligibility
      // shadow latency); the next posedge accepts all four carve slots.
      while ((req_ready & 8'hD4) != 8'hD4) @(negedge clk);
      @(posedge clk);                          // all four accept -> carve slots
      @(negedge clk);
      req_valid = 8'h00;
      wait_rsp(2, r2); check(r2.err===1'b0 && r2.rdata===64'h1111_2222_3333_4444, "T4c p2 record carve read");
      wait_rsp(6, r6); check(r6.err===1'b0 && r6.rdata===64'h5555_6666_7777_8888, "T4c p6 vertex carve read");
      wait_rsp(4, r4); check(r4.err===1'b0, "T4c p4 record carve write");
      wait_rsp(7, r7); check(r7.err===1'b0, "T4c p7 vertex carve write");
      check(slv.ar_n==ar0 && slv.aw_n==aw0, "T4c concurrent carve no AXI");
      // the two writes must have landed in their own stores
      rdq(1, 64'h0001_00e0, rb);
      check(rb.err===1'b0 && rb.rdata===64'haaaa_bbbb_cccc_dddd, "T4c record write landed");
      rdq(1, 64'h0002_0050, rb);
      check(rb.err===1'b0 && rb.rdata===64'h1234_5678_9abc_def0, "T4c vertex write landed");
    end

    // T5: classification faults.  A truly misaligned address
    // (addr[1:0]!=0) faults; a 4-byte-aligned-but-not-8 address is legal
    // and returns the full aligned 64-bit beat.
    begin
      automatic apu_mp_rsp_t r;
      automatic logic [31:0] f0 = fault_cnt;
      rdq(2, 64'h0006, r);        // addr[1:0]=2 -> misaligned
      check(r.err === 1'b1, "T5 misalign err");
      check(fault_cnt == f0 + 1, "T5 fault counted");
      rdq(2, 64'h0004, r);        // 4-aligned: legal, AXI at 0x0000
      check(r.err === 1'b0 && r.rdata === expw(64'h0000),
            "T5 4-aligned read returns aligned beat");
    end

    // T6: out-of-window dom=1 address -> classify fault.
    begin
      automatic apu_mp_rsp_t r;
      rdq(7, 64'h0003_0000, r);  // >= ap_bytes 0x20000
      check(r.err === 1'b1, "T6 oob err");
    end

    // T7: guest domain (dom=0) absolute address -> AXI at the absolute
    // guest address (guest_base + offset), not an aperture offset.
    begin
      automatic apu_mp_rsp_t r;
      automatic logic [63:0] gaddr = guest_base + 64'h1000;
      automatic logic [63:0] seen_ar;
      issue(5, 1'b0, 1'b0, gaddr, '0, '0);   // dom=0 guest read
      wait_rsp(5, r);
      check(r.err === 1'b0, "T7 guest read no err");
      // the AXI address must be the absolute guest address (this read's
      // AR is the most recent one the slave accepted)
      seen_ar = slv.last_ar_addr;
      check(seen_ar == (gaddr & ~64'h7), "T7 AXI addr = absolute guest");
    end

    // T8: flush semantics.
    //  (a) flush during idle is harmless and the port recovers.
    //  (b) a transaction already past AR issue (R in flight) runs to
    //      completion and still delivers its response.
    //  (c) a request still waiting to issue (AR held, nothing on the
    //      wire) is dropped with no response and no fault.
    begin
      automatic apu_mp_rsp_t r;
      automatic int unsigned ar_b, rsp_b;
      automatic logic [31:0] f_b;

      // (a) idle flush
      flush = 1'b1;
      @(posedge clk);
      flush = 1'b0;
      rdq(0, 64'h0400, r);
      check(r.err === 1'b0, "T8a recover after idle flush");

      // (b) in-flight read survives flush
      ar_b = slv.ar_n;
      issue(1, 1'b1, 1'b0, 64'h0440, '0, '0);
      @(negedge clk);
      while (slv.ar_n == ar_b) @(negedge clk);   // AR accepted -> S_RD_R
      flush = 1'b1;
      @(posedge clk);
      @(negedge clk);
      flush = 1'b0;
      wait_rsp(1, r);
      check(r.err === 1'b0 && r.rdata === expw(64'h0440),
            "T8b in-flight read survives flush");

      // (c) flush drops a not-yet-issued request (AR held off the wire)
      rsp_b = rsp_cnt[2];
      f_b   = fault_cnt;
      ar_b   = slv.ar_n;
      ar_hold = 1'b1;                          // slave stops accepting AR
      issue(2, 1'b1, 1'b0, 64'h0480, '0, '0);   // -> S_RD_ISS, AR blocked
      flush = 1'b1;
      @(posedge clk);                          // slot drops S_RD_ISS->IDLE
      @(negedge clk);
      flush = 1'b0;
      ar_hold = 1'b0;
      repeat (8) @(negedge clk);
      check(rsp_cnt[2] == rsp_b, "T8c flush drop -> no response");
      check(fault_cnt == f_b, "T8c flush drop -> no fault");
      check(slv.ar_n == ar_b, "T8c flush drop -> no AR on wire");
      rdq(2, 64'h0480, r);                      // port recovers
      check(r.err === 1'b0, "T8c port recovers after drop");
    end

    // T9: AXI read burst — beats=N returns N rsp pulses with per-beat
    // rdata and last=1 only on the final beat.
    rd_burst(0, 64'h0100, 4);                   // 4 beats @0x100

    // T10: two ports issue read bursts concurrently; each port's beats
    // stay ordered on its own rsp stream while sharing the R channel.
    begin
      automatic apu_mp_rsp_t r0, r1;
      issue_b(0, 1'b1, 1'b0, 4'd3, 64'h0200, '0, '0);  // p0: 3 beats @0x200
      issue_b(1, 1'b1, 1'b0, 4'd2, 64'h0400, '0, '0);  // p1: 2 beats @0x400
      for (int i = 0; i < 3; i++) begin
        wait_rsp(0, r0);
        check(r0.err   === 1'b0, "T10 p0 beat err");
        check(r0.rdata === expw(64'h0200 + 64'(i) * 64'd8), "T10 p0 rdata");
        check(r0.last  === (i == 2), "T10 p0 last flag");
      end
      for (int i = 0; i < 2; i++) begin
        wait_rsp(1, r1);
        check(r1.err   === 1'b0, "T10 p1 beat err");
        check(r1.rdata === expw(64'h0400 + 64'(i) * 64'd8), "T10 p1 rdata");
        check(r1.last  === (i == 1), "T10 p1 last flag");
      end
    end

    // T11: AXI write burst — stream nb beats (one req_ready accept each),
    // one completion rsp; the beats must land as consecutive words.
    begin
      automatic apu_mp_rsp_t r;
      automatic int unsigned aw0=slv.aw_n, w0=slv.w_n, b0=slv.b_n;
      wr_burst(0, 64'h0600, 4, 64'hB000_0000); // 4 beats @0x600 -> words 0xC0..0xC3
      check(slv.aw_n-aw0==1 && slv.w_n-w0==4 && slv.b_n-b0==1,
            "T11 AXI burst shape (1 AW, 4 W, 1 B)");
      for (int i = 0; i < 4; i++) begin
        rdq(0, 64'h0600 + 64'(i) * 64'd8, r);
        if (!(r.err === 1'b0 && r.rdata === 64'hB000_0000 + 64'(i)))
          $display("T11 beat %0d: err=%b rdata=%h exp=%h", i, r.err, r.rdata,
                   64'hB000_0000 + 64'(i));
        check(r.err === 1'b0 && r.rdata === 64'hB000_0000 + 64'(i),
              "T11 write burst data");
      end
    end

    // T11b: two ports write bursts concurrently — the ID-less W channel
    // serialises them, but both must complete with their own data intact.
    begin
      automatic apu_mp_rsp_t r;
      wr_burst_pair(1, 64'h0800, 3, 64'hC1_0000_0000,   // p1: words 0x100..0x102
                    3, 64'h0900, 2, 64'hC3_0000_0000);  // p3: words 0x120..0x121
      rdq(1, 64'h0800, r); check(r.rdata===64'hC1_0000_0000, "T11b p1 w0");
      rdq(1, 64'h0810, r); check(r.rdata===64'hC1_0000_0002, "T11b p1 w2");
      rdq(3, 64'h0900, r); check(r.rdata===64'hC3_0000_0000, "T11b p3 w0");
      rdq(3, 64'h0908, r); check(r.rdata===64'hC3_0000_0001, "T11b p3 w1");
    end

    // T12: record-carve read burst — N tc_sram reads return N rsp pulses
    // with per-beat data and last=1 only on the final beat.  The burst
    // starts at word 4095 (bank0) and crosses into bank1 at beat 1, so it
    // exercises the per-bank rdata mux (cb_cap_bank) at the 4096-word
    // boundary.  No AXI traffic may be produced.
    begin
      automatic int unsigned ar0 = slv.ar_n, aw0 = slv.aw_n;
      automatic apu_mp_rsp_t r;
      automatic logic [63:0] d0 = 64'hC0FF_EE00_0000_0000;
      // seed words 4095..4098 (addrs 0x17ff8..0x18010) via single writes
      for (int i = 0; i < 4; i++)
        wrq(0, 64'h17ff8 + 64'(i) * 64'd8, d0 + 64'(i), 8'hff);
      issue_b(0, 1'b1, 1'b0, 4'd4, 64'h17ff8, '0, '0);
      for (int i = 0; i < 4; i++) begin
        wait_rsp(0, r);
        check(r.err   === 1'b0, "T12 carve rd burst err");
        check(r.rdata === d0 + 64'(i), "T12 carve rd burst data");
        check(r.last  === (i == 3), "T12 carve rd burst last");
      end
      check(slv.ar_n == ar0 && slv.aw_n == aw0, "T12 carve burst no AXI");
    end

    // T12b: record-carve write burst — stream nb beats into tc_sram (one
    // req_ready accept each), a single completion rsp, and the words land
    // consecutively.  Verified by single-beat carve reads.
    begin
      automatic apu_mp_rsp_t r;
      automatic int unsigned ar0 = slv.ar_n, aw0 = slv.aw_n;
      wr_cburst(2, 64'h1_0100, 4, 64'hDB00_0000_0000_0000); // words @0x10100..
      for (int i = 0; i < 4; i++) begin
        rdq(2, 64'h1_0100 + 64'(i) * 64'd8, r);
        check(r.err === 1'b0 &&
              r.rdata === 64'hDB00_0000_0000_0000 + 64'(i),
              "T12b carve wr burst data");
      end
      check(slv.ar_n == ar0 && slv.aw_n == aw0, "T12b carve wr burst no AXI");
    end

    // T12c: carve burst bounds — a burst whose last beat would leave the
    // carve window is a classify fault (err), not a partial write/read.
    // 0x1fff8 is the last record word; beats=2 would reach offset 65536.
    begin
      automatic apu_mp_rsp_t r;
      issue_b(0, 1'b1, 1'b0, 4'd2, 64'h1_fff8, '0, '0);
      wait_rsp(0, r);
      check(r.err === 1'b1, "T12c carve read burst OOB -> err");
      check(r.last === 1'b1, "T12c carve burst single rsp last");
      issue_b(0, 1'b1, 1'b1, 4'd2, 64'h1_fff8, '0, '0);  // write side too
      wait_rsp(0, r);
      check(r.err === 1'b1, "T12c carve write burst OOB -> err");
      check(r.last === 1'b1, "T12c carve wr burst single rsp last");
    end

    // T12d: vertex-cache carve read burst — same N-rsp contract inside the
    // [0x20000,0x204c0) window, served from the vertex tc_sram banks.
    begin
      automatic int unsigned ar0 = slv.ar_n, aw0 = slv.aw_n;
      automatic apu_mp_rsp_t r;
      automatic logic [63:0] d0 = 64'h5EED_5EED_0000_0000;
      for (int i = 0; i < 3; i++)
        wrq(4, 64'h2_0020 + 64'(i) * 64'd8, d0 + 64'(i), 8'hff);
      issue_b(4, 1'b1, 1'b0, 4'd3, 64'h2_0020, '0, '0);
      for (int i = 0; i < 3; i++) begin
        wait_rsp(4, r);
        check(r.err   === 1'b0, "T12d vtx carve rd burst err");
        check(r.rdata === d0 + 64'(i), "T12d vtx carve rd burst data");
        check(r.last  === (i == 2), "T12d vtx carve rd burst last");
      end
      check(slv.ar_n == ar0 && slv.aw_n == aw0, "T12d vtx burst no AXI");
    end

    // T13 (CS-7): per-port multi-outstanding single-beat reads.
    // Pipelined: four back-to-back reads on port 0.  At MemOutstPerPort>=2
    // every accept must land before the first R returns (proves >1 AXI
    // transaction in flight on the same id) and the data returns in
    // order; a serialized reference (one read fully retired before the
    // next is issued) bounds the single-outstanding latency for the
    // throughput comparison.  At MemOutstPerPort==1 the pipelined run is
    // itself serialized, so only the in-order data checks apply.
    begin
      automatic apu_mp_rsp_t r;
      automatic int unsigned acc_c [4], rsp_c [4];
      automatic int unsigned c_pipe0, c_pipe1, c_ser0, c_ser1;
      automatic int nacc;

      // ---- pipelined burst: 4 reads back-to-back on port 0 ----
      c_pipe0 = cyc;
      nacc = 0;
      for (int i = 0; i < 4; i++) begin
        @(negedge clk);
        req[0].dom=1'b1; req[0].we=1'b0; req[0].beats=4'd0;
        req[0].addr=64'h5000 + 64'(i)*64'd8;
        req[0].wdata='0; req[0].wstrb='0;
        req_valid[0]=1'b1;
        while (!req_ready[0]) @(negedge clk);
        acc_c[i] = cyc; nacc++;
        @(posedge clk); @(negedge clk);
        req_valid[0]=1'b0;
      end
      for (int i = 0; i < 4; i++) begin
        wait_rsp(0, r);
        rsp_c[i] = cyc;
        check(r.err===1'b0, "T13 pipelined read err");
        check(r.rdata===expw(64'h5000 + 64'(i)*64'd8), "T13 in-order rdata");
        check(r.last===1'b1, "T13 single last");
      end
      c_pipe1 = cyc;

      // ---- serialized reference: retire each read before next issue ----
      c_ser0 = cyc;
      for (int i = 0; i < 4; i++) begin
        rdq(0, 64'h6000 + 64'(i)*64'd8, r);
        check(r.err===1'b0 && r.rdata===expw(64'h6000 + 64'(i)*64'd8),
              "T13 serialized read");
      end
      c_ser1 = cyc;

      if (MEMOUTST >= 2) begin
        // all four accepts must precede the first response -> the queue
        // held multiple same-id transactions in flight at once.
        check(acc_c[3] < rsp_c[0],
              "T13 all 4 accepts before first rsp (multi-outstanding)");
        check(nacc == 4, "T13 four accepts");
      end
      $display("T13 MEMOUTST=%0d pipelined=%0dcy serialized=%0dcy speedup=%0.2fx",
               MEMOUTST, c_pipe1-c_pipe0, c_ser1-c_ser0,
               real'(c_ser1-c_ser0)/real'(c_pipe1-c_pipe0));
    end

    // T14 (Wave-32 B2): N>15 pooled AXI ids.  With NP>15 the slot array is
    // wider than the 4-bit AXI id space, so apmem must check out ids from a
    // 16-entry pool per direction.  Drive reads on EVERY port at once —
    // more ports than pool entries forces alloc / pool-full back-pressure /
    // id reuse / release — then writes likewise, then a MemOutstPerPort>1
    // same-id pipelined burst on the highest port.  NP<=15 makes this a
    // no-op: the legacy id==port-index path already covers every port.
    if (NP > 15) begin
      automatic apu_mp_rsp_t r;

      // ---- T14a: all-port concurrent reads -> read-id pool stress ----
      // Every port presents one single-beat read in the same cycle.  The
      // per-port CS-7 queues accept all NP headers, then the shared AR
      // channel issues them one accept/cycle; only 16 read ids exist, so
      // ports past the first 16 must wait for an id to recycle — exactly
      // the pool-full back-pressure the pool exists to provide.
      @(negedge clk);
      for (int p = 0; p < NP; p++) begin
        req[p].dom   = 1'b1;
        req[p].we    = 1'b0;
        req[p].beats = 4'd0;
        req[p].addr  = 64'h8000 + 64'(p) * 64'd8;
        req[p].wdata = '0;
        req[p].wstrb = '0;
      end
      req_valid = '1;
      while ((req_ready & req_valid) != req_valid) @(negedge clk);
      @(posedge clk);                 // all NP headers accepted at once
      @(negedge clk);
      req_valid = '0;
      for (int p = 0; p < NP; p++) begin
        wait_rsp(p, r);
        check(r.err   === 1'b0, "T14a port read err");
        check(r.last  === 1'b1, "T14a port read last");
        check(r.rdata === expw(64'h8000 + 64'(p) * 64'd8),
              "T14a port read data");
      end

      // ---- T14b: all-port concurrent writes -> write-id pool ---------
      // Same shape on the write side.  The ID-less W channel serialises
      // the beats at the slave, so write ids are checked out / reused /
      // released over time rather than all at once — still exercising the
      // pool's alloc/reuse/release across every port.
      @(negedge clk);
      for (int p = 0; p < NP; p++) begin
        req[p].dom   = 1'b1;
        req[p].we    = 1'b1;
        req[p].beats = 4'd0;
        req[p].addr  = 64'hA000 + 64'(p) * 64'd8;
        req[p].wdata = 64'hD00D_0000_0000_0000 + 64'(p);
        req[p].wstrb = 8'hff;
      end
      req_valid = '1;
      while ((req_ready & req_valid) != req_valid) @(negedge clk);
      @(posedge clk);
      @(negedge clk);
      req_valid = '0;
      for (int p = 0; p < NP; p++) begin
        wait_rsp(p, r);
        check(r.err === 1'b0 && r.last === 1'b1, "T14b port write rsp");
      end
      // read every word back through the (now idle) read path to prove the
      // pooled write ids routed each B and each beat to the right port.
      for (int p = 0; p < NP; p++) begin
        rdq(p, 64'hA000 + 64'(p) * 64'd8, r);
        check(r.err   === 1'b0, "T14b readback err");
        check(r.rdata === 64'hD00D_0000_0000_0000 + 64'(p),
              "T14b write readback data");
      end

      // ---- T14c: MemOutstPerPort>1 same-id pipelined burst -----------
      // Four back-to-back reads on the highest port share that port's
      // single pooled read id (preserving AXI4 same-id ordering) and must
      // return in order.  Sequential issue() calls pipeline them through
      // the port's CS-7 queue — no cross-port fork needed.
      if (MEMOUTST >= 2) begin
        for (int k = 0; k < 4; k++) begin
          issue(NP-1, 1'b1, 1'b0, 64'hC000 + 64'(k) * 64'd8, '0, '0);
        end
        for (int k = 0; k < 4; k++) begin
          wait_rsp(NP-1, r);
          check(r.err   === 1'b0, "T14c same-id read err");
          check(r.rdata === expw(64'hC000 + 64'(k) * 64'd8),
                "T14c same-id in-order rdata");
          check(r.last  === 1'b1, "T14c same-id single last");
        end
      end
      // ---- T14d: stalled read id pinned across a lower-id release ----
      // Port 0's AR is accepted and its read goes in flight holding id 0.
      // Port NP-1's AR is then held off the wire (ar_hold) while it must
      // reserve the SECOND read id — id 0 is still checked out — and after
      // port 0's R frees id 0 the held offer must keep presenting id 1,
      // never the just-freed id 0.  Exercises the offer-time (not
      // handshake-time) reservation in g_id_port.
      begin
        repeat (4) @(negedge clk);
        issue(0,1,0,64'hd000,'0,'0);
        while (!areq.ar_valid) @(negedge clk);
        @(negedge clk); ar_hold=1;
        issue(NP-1,1,0,64'hd008,'0,'0);
        while (!areq.ar_valid) @(negedge clk);
        check(areq.ar.id!=0,"held AR uses second ID");
        wait_rsp(0,r); check(!r.err && r.rdata==expw(64'hd000),"first AR payload");
        repeat (4) @(negedge clk);
        check(areq.ar_valid && areq.ar.id!=0,"AR ID pinned after lower ID frees"); ar_hold=0;
        wait_rsp(NP-1,r); check(!r.err && r.rdata==expw(64'hd008),"held AR payload");
      end

      // ---- T14e: stalled write id pinned across a lower-id release ----
      // Same offer-time reservation rule on the write pool: port 0's write
      // is accepted and sits awaiting B (long SLV_WRLAT) holding id 0;
      // port NP-1's AW is then held off the wire (wr_hold) while it
      // reserves the second write id, and must keep id 1 after port 0's B
      // frees id 0.  Gated on SLV_WRLAT>=16: a shorter write latency can
      // retire port 0's B before the blocked second offer is even
      // presented, leaving nothing pinned to check.
      if (SLV_WRLAT >= 16) begin
        repeat (4) @(negedge clk);
        issue(0,1,1,64'hd010,64'h55,8'hff);
        while (!areq.aw_valid) @(negedge clk);
        @(negedge clk); wr_hold=1;
        issue(NP-1,1,1,64'hd018,64'h66,8'hff);
        while (!areq.aw_valid) @(negedge clk);
        check(areq.aw.id!=0,"held AW uses second ID");
        wait_rsp(0,r); check(!r.err && r.last,"first write B");
        repeat (4) @(negedge clk);
        check(areq.aw_valid && areq.aw.id!=0,"AW ID pinned after lower ID frees"); wr_hold=0;
        wait_rsp(NP-1,r); check(!r.err && r.last,"held write B");
        rdq(0,64'hd010,r);   check(!r.err && r.rdata==64'h55,"first write readback");
        rdq(NP-1,64'hd018,r); check(!r.err && r.rdata==64'h66,"held write readback");
      end
      $display("T14 NP=%0d MEMOUTST=%0d pooled-id stress done", NP, MEMOUTST);
    end

    check(n_fail == 0, "all checks passed");
    if (n_fail == 0)
      $display("PASS tb_g6lc_apu_apmem checks=%0d", n_checks);
    else
      $display("FAIL tb_g6lc_apu_apmem checks=%0d fails=%0d", n_checks, n_fail);
    $finish;
  end

  // watchdog
  initial begin
    #4_000_000;
    $display("TIMEOUT checks=%0d fails=%0d", n_checks, n_fail);
    $finish;
  end
endmodule


// ---- multi-outstanding AXI4 slave --------------------------------------
// Backs the apmem AXI master with DEPTH independent read slots and DEPTH
// independent write slots so up to N transactions are in flight at once
// (the apmem SlotsEn path issues one AR and one AW+W per port).  The AXI
// id is the mp port index and is echoed on R/B so the DUT can route.
//
// Write AW and W handshake independently (aw_ready/w_ready are separate):
// a burst's first W beat may be accepted in the same cycle as its AW
// header, and the remaining beats stream on later cycles while pw_act
// tracks the pending write (W has no ID, so only one AW awaits data at a
// time).  Each W beat's WLAST is checked against its position.  W data is
// committed to memw[] at accept; the B beat is scheduled WR_LAT cycles
// after the last W beat.  Reads commit nothing; the R beat is scheduled
// RD_LAT cycles after AR accept.  R and B beats are serialised onto the
// shared response channels one per cycle (id-routed, order-free legal).
//
// ar_hold_i / wr_hold_i are bench hooks that stall AR / AW+W issue so the
// TB can park a request in S_RD_ISS / S_WR_ISS for the flush-drop test.
module tb_apu_axi4_slv
  import g6lc_apu_bus_pkg::*;
#(
  parameter int unsigned MEMW   = 8192,
  parameter int unsigned RD_LAT = 8,
  parameter int unsigned WR_LAT = 4,
  parameter int unsigned DEPTH  = 8
) (
  input  logic               clk_i,
  input  logic               rst_ni,
  input  logic               ar_hold_i,
  input  logic               wr_hold_i,
  input  apu_dma_axi_req_t   areq,
  output apu_dma_axi_resp_t  arsp
);

  // 64 KiB window of 64-bit words.  The AXI-visible aperture is
  // [0,0x10000); dom=0 guest addresses carry guest_base in the high bits
  // and alias into the same window via addr[15:3] (their data is not
  // checked — only err).  The record carve never reaches this slave.
  logic [63:0] memw [MEMW];

  initial begin
    for (int i = 0; i < MEMW; i++)
      memw[i] = {32'h9e37_0000 + 32'(i), 32'h1234_0000 + 32'(i)};
  end

  // last accepted addresses, for the dom=0 rebasing check
  logic [63:0] last_ar_addr, last_aw_addr;
  int unsigned ar_n = 0, r_n = 0, aw_n = 0, w_n = 0, b_n = 0;

  // read slots: AR accepted -> countdown -> due -> rch -> accepted.
  // A burst AR (ar.len>0) occupies its slot for ar.len+1 R beats; rd_beat
  // counts the beats already returned and rd_len holds ar.len.
  logic [DEPTH-1:0] rd_act;
  logic [3:0]       rd_id   [DEPTH];
  logic [12:0]      rd_idx  [DEPTH];
  logic [7:0]       rd_len  [DEPTH];
  logic [7:0]       rd_beat [DEPTH];
  int               rd_tmr  [DEPTH];
  // AR-accept order per slot: rd_seq = the ar_n value at accept.  The R
  // channel drains the due slot with the smallest seq, i.e. global AR
  // order — a superset of the AXI4 per-ID ordering the master relies on
  // (lowest-slot-index arbitration could return same-id beats out of
  // order once slots recycle).
  int unsigned      rd_seq  [DEPTH];
  logic             r_vld;
  apu_dma_axi_r_chan_t rch;
  int               r_ch;
  logic [13:0]      s_ridx;

  // write slots: AW accepted -> (single: W same cycle commits + arms B;
  // burst: W beats stream in over later cycles) -> countdown -> bch -> acc
  logic [DEPTH-1:0] b_act;
  logic [DEPTH-1:0] b_wpend;   // AW reserved, W beats still arriving
  logic [3:0]       b_id  [DEPTH];
  int               b_tmr [DEPTH];
  int unsigned      b_seq [DEPTH];   // AW-accept order (AXI4 B ordering)
  logic             b_vld;
  apu_dma_axi_b_chan_t bch;
  int               b_ch;

  // pending-write tracker: the one AW currently receiving W beats.
  // apmem serialises writes on the ID-less W channel, so at most one AW
  // awaits W data at a time.  pw_* holds its base/len/id/b-slot/beat count.
  logic             pw_act;
  logic [12:0]      pw_widx;   // word index of beat 0
  int               pw_len;    // aw.len (beats-1)
  logic [3:0]       pw_id;
  int               pw_bslot;  // reserved b-slot for the completion
  int               pw_beat;   // beats received so far
  int               s_widx;    // pw_widx + pw_beat scratch

  int s_idx;

  // deposit w.strb-enabled bytes of d into the 64-bit word at byte
  // address a (already 8-aligned); returns the merged word.
  function automatic logic [63:0] wr_word(input logic [63:0] a,
                                          input logic [63:0] d,
                                          input logic [7:0]  s);
    logic [63:0] nw;
    nw = memw[a[15:3]];
    for (int by = 0; by < 8; by++)
      if (s[by]) nw[8*by +: 8] = d[8*by +: 8];
    return nw;
  endfunction

  // same merge but indexed directly by 64-bit word index (burst beats)
  function automatic logic [63:0] wr_word_idx(input int unsigned idx,
                                              input logic [63:0] d,
                                              input logic [7:0]  s);
    logic [63:0] nw;
    nw = memw[idx[12:0]];
    for (int by = 0; by < 8; by++)
      if (s[by]) nw[8*by +: 8] = d[8*by +: 8];
    return nw;
  endfunction

  wire rd_free = ~(&rd_act);   // at least one read slot free
  wire b_free  = ~(&b_act);    // at least one write slot free

  always_comb begin
    arsp = '0;
    arsp.ar_ready = rd_free && !ar_hold_i;
    // AW is accepted when a B slot is free and no write is mid-W-stream
    // (W has no ID, so only one AW may await data).  W accepts a beat when
    // a burst is awaiting beats (pw_act) or the first beat rides with its
    // AW header (aw_valid && aw_ready this cycle).
    arsp.aw_ready = b_free && !wr_hold_i && !pw_act;
    arsp.w_ready  = !wr_hold_i &&
                    (pw_act || (areq.aw_valid && arsp.aw_ready));
    arsp.r_valid  = r_vld;
    arsp.r        = rch;
    arsp.b_valid  = b_vld;
    arsp.b        = bch;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rd_act <= '0; b_act <= '0; b_wpend <= '0;
      r_vld <= 1'b0; b_vld <= 1'b0; rch <= '0; bch <= '0;
      r_ch <= 0; b_ch <= 0;
      pw_act <= 1'b0; pw_widx <= '0; pw_len <= 0; pw_id <= '0;
      pw_bslot <= 0; pw_beat <= 0;
      ar_n <= 0; r_n <= 0; aw_n <= 0; w_n <= 0; b_n <= 0;
      last_ar_addr <= '0; last_aw_addr <= '0;
      for (int i = 0; i < DEPTH; i++) begin
        rd_id[i] <= '0; rd_idx[i] <= '0; rd_tmr[i] <= 0;
        rd_len[i] <= '0; rd_beat[i] <= '0; rd_seq[i] <= 0;
        b_id[i]  <= '0; b_tmr[i]  <= 0; b_seq[i] <= 0;
      end
    end else begin
      // ---- AR accept: allocate lowest free read slot ----
      if (areq.ar_valid && arsp.ar_ready) begin
        if (areq.ar.burst != axi_pkg::BURST_INCR || areq.ar.len > 8'd15)
          $fatal(1, "SLV: bad read burst len/burst");
        s_idx = -1;
        for (int i = 0; i < DEPTH; i++)
          if (s_idx < 0 && !rd_act[i]) s_idx = i;
        if (s_idx < 0) $fatal(1, "SLV: rd slots exhausted");
        rd_act[s_idx]  <= 1'b1;
        rd_id[s_idx]   <= areq.ar.id;
        rd_idx[s_idx]  <= areq.ar.addr[15:3];
        rd_len[s_idx]  <= areq.ar.len;
        rd_beat[s_idx] <= '0;
        rd_tmr[s_idx]  <= RD_LAT;
        rd_seq[s_idx]  <= ar_n;
        last_ar_addr   <= areq.ar.addr;
        ar_n <= ar_n + 1;
      end

      // ---- write accept: AW arms the pending-write tracker + reserves a
      // B slot; W beats commit bytes.  A write's first W beat (beat0) may
      // be accepted in the same cycle as its AW header; the remaining
      // beats of a burst stream on later cycles while pw_act tracks them
      // (apmem serialises W, so only one AW awaits data at a time -> the
      // pw_* tracker is a single instance).
      begin
        bit aw_hs = areq.aw_valid && arsp.aw_ready;
        bit w_hs  = areq.w_valid  && arsp.w_ready;
        if (aw_hs) begin
          if (pw_act) $fatal(1, "SLV: AW while write burst W pending");
          if (areq.aw.burst != axi_pkg::BURST_INCR || areq.aw.len > 8'd15)
            $fatal(1, "SLV: bad write burst len/burst");
          s_idx = -1;
          for (int i = 0; i < DEPTH; i++)
            if (s_idx < 0 && !b_act[i]) s_idx = i;
          if (s_idx < 0) $fatal(1, "SLV: b slots exhausted");
          b_act[s_idx] <= 1'b1;
          b_wpend[s_idx]<= 1'b1;               // B held until W completes
          b_id[s_idx]  <= areq.aw.id;
          b_tmr[s_idx]<= 0;                  // armed when last W beat lands
          b_seq[s_idx] <= aw_n;
          last_aw_addr  <= areq.aw.addr;
          aw_n <= aw_n + 1;
          pw_act   <= 1'b1;
          pw_widx  <= areq.aw.addr[15:3];
          pw_len   <= areq.aw.len;
          pw_id    <= areq.aw.id;
          pw_bslot <= s_idx;
          pw_beat  <= 0;
        end
        if (w_hs) begin
          if (aw_hs) begin
            // beat0 riding with the AW header: WLAST is 1 only for a
            // single-beat write (aw.len==0); a burst's first beat has
            // w.last==0 and streams the rest under pw_act.
            if (areq.w.last != (areq.aw.len == 0)) $fatal(1,"bad first WLAST");
            memw[areq.aw.addr[15:3]] <=
                wr_word(areq.aw.addr, areq.w.data, areq.w.strb);
            w_n <= w_n + 1;
            if (areq.aw.len == 0) begin
              b_tmr[s_idx]    <= WR_LAT;
              b_wpend[s_idx]  <= 1'b0;
              pw_act <= 1'b0;                // overrides the arm above
            end else pw_beat <= 1;            // beat0 consumed; next is 1
          end else if (pw_act) begin
            // burst W beat: WLAST is 1 only on the final beat; commit at
            // base+beat and arm B when the last one lands.
            if (areq.w.last != (pw_beat == pw_len)) $fatal(1,"bad burst WLAST");
            s_widx = pw_widx + pw_beat;
            memw[s_widx[12:0]] <=
                wr_word_idx(s_widx, areq.w.data, areq.w.strb);
            w_n <= w_n + 1;
            if (pw_beat == pw_len) begin
              b_tmr[pw_bslot]   <= WR_LAT;
              b_wpend[pw_bslot] <= 1'b0;
              pw_act <= 1'b0;
            end
            pw_beat <= pw_beat + 1;
          end else begin
            $fatal(1, "SLV: W beat with no pending write");
          end
        end
      end

      // ---- latency countdowns ----
      for (int i = 0; i < DEPTH; i++) begin
        if (rd_act[i] && rd_tmr[i] > 0) rd_tmr[i] <= rd_tmr[i] - 1;
        if (b_act[i]  && b_tmr[i]  > 0) b_tmr[i]  <= b_tmr[i]  - 1;
      end

      // ---- load next due R beat: smallest AR-accept seq among due ----
      // slots -> global AR order, which guarantees AXI4 per-ID ordering
      // (same-id beats can never overtake an older same-id beat).
      if (!r_vld) begin
        s_idx = -1;
        for (int i = 0; i < DEPTH; i++)
          if (rd_act[i] && rd_tmr[i] == 0 &&
              (s_idx < 0 || rd_seq[i] < rd_seq[s_idx])) s_idx = i;
        if (s_idx >= 0) begin
          r_vld <= 1'b1;
          r_ch  <= s_idx;
          rch   <= '0;
          s_ridx       = rd_idx[s_idx] + rd_beat[s_idx];
          rch.id       <= rd_id[s_idx];
          rch.data     <= memw[s_ridx[12:0]];
          rch.resp     <= axi_pkg::RESP_OKAY;
          rch.last     <= (rd_beat[s_idx] == rd_len[s_idx]);
          rch.user     <= '0;
        end
      end
      // ---- R beat accepted by the master ----
      if (r_vld && areq.r_ready) begin
        r_vld <= 1'b0;
        if (rd_beat[r_ch] == rd_len[r_ch])
          rd_act[r_ch] <= 1'b0;          // burst complete
        else begin
          rd_beat[r_ch] <= rd_beat[r_ch] + 1;
          rd_tmr[r_ch]  <= RD_LAT;       // inter-beat latency
        end
        r_n <= r_n + 1;
      end

      // ---- load next due B beat: smallest AW-accept seq among due ----
      if (!b_vld) begin
        s_idx = -1;
        for (int i = 0; i < DEPTH; i++)
          if (b_act[i] && !b_wpend[i] && b_tmr[i] == 0 &&
              (s_idx < 0 || b_seq[i] < b_seq[s_idx])) s_idx = i;
        if (s_idx >= 0) begin
          b_vld <= 1'b1;
          b_ch  <= s_idx;
          bch   <= '0;
          bch.id    <= b_id[s_idx];
          bch.resp  <= axi_pkg::RESP_OKAY;
          bch.user  <= '0;
        end
      end
      // ---- B beat accepted by the master ----
      if (b_vld && areq.b_ready) begin
        b_vld      <= 1'b0;
        b_act[b_ch] <= 1'b0;
        b_n <= b_n + 1;
      end
    end
  end
endmodule
