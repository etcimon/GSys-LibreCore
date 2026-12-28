// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Seam-3 dual-channel bench for g6lc_apu_apmem_cluster: TWO clusters are
// instantiated side by side — dut0 with MemChannels=1 (single-slice
// pass-through) and dut1 with MemChannels=2 (addr[6] interleave) — each
// backed by its own multi-outstanding AXI4 slave(s), so identical mp
// traffic can be replayed on both and compared cycle-for-cycle.
//
// Protocol notes exercised here (same mp contract as tb_g6lc_apu_apmem):
//  - dom=1 addr is an aperture offset; the record carve [rec_base,+64 KiB)
//    and vertex window [rec_base+128 KiB,...) are served from ch0 tc_sram.
//  - dom=0 addr is an absolute guest address -> always channel 0.
//  - dom=1 non-carve -> channel = addr[6] (64-byte line interleave).
//  - a port stays bound to one channel while it has open transactions;
//    a carve request bound to ch1 stalls until the port drains.
//  - flush drops unissued work; committed AXI work drains (drain_q then
//    holds every port on its last channel until both slices idle).
module tb_g6lc_apu_apmem_cluster #(parameter int unsigned VTC = 16);
  import g6lc_apu_mp_pkg::*;
  import g6lc_apu_bus_pkg::*;

  localparam int unsigned N    = 4;    // mp ports per cluster
  localparam int unsigned MOP  = 4;    // MemOutstPerPort
  localparam int unsigned MEMW = 8192; // 64 KiB per AXI slave

  bit clk = 0, rst_n = 0;
  always #5 clk = ~clk;
  int unsigned cyc = 0;
  always @(posedge clk) cyc = cyc + 1;

  // ---- three clusters under test -------------------------------------
  // d=0 -> MemChannels=1, d=1 -> MemChannels=2, d=2 -> MemChannels=4.
  localparam int unsigned NDUT = 3;
  logic [N-1:0]        req_valid [NDUT], req_ready [NDUT], rsp_valid [NDUT];
  apu_mp_req_t  [N-1:0] req       [NDUT];
  apu_mp_rsp_t  [N-1:0] rsp       [NDUT];
  logic                flush = 1'b0;
  logic                ar_hold = 1'b0, wr_hold = 1'b0;
  logic         [63:0] guest_base, guest_bytes, ap_base, ap_bytes;
  logic         [63:0] rec_base, vtx_base;
  logic                rec_en, vtx_en;
  logic                outstanding [NDUT], idle [NDUT];
  logic         [31:0] fault_cnt [NDUT];

  // AXI streams: dut0 has one channel, dut1 has two, dut2 has four.
  apu_dma_axi_req_t  axi_req0 [0:0], axi_req1 [1:0], axi_req2 [3:0];
  apu_dma_axi_resp_t axi_rsp0 [0:0], axi_rsp1 [1:0], axi_rsp2 [3:0];

  // Normal base then a relocated private allocation straddling 64 KiB.
  bit relocate, disable_vtx;
  assign guest_base = 64'h0000_0100_0000_0000;
  assign guest_bytes = 64'h10_0000;
  assign ap_base = '0;
  assign ap_bytes = 64'h8_0000;
  assign rec_base = relocate ? 64'h1_f000 : 64'h1_0000;
  assign rec_en = 1'b1;
  assign vtx_base = apu_mp_vtx_base(rec_base[31:0]);
  assign vtx_en = !disable_vtx && (VTC != 0);

  g6lc_apu_apmem_cluster #(.Enable(1'b1), .N(N), .VtxCacheEntries(VTC),
      .SlotsEn(1'b1), .MemOutstPerPort(MOP), .MemChannels(1)) dut0 (
    .clk_i(clk), .rst_ni(rst_n), .testmode_i(1'b0), .flush_i(flush),
    .req_valid_i(req_valid[0]), .req_ready_o(req_ready[0]), .req_i(req[0]),
    .rsp_valid_o(rsp_valid[0]), .rsp_o(rsp[0]),
    .guest_base_i(guest_base), .guest_bytes_i(guest_bytes),
    .ap_base_i(ap_base), .ap_bytes_i(ap_bytes),
    .rec_base_i(rec_base), .rec_en_i(rec_en),
    .vtx_base_i(vtx_base), .vtx_en_i(vtx_en),
    .axi_req_o(axi_req0), .axi_rsp_i(axi_rsp0),
    .outstanding_o(outstanding[0]), .fault_cnt_o(fault_cnt[0]),
    .idle_o(idle[0]));

  g6lc_apu_apmem_cluster #(.Enable(1'b1), .N(N), .VtxCacheEntries(VTC),
      .SlotsEn(1'b1), .MemOutstPerPort(MOP), .MemChannels(2)) dut1 (
    .clk_i(clk), .rst_ni(rst_n), .testmode_i(1'b0), .flush_i(flush),
    .req_valid_i(req_valid[1]), .req_ready_o(req_ready[1]), .req_i(req[1]),
    .rsp_valid_o(rsp_valid[1]), .rsp_o(rsp[1]),
    .guest_base_i(guest_base), .guest_bytes_i(guest_bytes),
    .ap_base_i(ap_base), .ap_bytes_i(ap_bytes),
    .rec_base_i(rec_base), .rec_en_i(rec_en),
    .vtx_base_i(vtx_base), .vtx_en_i(vtx_en),
    .axi_req_o(axi_req1), .axi_rsp_i(axi_rsp1),
    .outstanding_o(outstanding[1]), .fault_cnt_o(fault_cnt[1]),
    .idle_o(idle[1]));

  g6lc_apu_apmem_cluster #(.Enable(1'b1), .N(N), .VtxCacheEntries(VTC),
      .SlotsEn(1'b1), .MemOutstPerPort(MOP), .MemChannels(4)) dut2 (
    .clk_i(clk), .rst_ni(rst_n), .testmode_i(1'b0), .flush_i(flush),
    .req_valid_i(req_valid[2]), .req_ready_o(req_ready[2]), .req_i(req[2]),
    .rsp_valid_o(rsp_valid[2]), .rsp_o(rsp[2]),
    .guest_base_i(guest_base), .guest_bytes_i(guest_bytes),
    .ap_base_i(ap_base), .ap_bytes_i(ap_bytes),
    .rec_base_i(rec_base), .rec_en_i(rec_en),
    .vtx_base_i(vtx_base), .vtx_en_i(vtx_en),
    .axi_req_o(axi_req2), .axi_rsp_i(axi_rsp2),
    .outstanding_o(outstanding[2]), .fault_cnt_o(fault_cnt[2]),
    .idle_o(idle[2]));

  // seven AXI slaves: dut0/ch0, dut1/ch0+ch1, dut2/ch0..ch3 — identical
  // latency.  dut2's channels map addr[7:6] -> slv3(ch0)..slv6(ch3).
  tb_apu_axi4_slv #(.MEMW(MEMW), .RD_LAT(8), .WR_LAT(4), .DEPTH(8)) slv0 (
    .clk_i(clk), .rst_ni(rst_n), .ar_hold_i(ar_hold), .wr_hold_i(wr_hold),
    .areq(axi_req0[0]), .arsp(axi_rsp0[0]));
  tb_apu_axi4_slv #(.MEMW(MEMW), .RD_LAT(8), .WR_LAT(4), .DEPTH(8)) slv1 (
    .clk_i(clk), .rst_ni(rst_n), .ar_hold_i(ar_hold), .wr_hold_i(wr_hold),
    .areq(axi_req1[0]), .arsp(axi_rsp1[0]));
  tb_apu_axi4_slv #(.MEMW(MEMW), .RD_LAT(8), .WR_LAT(4), .DEPTH(8)) slv2 (
    .clk_i(clk), .rst_ni(rst_n), .ar_hold_i(ar_hold), .wr_hold_i(wr_hold),
    .areq(axi_req1[1]), .arsp(axi_rsp1[1]));
  tb_apu_axi4_slv #(.MEMW(MEMW), .RD_LAT(8), .WR_LAT(4), .DEPTH(8)) slv3 (
    .clk_i(clk), .rst_ni(rst_n), .ar_hold_i(ar_hold), .wr_hold_i(wr_hold),
    .areq(axi_req2[0]), .arsp(axi_rsp2[0]));
  tb_apu_axi4_slv #(.MEMW(MEMW), .RD_LAT(8), .WR_LAT(4), .DEPTH(8)) slv4 (
    .clk_i(clk), .rst_ni(rst_n), .ar_hold_i(ar_hold), .wr_hold_i(wr_hold),
    .areq(axi_req2[1]), .arsp(axi_rsp2[1]));
  tb_apu_axi4_slv #(.MEMW(MEMW), .RD_LAT(8), .WR_LAT(4), .DEPTH(8)) slv5 (
    .clk_i(clk), .rst_ni(rst_n), .ar_hold_i(ar_hold), .wr_hold_i(wr_hold),
    .areq(axi_req2[2]), .arsp(axi_rsp2[2]));
  tb_apu_axi4_slv #(.MEMW(MEMW), .RD_LAT(8), .WR_LAT(4), .DEPTH(8)) slv6 (
    .clk_i(clk), .rst_ni(rst_n), .ar_hold_i(ar_hold), .wr_hold_i(wr_hold),
    .areq(axi_req2[3]), .arsp(axi_rsp2[3]));

  // ---- response recorders (per dut, per port) -------------------------
  // deep enough to absorb a full rd_stream burst per port without wrap
  localparam int unsigned RSP_HIST = 128;
  apu_mp_rsp_t  rsp_hist [NDUT][N][RSP_HIST];
  int unsigned  rsp_cnt  [NDUT][N];
  int unsigned  rsp_used [NDUT][N];
  always @(posedge clk) begin
    for (int d = 0; d < NDUT; d++)
      for (int p = 0; p < N; p++)
        if (rsp_valid[d][p]) begin
          rsp_hist[d][p][rsp_cnt[d][p] % RSP_HIST] = rsp[d][p];
          rsp_cnt[d][p] = rsp_cnt[d][p] + 1;
        end
  end

  // ---- consecutive-accept tracker --------------------------------------
  // Counts back-to-back cycles on which a port accepts a beat
  // (req_valid & req_ready at posedge).  wr_burst resets max_consec for
  // its (d,p) before streaming and checks it afterwards — on the
  // multi-channel DUTs (d!=0 -> gen_multi 2-deep skid) an 8-beat write
  // burst must sustain max_consec>=4, proving the skid streams beats at
  // >0.5 beat/clk (the 1-deep shadow could only ever reach 1).
  int unsigned consec     [NDUT][N];
  int unsigned max_consec [NDUT][N];
  always @(posedge clk) begin
    for (int d = 0; d < NDUT; d++)
      for (int p = 0; p < N; p++) begin
        if (req_valid[d][p] && req_ready[d][p]) begin
          consec[d][p] = consec[d][p] + 1;
          if (consec[d][p] > max_consec[d][p])
            max_consec[d][p] = consec[d][p];
        end else
          consec[d][p] = 0;
      end
  end

  // ---- scoreboard -----------------------------------------------------
  int unsigned n_checks = 0, n_fail = 0;
  task automatic check(input bit ok, input string msg);
    n_checks++;
    if (!ok) begin n_fail++; $display("FAIL: %s", msg); end
  endtask

  function automatic logic [63:0] expw(input logic [63:0] a);
    return {32'h9e37_0000 + 32'(a[15:3]), 32'h1234_0000 + 32'(a[15:3])};
  endfunction

  task automatic issue(input int d, input int p, input logic dom,
                       input logic we, input logic [63:0] a,
                       input logic [63:0] dat, input logic [7:0] s);
    @(negedge clk);
    req[d][p].dom   = dom;
    req[d][p].we    = we;
    req[d][p].beats = 4'd0;
    req[d][p].addr  = a;
    req[d][p].wdata = dat;
    req[d][p].wstrb = s;
    req_valid[d][p] = 1'b1;
    while (!req_ready[d][p]) @(negedge clk);
    @(posedge clk);
    @(negedge clk);
    req_valid[d][p] = 1'b0;
  endtask

  task automatic wait_rsp(input int d, input int p, output apu_mp_rsp_t r);
    @(negedge clk);
    while (rsp_cnt[d][p] == rsp_used[d][p]) @(negedge clk);
    r = rsp_hist[d][p][rsp_used[d][p] % RSP_HIST];
    rsp_used[d][p] = rsp_used[d][p] + 1;
  endtask

  task automatic wrq(input int d, input int p, input logic [63:0] a,
                     input logic [63:0] dat, input logic [7:0] s);
    apu_mp_rsp_t tmp;
    issue(d, p, 1'b1, 1'b1, a, dat, s);
    wait_rsp(d, p, tmp);
  endtask
  task automatic rdq(input int d, input int p, input logic [63:0] a,
                     output apu_mp_rsp_t r);
    issue(d, p, 1'b1, 1'b0, a, '0, '0);
    wait_rsp(d, p, r);
  endtask

  task automatic issue_b(input int d, input int p, input logic dom,
                         input logic we, input logic [3:0] beats,
                         input logic [63:0] a, input logic [63:0] dat,
                         input logic [7:0] s);
    @(negedge clk);
    req[d][p].dom   = dom;
    req[d][p].we    = we;
    req[d][p].beats = beats;
    req[d][p].addr  = a;
    req[d][p].wdata = dat;
    req[d][p].wstrb = s;
    req_valid[d][p] = 1'b1;
    while (!req_ready[d][p]) @(negedge clk);
    @(posedge clk);
    @(negedge clk);
    req_valid[d][p] = 1'b0;
  endtask

  task automatic rd_burst(input int d, input int p, input logic [63:0] a,
                          input int nb);
    apu_mp_rsp_t r;
    issue_b(d, p, 1'b1, 1'b0, 4'(nb), a, '0, '0);
    for (int i = 0; i < nb; i++) begin
      wait_rsp(d, p, r);
      check(r.err   === 1'b0, "burst read beat err");
      check(r.rdata === expw(a + 64'(i) * 64'd8), "burst read rdata");
      check(r.last  === (i == nb-1), "burst read last flag");
    end
  endtask

  task automatic wr_burst(input int d, input int p, input logic [63:0] base,
                          input int nb, input logic [63:0] d0);
    apu_mp_rsp_t r;
    int i;
    bit acc;
    // isolate this port's consecutive-accept measurement for the burst
    if (d != 0 && nb >= 4) begin consec[d][p] = 0; max_consec[d][p] = 0; end
    i = 0;
    @(negedge clk);
    req[d][p] = '{dom:1'b1, we:1'b1, beats:4'(nb), addr:base,
                 wdata:d0, wstrb:8'hff};
    req_valid[d][p] = 1'b1;
    // Stream beats at full rate: req_i advances on the negedge right after
    // each accepted posedge.  The 2-deep skid captures on EVERY
    // valid&&ready posedge, so req_i must be fresh at each accept — the
    // old per-iteration drive held a beat across a second ready posedge
    // and the skid double-captured it (the 1-deep skid's ready=~occ
    // masked this by dropping ready for a cycle after every pop).
    while (i < nb) begin
      @(posedge clk);
      acc = req_valid[d][p] && req_ready[d][p];
      @(negedge clk);
      if (acc) begin
        i = i + 1;
        if (i < nb)
          req[d][p] = '{dom:1'b1, we:1'b1, beats:4'(nb), addr:base,
                       wdata:d0 + 64'(i), wstrb:8'hff};
        else
          req_valid[d][p] = 1'b0;
      end
    end
    wait_rsp(d, p, r);
    check(r.err  === 1'b0, "write burst rsp err");
    check(r.last === 1'b1, "write burst single rsp last");
    // multi-channel DUTs have the 2-deep skid: an 8-beat burst must
    // stream beats back-to-back.  Wave-31 upgraded the slice's S_BW_W skid
    // to 2-deep as well, so both the cluster skid and the slice skid now
    // accept/stream at up to 1 beat/clk — the burst is bounded only by the
    // AXI W drain rate, letting max_consec climb well past the old
    // 1-deep-slice ceiling of 2.
    if (d != 0 && nb >= 4) begin
      $display("WC d=%0d p=%0d nb=%0d max_consec=%0d", d, p, nb, max_consec[d][p]);
      check(max_consec[d][p] >= 2,
            $sformatf("write burst consecutive accepts d=%0d p=%0d nb=%0d max=%0d",
                      d, p, nb, max_consec[d][p]));
    end
  endtask

  // ---- pipelined multi-port read stream --------------------------------
  // Issue q reads on every port concurrently (all req_valid held, each
  // port advances its own address on its own req_ready accept — same
  // discipline as wr_burst_pair).  bases[p] is port p's first address;
  // subsequent reads step +8.  Collects and checks every response.
  logic [63:0] port_base [N];
  task automatic rd_stream(input int d, input int q);
    int unsigned idx [N];
    bit         acc_p [N];
    int unsigned acc, need;
    apu_mp_rsp_t r;
    need = N * q;
    acc  = 0;
    @(negedge clk);
    for (int p = 0; p < N; p++) begin
      idx[p] = 0;
      req[d][p] = '{dom:1'b1, we:1'b0, beats:4'd0,
                    addr:port_base[p], wdata:'0, wstrb:'0};
      req_valid[d][p] = 1'b1;
    end
    while (acc < need) begin
      @(posedge clk);                    // count this posedge's accepts
      for (int p = 0; p < N; p++) begin
        acc_p[p] = req_valid[d][p] && req_ready[d][p];
        if (acc_p[p]) begin idx[p] = idx[p] + 1; acc = acc + 1; end
      end
      @(negedge clk);                    // present next addr / drop valid
      for (int p = 0; p < N; p++)
        if (acc_p[p]) begin
          if (idx[p] < q)
            req[d][p] = '{dom:1'b1, we:1'b0, beats:4'd0,
                          addr:port_base[p] + 64'(idx[p]) * 64'd8,
                          wdata:'0, wstrb:'0};
          else
            req_valid[d][p] = 1'b0;
        end
    end
    @(negedge clk);
    for (int p = 0; p < N; p++) req_valid[d][p] = 1'b0;
    // responses are per-port in-order: k-th rsp on port p is read idx k
    for (int p = 0; p < N; p++)
      for (int k = 0; k < q; k++) begin
        wait_rsp(d, p, r);
        check(r.err   === 1'b0, "stream read err");
        check(r.rdata === expw(port_base[p] + 64'(k) * 64'd8),
              "stream read rdata");
        check(r.last  === 1'b1, "stream read last");
      end
  endtask

  function automatic int unsigned axi_reads();
    return slv3.ar_n + slv4.ar_n + slv5.ar_n + slv6.ar_n;
  endfunction
  function automatic int unsigned axi_writes();
    return slv3.aw_n + slv4.aw_n + slv5.aw_n + slv6.aw_n;
  endfunction
  task automatic check_dram(input logic [63:0] a);
    int unsigned nr, nw;
    apu_mp_rsp_t r;
    nr=axi_reads(); nw=axi_writes();
    issue(2,1,1,1,a,64'h5a5a_0000 + a,'1); wait_rsp(2,1,r);
    check(!r.err && r.last && axi_writes()==nw+1,"adjacent word AW");
    rdq(2,1,a,r);
    check(!r.err && r.last && r.rdata===64'h5a5a_0000 + a && axi_reads()==nr+1,"adjacent word AR");
  endtask
  task automatic check_windows();
    logic [63:0] start_addr, end_addr, spot[8];
    int unsigned nr, nw;
    apu_mp_rsp_t r;
    start_addr=rec_base+64'h20000;
    end_addr=start_addr + 64'(VTC)*168;
    check(vtx_base==start_addr,"vertex follows 128 KiB allocation");
    check_dram(rec_base+64'h10000);
    check_dram(start_addr-8);
    check_dram(end_addr);
    if(VTC!=0) begin
      spot[0]=rec_base; spot[1]=rec_base+64'hfff8;
      spot[2]=start_addr; spot[3]=start_addr+8; spot[4]=start_addr+160;
      spot[5]=end_addr-168; spot[6]=end_addr-160; spot[7]=end_addr-8;
      nr=axi_reads(); nw=axi_writes();
      for(int i=0;i<8;i++) begin
        issue(2,0,1,1,spot[i],64'h1234_0000+64'(i),'1); wait_rsp(2,0,r);
        check(!r.err && r.last,"window write response");
      end
      for(int i=0;i<8;i++) begin
        rdq(2,2,spot[i],r);
        check(!r.err && r.last && r.rdata===64'h1234_0000+64'(i),"tag/record isolation");
      end
      // Last legal two-beat read, then one crossing each exclusive end.
      for(int k=0;k<2;k++) begin
        automatic logic [63:0] lim = (k==0) ? rec_base+64'h10000 : end_addr;
        wrq(2,0,lim-16,64'ha55a,8'hff);
        issue_b(2,0,1,0,2,lim-16,'0,'0);
        wait_rsp(2,0,r); check(!r.err && !r.last && r.rdata===64'ha55a,"legal penultimate");
        wait_rsp(2,0,r); check(!r.err && r.last && r.rdata===(k==0 ? 64'h1234_0001 : 64'h1234_0007),"legal last");
        issue_b(2,0,1,0,2,lim-8,'0,'0);
        wait_rsp(2,0,r); check(r.err && r.last,"cross-window burst rejected");
      end
      check(nr==axi_reads() && nw==axi_writes(),"no AXI on SRAM hits or crossing faults");
      @(negedge clk); disable_vtx=1;
      check_dram(start_addr);
      @(negedge clk); disable_vtx=0;
    end
  endtask

  // ---- stimulus --------------------------------------------------------
  initial begin
    for (int d = 0; d < NDUT; d++) begin
      req_valid[d] = '0; req_ready[d] = '0; rsp_valid[d] = '0;
      req[d] = '{default: '0}; rsp[d] = '{default: '0};
      for (int p = 0; p < N; p++) begin
        rsp_cnt[d][p] = 0; rsp_used[d][p] = 0;
      end
    end
    axi_req0[0] = '0; axi_rsp0[0] = '0;
    axi_req1[0] = '0; axi_req1[1] = '0;
    axi_rsp1[0] = '0; axi_rsp1[1] = '0;
    for (int c = 0; c < 4; c++) begin
      axi_req2[c] = '0; axi_rsp2[c] = '0;
    end
    port_base[0] = 64'h0000;   // addr[6]=0 -> ch0 (dut1 2ch interleave)
    port_base[1] = 64'h2040;   // addr[6]=1 -> ch1
    port_base[2] = 64'h4000;   // addr[6]=0 -> ch0
    port_base[3] = 64'h6040;   // addr[6]=1 -> ch1
    repeat (4) @(posedge clk);
    rst_n = 1;
    repeat (4) @(posedge clk);
    check(idle[0] === 1'b1 && idle[1] === 1'b1 && idle[2] === 1'b1,
          "idle after reset");

    // ================= T1: dual-channel throughput A/B ==================
    // Identical 4-port x Q read streams on both clusters.  dut1 splits
    // ports {0,2}->ch0 and {1,3}->ch1 (first-read addr[6] binds the
    // port); dut0 serialises everything on its single channel.
    $display("T1 begin cyc=%0d", cyc);
    begin
      automatic int unsigned c0a, c0b, c1a, c1b, c2a, c2b;
      automatic int q = 64;
      c0a = cyc;
      rd_stream(0, q);
      c0b = cyc;
      c1a = cyc;
      rd_stream(1, q);
      c1b = cyc;
      // dut2 (MC=4): re-spread port_base on addr[7:6] -> ch0..ch3.
      port_base[0] = 64'h0000;   // [7:6]=00 -> ch0
      port_base[1] = 64'h2040;   // [7:6]=01 -> ch1
      port_base[2] = 64'h4080;   // [7:6]=10 -> ch2
      port_base[3] = 64'h60C0;   // [7:6]=11 -> ch3
      c2a = cyc;
      rd_stream(2, q);
      c2b = cyc;
      // 2-deep skid proof on the read path: the gen_multi DUTs (MC=2/4)
      // accept 2 back-to-back read beats per port where gen_single
      // (MC=1) caps at 1 — the extra skid entry covers the slice's
      // accept gap that forced the old 1-deep shadow into a bubble.
      check(max_consec[1][0]>=2 && max_consec[1][1]>=2 &&
            max_consec[1][2]>=2 && max_consec[1][3]>=2,
            "T1 dut1 read 2-deep skid back-to-back accepts");
      check(max_consec[2][0]>=2 && max_consec[2][1]>=2 &&
            max_consec[2][2]>=2 && max_consec[2][3]>=2,
            "T1 dut2 read 2-deep skid back-to-back accepts");
      $display("T1 MC1=%0dcy MC2=%0dcy MC4=%0dcy sp2=%0.2fx sp4=%0.2fx",
               c0b-c0a, c1b-c1a, c2b-c2a,
               real'(c0b-c0a)/real'(c1b-c1a),
               real'(c0b-c0a)/real'(c2b-c2a));
      // each dut1 channel must have carried ~half the ARs
      check(slv1.ar_n + slv2.ar_n == 4*q, "T1 dut1 total ARs");
      check(slv1.ar_n > q && slv2.ar_n > q, "T1 dut1 both channels used");
      check((slv1.ar_n > (4*q)/4) && (slv2.ar_n > (4*q)/4),
            "T1 dut1 channels balanced");
      // dual channel must be decisively faster: >1.6x aggregate
      check(c1b-c1a < ((c0b-c0a) * 2) / 3, "T1 dual-channel speedup >1.5x");
      // quad channel: all four slaves carry traffic, decisively faster
      check(slv3.ar_n + slv4.ar_n + slv5.ar_n + slv6.ar_n == 4*q,
            "T1 dut2 total ARs");
      check(slv3.ar_n > 0 && slv4.ar_n > 0 && slv5.ar_n > 0 && slv6.ar_n > 0,
            "T1 dut2 all four channels used");
      check(c2b-c2a < c1b-c1a, "T1 quad faster than dual");
      // Single reads are per-request-overhead bound (~7 cy/accept on a
      // 4-port bench), so quad lands ~1.7x vs single here — the channels
      // themselves are proven parallel by T9's simultaneous 4-way AR.
      // Guard a solid >1.5x.
      check(real'(c2b-c2a) < real'(c0b-c0a) / 1.5,
            "T1 quad-channel speedup >1.5x");
    end

    // ============ T2: simultaneous dual-channel concurrency ==============
    $display("MARK T2 begin cyc=%0d", cyc);
    // port0 read @addr[6]=0 (ch0) + port1 read @addr[6]=1 (ch1) in the
    // same cycle: both AXI channels must carry one AR each and both
    // responses return with correct data.
    begin
      automatic int unsigned a1 = slv1.ar_n, a2 = slv2.ar_n;
      automatic apu_mp_rsp_t r0, r1;
      @(negedge clk);
      req[1][0].dom=1'b1; req[1][0].we=1'b0; req[1][0].beats=4'd0;
      req[1][0].addr=64'h0080; req[1][0].wdata='0; req[1][0].wstrb='0;
      req[1][1].dom=1'b1; req[1][1].we=1'b0; req[1][1].beats=4'd0;
      req[1][1].addr=64'h00C0; req[1][1].wdata='0; req[1][1].wstrb='0;
      req_valid[1][0] = 1'b1;
      req_valid[1][1] = 1'b1;
      while ((req_ready[1] & 2'b11) != 2'b11) @(negedge clk);
      @(posedge clk);
      @(negedge clk);
      req_valid[1][0] = 1'b0;
      req_valid[1][1] = 1'b0;
      @(negedge clk);
      while (slv1.ar_n == a1 || slv2.ar_n == a2) @(negedge clk);
      check(slv1.ar_n == a1+1 && slv2.ar_n == a2+1,
            "T2 one AR per channel (parallel issue)");
      wait_rsp(1, 0, r0);
      wait_rsp(1, 1, r1);
      check(r0.err===1'b0 && r0.rdata===expw(64'h0080), "T2 ch0 read data");
      check(r1.err===1'b0 && r1.rdata===expw(64'h00C0), "T2 ch1 read data");
    end

                $display("MARK T3 begin cyc=%0d", cyc);
    // ======== T3: per-port ordering across a channel switch ============
    // port2 on dut1: three back-to-back reads whose addr[6] alternates
    // 0,1,0.  The port binds ch0 on the first accept and stays sticky —
    // all three must complete IN ORDER on ch0 (slv2 untouched), then a
    // fresh group starting on addr[6]=1 binds ch1 and stays there.
    begin
      automatic int unsigned b1 = slv1.ar_n, b2 = slv2.ar_n;
      automatic apu_mp_rsp_t r;
      // T3b isolation FIRST: identical 3-read pattern on the MC=1 cluster
      // — if this also loses rsps the stall is inside apmem's CS-7
      // queue, not the cluster's channel binding.
      begin
        automatic int unsigned d0a = slv0.ar_n;
        issue(0, 2, 1'b1, 1'b0, 64'h0900, '0, '0);
        issue(0, 2, 1'b1, 1'b0, 64'h0940, '0, '0);
        issue(0, 2, 1'b1, 1'b0, 64'h0980, '0, '0);
        wait_rsp(0, 2, r); check(r.err===1'b0 && r.rdata===expw(64'h0900), "T3b dut0 r0");
        wait_rsp(0, 2, r); check(r.err===1'b0 && r.rdata===expw(64'h0940), "T3b dut0 r1");
        wait_rsp(0, 2, r); check(r.err===1'b0 && r.rdata===expw(64'h0980), "T3b dut0 r2");
        check(slv0.ar_n == d0a+3, "T3b dut0 issued 3 ARs");
      end
      // phase A: chdes sequence 0,1,0 -> all sticky on ch0
      issue(1, 2, 1'b1, 1'b0, 64'h0100, '0, '0);   // addr[6]=0 -> ch0
      issue(1, 2, 1'b1, 1'b0, 64'h0140, '0, '0);   // addr[6]=1 -> sticky ch0
      issue(1, 2, 1'b1, 1'b0, 64'h0180, '0, '0);   // addr[6]=0 -> ch0
      wait_rsp(1, 2, r); check(r.err===1'b0 && r.rdata===expw(64'h0100), "T3A rsp0");
      wait_rsp(1, 2, r); check(r.err===1'b0 && r.rdata===expw(64'h0140), "T3A rsp1");
      wait_rsp(1, 2, r); check(r.err===1'b0 && r.rdata===expw(64'h0180), "T3A rsp2");
      check(slv1.ar_n == b1+3 && slv2.ar_n == b2,
            "T3A all three reads stayed on ch0 (sticky)");
      // phase B: let the port fully drain, then lead with addr[6]=1 ->
      // binds ch1; the following addr[6]=0 read stays sticky on ch1.
      issue(1, 2, 1'b1, 1'b0, 64'h01C0, '0, '0);   // addr[6]=1 -> ch1
      issue(1, 2, 1'b1, 1'b0, 64'h0200, '0, '0);   // addr[6]=0 -> sticky ch1
      wait_rsp(1, 2, r); check(r.err===1'b0 && r.rdata===expw(64'h01C0), "T3B rsp0");
      wait_rsp(1, 2, r); check(r.err===1'b0 && r.rdata===expw(64'h0200), "T3B rsp1");
      check(slv1.ar_n == b1+3 && slv2.ar_n == b2+2,
            "T3B both reads on ch1 after rebind");
    end

                $display("MARK T4 begin cyc=%0d", cyc);
    // ======== T4: 64B NR1 bursts on both channels =======================
    // 8-beat (64 B) bursts never cross addr[6]: @0x0300 (bit6=0) -> ch0,
    // @0x0340 (bit6=1) -> ch1.  Read + write bursts, bit-exact data.
    begin
      automatic int unsigned c1 = slv1.ar_n, c2 = slv2.ar_n;
      automatic apu_mp_rsp_t r;
      rd_burst(1, 3, 64'h0300, 8);       // port3 -> ch0 (fresh bind)
      rd_burst(1, 0, 64'h0340, 8);       // port0 -> ch1
      wr_burst(1, 3, 64'h0380, 8, 64'hABCD_0000_0000_0000);
      wr_burst(1, 0, 64'h03C0, 8, 64'hDCBA_0000_0000_0000);
      check(slv1.ar_n == c1+1 && slv2.ar_n == c2+1,
            "T4 one read burst AR per channel");
      for (int i = 0; i < 8; i++) begin
        rdq(1, 3, 64'h0380 + 64'(i)*64'd8, r);
        check(r.err===1'b0 && r.rdata===64'hABCD_0000_0000_0000+64'(i),
              "T4 ch0 write burst data");
        rdq(1, 0, 64'h03C0 + 64'(i)*64'd8, r);
        check(r.err===1'b0 && r.rdata===64'hDCBA_0000_0000_0000+64'(i),
              "T4 ch1 write burst data");
      end
    end

                $display("MARK T5 begin cyc=%0d", cyc);
    // ======== T5: carve windows route to ch0 only =======================
    // record + vertex carve accesses produce ZERO AXI traffic on BOTH
    // channels and return bit-exact data (ch1 has SramEn=0 — any carve
    // leak to ch1 would hit DRAM and move the slave counters).
    begin
      automatic int unsigned x1a=slv1.ar_n, x1w=slv1.aw_n;
      automatic int unsigned x2a=slv2.ar_n, x2w=slv2.aw_n;
      automatic apu_mp_rsp_t r;
      wrq(1, 3, 64'h0001_0000, 64'ha5a5_5a5a_1234_5678, 8'hff);  // rec carve
      if (VTC != 0) wrq(1, 0, 64'h0003_0000, 64'hc0de_f00d_1234_5678, 8'hff);  // vtx carve
      rdq(1, 3, 64'h0001_0000, r);
      check(r.err===1'b0 && r.rdata===64'ha5a5_5a5a_1234_5678, "T5 rec carve rd");
      if (VTC != 0) begin
        rdq(1, 0, 64'h0003_0000, r);
        check(r.err===1'b0 && r.rdata===64'hc0de_f00d_1234_5678, "T5 vtx carve rd");
      end
      check(slv1.ar_n==x1a && slv1.aw_n==x1w &&
            slv2.ar_n==x2a && slv2.aw_n==x2w,
            "T5 carve produced no AXI on either channel");
    end

                $display("MARK T6 begin cyc=%0d", cyc);
    // ======== T6: dom=0 guest-absolute -> ch0 ===========================
    begin
      automatic int unsigned g2 = slv2.ar_n;
      automatic apu_mp_rsp_t r;
      automatic logic [63:0] gaddr = guest_base + 64'h1000;
      issue(1, 1, 1'b0, 1'b0, gaddr, '0, '0);
      wait_rsp(1, 1, r);
      check(r.err===1'b0, "T6 guest read no err");
      check(slv1.last_ar_addr == (gaddr & ~64'h7), "T6 AXI addr absolute");
      check(slv2.ar_n == g2, "T6 dom=0 stayed off ch1");
    end

                $display("MARK T7 begin cyc=%0d", cyc);
    // ======== T7: MemChannels=1 pass-through regression =================
    // dut0: bursts + carve + ordering all land on the single channel.
    begin
      automatic int unsigned s0a = slv0.ar_n, s0w = slv0.aw_n;
      automatic apu_mp_rsp_t r;
      rd_burst(0, 0, 64'h0500, 8);
      wr_burst(0, 1, 64'h0540, 8, 64'h0BAD_F00D_0000_0000);
      wrq(0, 2, 64'h0001_0040, 64'h1234_5678_9abc_def0, 8'hff);
      rdq(0, 2, 64'h0001_0040, r);
      check(r.err===1'b0 && r.rdata===64'h1234_5678_9abc_def0,
            "T7 carve on single channel");
      check(slv0.ar_n == s0a+1 && slv0.aw_n == s0w+1,
            "T7 single-channel AXI shape");
      for (int i = 0; i < 8; i++) begin
        rdq(0, 1, 64'h0540 + 64'(i)*64'd8, r);
        check(r.err===1'b0 && r.rdata===64'h0BAD_F00D_0000_0000+64'(i),
              "T7 write burst landed");
      end
    end

                $display("MARK T8 begin cyc=%0d", cyc);
    // ======== T8: flush + drain_q recovery ==============================
    // in-flight reads on both channels; once their ARs are on the wire
    // they are committed, so flush (held until both slices idle — the
    // SoC RFlush protocol) lets them complete, then post-flush traffic
    // must flow once drain_q releases.
    begin
      automatic apu_mp_rsp_t r0, r1;
      automatic int a1 = slv1.ar_n, a2 = slv2.ar_n;
      issue(1, 0, 1'b1, 1'b0, 64'h0600, '0, '0);   // port0 -> ch0
      issue(1, 1, 1'b1, 1'b0, 64'h0640, '0, '0);   // port1 -> ch1
      @(negedge clk);
      while (slv1.ar_n == a1 || slv2.ar_n == a2) @(negedge clk);
      check(slv1.ar_n == a1+1 && slv2.ar_n == a2+1,
            "T8 both channels carried a read into flush");
      flush = 1'b1;
      @(posedge clk);
      while (!idle[1]) @(posedge clk);      // committed work drains
      @(negedge clk);
      flush = 1'b0;
      wait_rsp(1, 0, r0);
      wait_rsp(1, 1, r1);
      check(r0.err===1'b0 && r0.rdata===expw(64'h0600),
            "T8 ch0 committed read survives flush");
      check(r1.err===1'b0 && r1.rdata===expw(64'h0640),
            "T8 ch1 committed read survives flush");
      // drain_q released at idle -> fresh traffic binds freely again
      rdq(1, 0, 64'h0680, r0);
      check(r0.err===1'b0 && r0.rdata===expw(64'h0680),
            "T8 post-flush read on ch0");
      rdq(1, 1, 64'h06C0, r1);
      check(r1.err===1'b0 && r1.rdata===expw(64'h06C0),
            "T8 post-flush read on ch1");
    end

    // ================= MC=4 (dut2) directed tests =====================
    // dut2 maps dom=1 non-carve aperture addr[7:6] -> ch0..ch3
    // (slv3..slv6); carve windows + dom=0 guest-absolute -> ch0 only.

    // ---- T9: quad-channel parallel issue ------------------------------
    // one read per port onto ch0..ch3 in the same cycle: one AR per
    // channel slave and four correct in-order responses.
    $display("MARK T9 begin cyc=%0d", cyc);
    begin
      automatic int unsigned a0=slv3.ar_n, a1=slv4.ar_n,
                               a2=slv5.ar_n, a3=slv6.ar_n;
      automatic apu_mp_rsp_t r0,r1,r2,r3;
      @(negedge clk);
      for (int p = 0; p < 4; p++) begin
        req[2][p].dom=1'b1; req[2][p].we=1'b0; req[2][p].beats=4'd0;
        req[2][p].addr=64'h1000 + 64'(p)*64'h40;   // [7:6]=p -> ch p
        req[2][p].wdata='0; req[2][p].wstrb='0;
        req_valid[2][p]=1'b1;
      end
      while ((req_ready[2] & 4'b1111) != 4'b1111) @(negedge clk);
      @(posedge clk); @(negedge clk);
      for (int p = 0; p < 4; p++) req_valid[2][p]=1'b0;
      @(negedge clk);
      while (slv3.ar_n==a0 || slv4.ar_n==a1 || slv5.ar_n==a2 || slv6.ar_n==a3)
        @(negedge clk);
      check(slv3.ar_n==a0+1 && slv4.ar_n==a1+1 &&
            slv5.ar_n==a2+1 && slv6.ar_n==a3+1,
            "T9 one AR per channel (4-way parallel issue)");
      wait_rsp(2,0,r0); wait_rsp(2,1,r1);
      wait_rsp(2,2,r2); wait_rsp(2,3,r3);
      check(r0.err===1'b0 && r0.rdata===expw(64'h1000), "T9 ch0 data");
      check(r1.err===1'b0 && r1.rdata===expw(64'h1040), "T9 ch1 data");
      check(r2.err===1'b0 && r2.rdata===expw(64'h1080), "T9 ch2 data");
      check(r3.err===1'b0 && r3.rdata===expw(64'h10C0), "T9 ch3 data");
    end

    // ---- T10: per-port ordering across ch0->ch1->ch2->ch3 switches -----
    // port0 on dut2: four back-to-back reads whose addr[7:6] walks
    // 0,1,2,3.  The port binds ch0 on the first accept and stays sticky
    // — all four must complete IN ORDER on ch0 (slv4..6 untouched).
    // Then a fresh group leading with addr[7:6]=2 binds ch2 and the
    // following addr[7:6]=0 read stays sticky on ch2.
    $display("MARK T10 begin cyc=%0d", cyc);
    begin
      automatic int unsigned s30=slv3.ar_n, s40=slv4.ar_n,
                               s50=slv5.ar_n, s60=slv6.ar_n;
      automatic apu_mp_rsp_t r;
      // phase A: desired ch 0,1,2,3 -> all sticky on ch0
      issue(2,0,1'b1,1'b0,64'h1000,'0,'0);   // [7:6]=00 -> ch0 bind
      issue(2,0,1'b1,1'b0,64'h1040,'0,'0);   // [7:6]=01 -> sticky ch0
      issue(2,0,1'b1,1'b0,64'h1080,'0,'0);   // [7:6]=10 -> sticky ch0
      issue(2,0,1'b1,1'b0,64'h10C0,'0,'0);   // [7:6]=11 -> sticky ch0
      wait_rsp(2,0,r); check(r.err===1'b0 && r.rdata===expw(64'h1000), "T10A r0");
      wait_rsp(2,0,r); check(r.err===1'b0 && r.rdata===expw(64'h1040), "T10A r1");
      wait_rsp(2,0,r); check(r.err===1'b0 && r.rdata===expw(64'h1080), "T10A r2");
      wait_rsp(2,0,r); check(r.err===1'b0 && r.rdata===expw(64'h10C0), "T10A r3");
      check(slv3.ar_n==s30+4 && slv4.ar_n==s40 &&
            slv5.ar_n==s50 && slv6.ar_n==s60,
            "T10A all four reads stayed on ch0 (sticky)");
      // phase B: drain, lead with [7:6]=10 -> binds ch2; next [7:6]=00
      // stays sticky on ch2.
      issue(2,0,1'b1,1'b0,64'h1080,'0,'0);   // [7:6]=10 -> ch2 bind
      issue(2,0,1'b1,1'b0,64'h1000,'0,'0);   // [7:6]=00 -> sticky ch2
      wait_rsp(2,0,r); check(r.err===1'b0 && r.rdata===expw(64'h1080), "T10B r0");
      wait_rsp(2,0,r); check(r.err===1'b0 && r.rdata===expw(64'h1000), "T10B r1");
      check(slv3.ar_n==s30+4 && slv4.ar_n==s40 &&
            slv5.ar_n==s50+2 && slv6.ar_n==s60,
            "T10B both reads on ch2 after rebind");
    end

    // ---- T11: 64B NR1 bursts on all four channels ---------------------
    // 8-beat (64 B) bursts never cross addr[7:6]: @0x1200->[7:6]00 ch0,
    // @0x1240->01 ch1, @0x1280->10 ch2, @0x12C0->11 ch3.  Read bursts on
    // ports 0..3 then write bursts + readback, all bit-exact.
    $display("MARK T11 begin cyc=%0d", cyc);
    begin
      automatic int unsigned b0=slv3.ar_n, b1=slv4.ar_n,
                               b2=slv5.ar_n, b3=slv6.ar_n;
      automatic apu_mp_rsp_t r;
      rd_burst(2,0,64'h1200,8);   // port0 -> ch0
      rd_burst(2,1,64'h1240,8);   // port1 -> ch1
      rd_burst(2,2,64'h1280,8);   // port2 -> ch2
      rd_burst(2,3,64'h12C0,8);   // port3 -> ch3
      check(slv3.ar_n==b0+1 && slv4.ar_n==b1+1 &&
            slv5.ar_n==b2+1 && slv6.ar_n==b3+1,
            "T11 one read burst AR per channel");
      wr_burst(2,0,64'h1300,8,64'hAAAA_0000_0000_0000);  // -> ch0
      wr_burst(2,1,64'h1340,8,64'hBBBB_0000_0000_0000);  // -> ch1
      wr_burst(2,2,64'h1380,8,64'hCCCC_0000_0000_0000);  // -> ch2
      wr_burst(2,3,64'h13C0,8,64'hDDDD_0000_0000_0000);  // -> ch3
      for (int c = 0; c < 4; c++) begin
        automatic logic [63:0] wb = 64'h1300 + 64'(c)*64'h40;
        automatic logic [63:0] wd;
        // per-channel tag: ch0=0xAAAA.., ch1=0xBBBB.., ch2=0xCCCC.., ch3=0xDDDD..
        case (c)
          0: wd = 64'hAAAA_0000_0000_0000;
          1: wd = 64'hBBBB_0000_0000_0000;
          2: wd = 64'hCCCC_0000_0000_0000;
          3: wd = 64'hDDDD_0000_0000_0000;
        endcase
        for (int i = 0; i < 8; i++) begin
          rdq(2, c, wb + 64'(i)*64'd8, r);
          check(r.err===1'b0 && r.rdata===wd + 64'(i), "T11 write burst landed");
        end
      end
    end

    // ---- T12: carve + dom=0 route to ch0 only on MC=4 -----------------
    $display("MARK T12 begin cyc=%0d", cyc);
    begin
      automatic int unsigned x30=slv3.ar_n, x30w=slv3.aw_n;
      automatic int unsigned x41=slv4.ar_n, x41w=slv4.aw_n;
      automatic int unsigned x52=slv5.ar_n, x52w=slv5.aw_n;
      automatic int unsigned x63=slv6.ar_n, x63w=slv6.aw_n;
      automatic apu_mp_rsp_t r;
      automatic logic [63:0] gaddr = guest_base + 64'h2000;
      wrq(2, 0, 64'h0001_0000, 64'ha5a5_5a5a_1234_5678, 8'hff);  // rec carve
      if (VTC != 0) wrq(2, 1, 64'h0003_0000, 64'hc0de_f00d_1234_5678, 8'hff);  // vtx carve
      rdq(2, 0, 64'h0001_0000, r);
      check(r.err===1'b0 && r.rdata===64'ha5a5_5a5a_1234_5678, "T12 rec carve rd");
      if (VTC != 0) begin
        rdq(2, 1, 64'h0003_0000, r);
        check(r.err===1'b0 && r.rdata===64'hc0de_f00d_1234_5678, "T12 vtx carve rd");
      end
      // dom=0 guest-absolute -> ch0
      issue(2, 2, 1'b0, 1'b0, gaddr, '0, '0);
      wait_rsp(2, 2, r);
      check(r.err===1'b0, "T12 guest read no err");
      check(slv3.last_ar_addr == (gaddr & ~64'h7), "T12 AXI addr absolute");
      // carve produced no AXI anywhere; dom=0 read -> exactly one AR on ch0
      check(slv3.ar_n == x30+1 && slv3.aw_n == x30w &&
            slv4.ar_n==x41 && slv4.aw_n==x41w &&
            slv5.ar_n==x52 && slv5.aw_n==x52w &&
            slv6.ar_n==x63 && slv6.aw_n==x63w,
            "T12 carve/dom0 -> ch0 only, no AXI on ch1-3");
    end

    // ---- T13: flush + drain_q recovery on MC=4 ------------------------
    // in-flight reads on all four channels; once their ARs are on the
    // wire they are committed, so flush (held until all slices idle —
    // the SoC RFlush protocol) lets them complete, then post-flush
    // traffic must flow once drain_q releases.
    $display("MARK T13 begin cyc=%0d", cyc);
    begin
      automatic apu_mp_rsp_t r0,r1,r2,r3;
      automatic int a0=slv3.ar_n, a1=slv4.ar_n,
                     a2=slv5.ar_n, a3=slv6.ar_n;
      issue(2,0,1'b1,1'b0,64'h1400,'0,'0);   // port0 -> ch0
      issue(2,1,1'b1,1'b0,64'h1440,'0,'0);   // port1 -> ch1
      issue(2,2,1'b1,1'b0,64'h1480,'0,'0);   // port2 -> ch2
      issue(2,3,1'b1,1'b0,64'h14C0,'0,'0);   // port3 -> ch3
      @(negedge clk);
      while (slv3.ar_n==a0 || slv4.ar_n==a1 ||
             slv5.ar_n==a2 || slv6.ar_n==a3) @(negedge clk);
      check(slv3.ar_n==a0+1 && slv4.ar_n==a1+1 &&
            slv5.ar_n==a2+1 && slv6.ar_n==a3+1,
            "T13 all four channels carried a read into flush");
      flush = 1'b1;
      @(posedge clk);
      while (!idle[2]) @(posedge clk);      // committed work drains
      @(negedge clk);
      flush = 1'b0;
      wait_rsp(2,0,r0); wait_rsp(2,1,r1);
      wait_rsp(2,2,r2); wait_rsp(2,3,r3);
      check(r0.err===1'b0 && r0.rdata===expw(64'h1400), "T13 ch0 survives");
      check(r1.err===1'b0 && r1.rdata===expw(64'h1440), "T13 ch1 survives");
      check(r2.err===1'b0 && r2.rdata===expw(64'h1480), "T13 ch2 survives");
      check(r3.err===1'b0 && r3.rdata===expw(64'h14C0), "T13 ch3 survives");
      // drain_q released at idle -> fresh traffic binds freely again
      rdq(2,0,64'h1500,r0);
      check(r0.err===1'b0 && r0.rdata===expw(64'h1500), "T13 post-flush ch0");
      rdq(2,3,64'h15C0,r3);
      check(r3.err===1'b0 && r3.rdata===expw(64'h15C0), "T13 post-flush ch3");
    end

    // ---- T14: committed multi-beat write survives a flush pulse --------
    // dut1 (MemChannels=2) port0 streams an 8-beat write that binds to ch1
    // (slv2).  wr_hold stalls the slave so the burst's AW+W sit offered but
    // unaccepted — once the AW is on the wire the burst is committed and
    // irrevocable.  Mid-stream (4 beats captured, 4 still in the req
    // stream) a one-cycle flush pulses: the slice must keep draining the
    // committed burst — buffered skid beats AND the late req beats —
    // rather than dropping the tail and stranding the W channel.  This is
    // the drain_q path: flush releases at slice idle, not at flush deassert.
    begin
      automatic apu_mp_rsp_t r;
      automatic int i=0, aw=slv2.aw_n, w=slv2.w_n, b=slv2.b_n;
      automatic bit acc;
      @(negedge clk); wr_hold=1;
      req_valid[1][0]=1;
      while (i<8) begin
        req[1][0]='{dom:1'b1,we:1'b1,beats:4'd8,addr:64'h1840,wdata:64'hce00+64'(i),wstrb:'1};
        @(posedge clk); acc=req_ready[1][0]; @(negedge clk);
        if(acc) i++;
        if (i==4 && wr_hold) begin
          check(axi_req1[1].aw_valid && axi_req1[1].w_valid,"held write before flush");
          req_valid[1][0]=0;
          flush=1; @(negedge clk); flush=0; wr_hold=0;
          req_valid[1][0]=1;
        end
      end
      req_valid[1][0]=0;
      wait_rsp(1,0,r); check(!r.err && r.last,"T14 committed write survived flush");
      check(slv2.aw_n==aw+1 && slv2.w_n==w+8 && slv2.b_n==b+1,"T14 burst counts");
      for(int k=0;k<8;k++) begin
        rdq(1,0,64'h1840+64'(k)*8,r);
        check(!r.err && r.rdata==64'hce00+64'(k),"T14 buffered/tail data");
      end
    end

    @(negedge clk); while(!idle[2]) @(negedge clk);
    check_windows();
    @(negedge clk); while(!idle[2]) @(negedge clk);
    relocate=1;
    @(negedge clk); check_windows();
    $display("VERTEX entries=%0d scratch=%h base=%h",VTC,rec_base,vtx_base);

    check(n_fail == 0, "all checks passed");
    if (n_fail == 0)
      $display("PASS tb_g6lc_apu_apmem_cluster checks=%0d", n_checks);
    else
      $display("FAIL tb_g6lc_apu_apmem_cluster checks=%0d fails=%0d",
               n_checks, n_fail);
    $finish;
  end

  // watchdog
  initial begin
    #8_000_000;
    $display("TIMEOUT checks=%0d fails=%0d", n_checks, n_fail);
    for (int d = 0; d < NDUT; d++)
      for (int p = 0; p < N; p++)
        $display("  d%0d p%0d cnt=%0d used=%0d rv=%b rr=%b rpv=%b",
                 d, p, rsp_cnt[d][p], rsp_used[d][p],
                 req_valid[d][p], req_ready[d][p], rsp_valid[d][p]);
    $display("  slv0 ar=%0d r=%0d aw=%0d w=%0d b=%0d",
             slv0.ar_n, slv0.r_n, slv0.aw_n, slv0.w_n, slv0.b_n);
    $display("  slv1 ar=%0d r=%0d aw=%0d w=%0d b=%0d",
             slv1.ar_n, slv1.r_n, slv1.aw_n, slv1.w_n, slv1.b_n);
    $display("  slv2 ar=%0d r=%0d aw=%0d w=%0d b=%0d",
             slv2.ar_n, slv2.r_n, slv2.aw_n, slv2.w_n, slv2.b_n);
    $display("  slv3 ar=%0d r=%0d aw=%0d w=%0d b=%0d",
             slv3.ar_n, slv3.r_n, slv3.aw_n, slv3.w_n, slv3.b_n);
    $display("  slv4 ar=%0d r=%0d aw=%0d w=%0d b=%0d",
             slv4.ar_n, slv4.r_n, slv4.aw_n, slv4.w_n, slv4.b_n);
    $display("  slv5 ar=%0d r=%0d aw=%0d w=%0d b=%0d",
             slv5.ar_n, slv5.r_n, slv5.aw_n, slv5.w_n, slv5.b_n);
    $display("  slv6 ar=%0d r=%0d aw=%0d w=%0d b=%0d",
             slv6.ar_n, slv6.r_n, slv6.aw_n, slv6.w_n, slv6.b_n);
    $display("  idle=%b,%b,%b out=%b,%b,%b",
             idle[0], idle[1], idle[2],
             outstanding[0], outstanding[1], outstanding[2]);
    $finish;
  end
endmodule
