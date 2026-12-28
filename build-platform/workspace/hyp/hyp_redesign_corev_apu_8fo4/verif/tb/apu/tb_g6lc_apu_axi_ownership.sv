// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps
// Directed APU AXI-ownership regression for g6lc_apu_apmem (single FSM
// and fixed-id slots; pooled IDs are checked separately in the APMEM
// bench) and g6lc_apu_tdma
// (per-channel AR/AW/W credit counters + irrevocable-offer hold): a 2:1
// join DUT over three slices (SlotsEn/MemOutstPerPort {1,1},{1,4},{0,1})
// with B returns, flush-during-stall, W-before-AW bursts, TDMA
// stalled-B / read-interpose / W-first / credit-limit sequences, and
// per-slice response capture (rv/rsp/idle).  Stimulus on negedges,
// sampling on posedges; $fatal on the first hard violation, errors
// aggregated to a final fatal, PASS only when clean.
module tb_g6lc_apu_axi_ownership;
  import g6lc_apu_bus_pkg::*;
  import g6lc_apu_mp_pkg::*;
  bit clk, rst_n, b_accepted;
  int selected;
  always #5 clk = ~clk;
  int errors;
  logic flush;
  apu_dma_axi_req_t a, b, joined;
  apu_dma_axi_resp_t ar, br, reply;
  g6lc_apu_tdma #(.Enable(1)) dut (
    .clk_i(clk), .rst_ni(rst_n), .a_req_i(a), .a_rsp_o(ar), .b_req_i(b),
    .b_rsp_o(br), .mst_req_o(joined), .mst_rsp_i(reply));

  // Three slices under test, selected one at a time: i=0 SlotsEn=1 MOP1,
  // i=1 SlotsEn=1 MOP4 (CS-7 queue), i=2 SlotsEn=0 MOP1 (single FSM).
  // rv[i] captures each slice's rsp_valid_o, rsp[i] its rsp_o payload and
  // idle[i] its idle_o; flush is broadcast to every slice's flush_i.
  logic [1:0] valid;
  logic [1:0] ready [3];
  logic [1:0] rv   [3];
  apu_mp_rsp_t [1:0] rsp [3];
  logic idle [3];
  apu_mp_req_t [1:0] req;
  apu_dma_axi_req_t m [3];
  apu_dma_axi_resp_t r;
  for (genvar i = 0; i < 3; i++) begin : g_slice
    g6lc_apu_apmem #(.Enable(1), .N(2), .SlotsEn(i==2 ? 0 : 1),
      .VtxCacheEntries(16), .MemOutstPerPort(i==1 ? 4 : 1)) slice (
      .clk_i(clk), .rst_ni(rst_n), .testmode_i(1'b0), .flush_i(flush),
      .req_valid_i(selected == i ? valid : 2'b00), .req_ready_o(ready[i]), .req_i(req),
      .rsp_valid_o(rv[i]), .rsp_o(rsp[i]), .guest_base_i('0), .guest_bytes_i('0),
      .ap_base_i('0), .ap_bytes_i(64'h100000), .rec_base_i('0), .rec_en_i(1'b0),
      .vtx_base_i('0), .vtx_en_i(1'b0), .axi_req_o(m[i]), .axi_rsp_i(r),
      .outstanding_o(), .fault_cnt_o(), .idle_o(idle[i]));
  end

  task automatic reset;
    rst_n=0; valid=0; req='0; r='0; a='0; b='0; reply='0; flush=0;
    repeat (3) @(negedge clk);
    rst_n=1;
  endtask
  task automatic issue(input int i, input int port_id, input bit we);
    req[port_id]='{dom:1'b1, addr:(port_id==0 ? 64'h80 : 64'h100),
                   we:we, wstrb:8'hff, wdata:64'h1234, beats:4'd1};
    valid[port_id]=1;
    do @(posedge clk); while (!ready[i][port_id]);
    @(negedge clk); valid[port_id]=0;
  endtask
  // Drive exactly one B (write) or one last-R (read) on the shared AXI
  // response `r`, then watch rv[i] for exactly one MP response on port p
  // with the expected last/err/rdata and a drained slice.  we=0 returns
  // rdata=64'h5aa5; the AXI id is the port index for the slotted slices
  // and 0 for the single-FSM slice (i==2), matching its AR id.
  task automatic retire(input int i,input int p,input bit we, input bit err);
    int n; n=0; r='0;
    r.b_valid=we; r.b.id=4'(p); r.b.resp=err ? axi_pkg::RESP_SLVERR : axi_pkg::RESP_OKAY;
    r.r_valid=!we; r.r.id=4'(i==2 ? 0 : p); r.r.last=1; r.r.data=64'h5aa5;
    r.r.resp=err ? axi_pkg::RESP_SLVERR : axi_pkg::RESP_OKAY;
    repeat(5) begin
      @(posedge clk);
      if ((r.b_valid && !m[i].b_ready) || (r.r_valid && !m[i].r_ready)) $fatal(1,"response not accepted");
      if (|rv[i]) begin
        if (rv[i]!=(2'b01<<p) || !rsp[i][p].last || rsp[i][p].err!=err ||
            (!we && rsp[i][p].rdata!=(err ? 64'd0 : 64'h5aa5)))
          $fatal(1,"wrong MP response");
        n++;
      end
      @(negedge clk); r='0;
    end
    if (n!=1 || !idle[i]) $fatal(1,"retirement count or drain");
  endtask

  task automatic test_slice(input int i, input int depth);
    int aw, w;
    selected=i;
    // ---- write split phases 0..4: stall W (1,3) or AW (2,4) on beat0;
    // phases 3/4 add one stalled flush cycle; phase4 returns SLVERR.
    // Each accept edge checks AW addr / W data+WLAST+strobe; one B then
    // one port-0 MP response is collected.
    for (int phase=0; phase<5; phase++) begin
      reset(); aw=0; w=0;
      issue(i,0,1);
      do @(negedge clk); while (!(m[i].aw_valid && m[i].w_valid));
      for (int beat=0; beat<2; beat++) begin
        r.aw_ready = !((phase==2 || phase==4) && beat==0);
        r.w_ready  = !((phase==1 || phase==3) && beat==0);
        @(posedge clk);
        if (m[i].aw_valid && r.aw_ready) begin
          aw++;
          if (m[i].aw.addr != 64'h80) begin
            $display("S%d WR aw.addr=%h exp 80", i, m[i].aw.addr); errors++;
          end
        end
        if (m[i].w_valid && r.w_ready) begin
          w++;
          if (m[i].w.data!=64'h1234 || !m[i].w.last || m[i].w.strb!=8'hff) begin
            $display("S%d WR w data=%h last=%b strb=%h", i, m[i].w.data, m[i].w.last, m[i].w.strb); errors++;
          end
        end
        @(negedge clk);
        // flush phases: one stalled cycle (ready low, flush pulsed) before
        // the completion edge; stimulus stays on negedges.
        if ((phase==3 || phase==4) && beat==0) begin
          flush=1; r.aw_ready=0; r.w_ready=0;
          @(negedge clk); flush=0;
        end
      end
      if (aw!=1 || w!=1) begin
        $display("S%d WR phase=%0d depth=%0d AW=%0d W=%0d expected=1/1", i, phase, depth, aw, w); errors++;
      end
      retire(i,0,1,(phase==4));
    end
    // ---- AR hold + flush: p1's offered AR survives a stalled flush
    // cycle; p0 (and i==1's younger p1) queue unoffered and drop.  The
    // single-FSM slice (i==2) has no queue: p0 skipped, AR id is 0.
    reset();
    issue(i,1,0);
    do @(negedge clk); while (!m[i].ar_valid);
    r.ar_ready=0;
    @(negedge clk);
    if(i!=2) issue(i,0,0);
    if(i==1) issue(i,1,0); // queued younger head must drop, not replay
    @(negedge clk);
    if(!m[i].ar_valid || m[i].ar.addr!=64'h100) $fatal(1,"AR preempted before flush");
    flush=1; @(negedge clk); flush=0;
    r.ar_ready=1; @(posedge clk);
    if(!m[i].ar_valid || m[i].ar.addr!=64'h100 || m[i].ar.id!=4'(i==2 ? 0 : 1)) $fatal(1,"AR lost across flush");
    @(negedge clk); retire(i,1,0,0);
    issue(i,0,0); r.ar_ready=1;
    do @(posedge clk); while(!m[i].ar_valid);
    @(negedge clk); retire(i,0,0,1);
  endtask

  initial begin
    errors=0; flush=0;
    test_slice(0,1); test_slice(1,4); test_slice(2,1);

    // ---- W-before-AW burst on the two slotted slices ------------------
    // A 2-beat write streams its W beats before the AW is accepted;
    // flush mid-stream must not lose the held W/AW pair.
    for (int i = 0; i < 2; i++) begin
      selected=i;
      reset(); req[0]='{dom:1'b1,we:1'b1,beats:4'd2,addr:64'h180,wdata:64'h11,wstrb:'1}; valid[0]=1;
      do @(posedge clk); while(!ready[i][0]); @(negedge clk); req[0].wdata=64'h22;
      r.w_ready=1; do @(posedge clk); while(!m[i].w_valid);
      if(!ready[i][0] || m[i].w.data!=64'h11 || m[i].w.last || !m[i].aw_valid) $fatal(1,"burst W0");
      @(negedge clk); valid[0]=0; flush=1; @(posedge clk);
      if(!m[i].w_valid || !m[i].w.last || m[i].w.data!=64'h22) $fatal(1,"burst W1");
      @(negedge clk); r.aw_ready=1; @(posedge clk);
      if(m[i].w_valid || !m[i].aw_valid || m[i].aw.len!=1) $fatal(1,"burst AW");
      @(negedge clk); flush=0; retire(i,0,1,0);
      req[0]='{dom:1'b1,we:1'b0,beats:4'd2,addr:64'h180,default:'0}; valid[0]=1;
      do @(posedge clk); while(!ready[i][0]);
      @(negedge clk); valid[0]=0; r.ar_ready=1;
      do @(posedge clk); while(!m[i].ar_valid);
      if(m[i].ar.len!=1) $fatal(1,"burst AR length");
      @(negedge clk); r='0; r.r_valid=1; r.r.data='1; r.r.resp=axi_pkg::RESP_SLVERR;
      @(posedge clk);
      if(!m[i].r_ready || rv[i]!=1 || !rsp[i][0].err || rsp[i][0].last || rsp[i][0].rdata!='0)
        $fatal(1,"bad burst fault beat");
      @(negedge clk); retire(i,0,0,0);
    end

    // ================= g6lc_apu_tdma join ==============================
    reset();
    // B read offered while idle forwards and holds the wire against A.
    b.ar_valid=1; b.ar.addr=64'h100; b.ar.size=3;
    @(posedge clk); if (!joined.ar_valid || joined.ar.addr!=64'h100) $fatal(1,"no B");
    @(negedge clk); a.ar_valid=1; a.ar.addr=64'h80; a.ar.size=3;
    @(posedge clk);
    $display("JOIN_HOLD ready=%0b valid=%0b first=100 now=%0h",reply.ar_ready,joined.ar_valid,joined.ar.addr);
    if (!joined.ar_valid || joined.ar.addr!=64'h100) errors++;
    // A streams two reads (id=1); B interposes an AR mid-flight.  The
    // joint lock keeps B's AR off the wire until A drains.  burst=0 is the
    // single-beat counterexample; burst=1 makes A0 a 2-beat read and returns
    // its first R beat non-last under backpressure.
    for (int burst=0; burst<2; burst++) begin
      @(negedge clk); reset();
      a.ar_valid=1; a.ar.addr=64'h80; a.ar.size=3; a.ar.id=1; a.r_ready=1;
      a.ar.len=8'(burst);
      b.r_ready=1; reply.ar_ready=1;
      @(posedge clk); if (!ar.ar_ready || !joined.ar_valid) $fatal(1,"A0 not accepted");
      @(negedge clk); a.ar.addr=64'h88; a.ar.len=0;
      @(posedge clk); if (!ar.ar_ready || !joined.ar_valid) $fatal(1,"A1 not accepted");
      @(negedge clk); a.ar_valid=0;
      if (burst != 0) begin
        reply.r_valid=1; reply.r.last=0; reply.r.id=1; reply.r.data=64'h99; a.r_ready=0;
        @(posedge clk); if(!ar.r_valid || br.r_valid || joined.r_ready) $fatal(1,"stalled A read");
        @(negedge clk); a.r_ready=1;
        @(posedge clk); if(!ar.r_valid || br.r_valid || !joined.r_ready) $fatal(1,"A non-last");
        @(negedge clk); reply.r.last=1;
      end else begin
        reply.r_valid=1; reply.r.last=1; reply.r.id=1; reply.r.data=64'ha0;
      end
      @(posedge clk); if (!ar.r_valid || br.r_valid || !joined.r_ready) $fatal(1,"A0 wrong");
      @(negedge clk); reply.r_valid=0; b.ar_valid=1; b.ar.addr=64'h100; b.ar.id=1; b.ar.size=3;
      @(posedge clk); b_accepted=br.ar_ready && joined.ar_valid;
      $display("JOIN_INTERPOSE B_accept=%0b",b_accepted);
      @(negedge clk); if (b_accepted) b.ar_valid=0;
      reply.r_valid=1; reply.r.data=64'ha1;
      @(posedge clk);
      $display("JOIN_RETURN id=%0d data=%0h ready=%0b A_valid=%0b B_valid=%0b expected=1/0",reply.r.id,reply.r.data,joined.r_ready,ar.r_valid,br.r_valid);
      if (!ar.r_valid || br.r_valid || !joined.r_ready) errors++;
      // B's parked AR must not have been accepted early; once A drains it
      // forwards and its R retires to B.
      if (b_accepted) begin $display("JOIN B AR accepted early"); errors++; end
      @(negedge clk); reply.r_valid=0;
      @(posedge clk);
      if(!joined.ar_valid || !br.ar_ready || joined.ar.addr!=64'h100 || joined.ar.id!=1) $fatal(1,"missing B recovery");
      @(negedge clk); b.ar_valid=0; reply.r_valid=1; reply.r.data=64'hbeef;
      @(posedge clk);
      if(!br.r_valid || br.r.id!=1 || br.r.data!=64'hbeef || !joined.r_ready || ar.r_valid) $fatal(1,"wrong B R");
      @(negedge clk); reply.r_valid=0;
    end

    // ---- more TDMA: W-first, W-gap owner, B writes, B returns, A recover
    @(negedge clk); reset(); reply.w_ready=1; reply.aw_ready=1; reply.ar_ready=1;
    b.b_ready=1; b.w_valid=1; b.w.last=0; b.w.data=1; b.w.strb='1;
    @(posedge clk); if(!br.w_ready || !joined.w_valid) $fatal(1,"W first");
    @(negedge clk); b.w_valid=0; a.ar_valid=1; a.ar.addr=64'h80; a.r_ready=1;
    repeat (2) begin @(posedge clk); if(ar.ar_ready || joined.ar_valid) $fatal(1,"W gap lost owner"); end
    @(negedge clk); b.aw_valid=1; b.aw.len=1; b.aw.size=3; b.aw.burst=1; b.w_valid=1; b.w.last=1; b.w.data=2;
    @(posedge clk); if(!br.aw_ready || !br.w_ready || ar.ar_ready) $fatal(1,"B AW+W");
    @(negedge clk); b.aw.len=0; b.aw.id=2; b.w.data=3;
    @(posedge clk); if(!br.aw_ready || !br.w_ready || ar.ar_ready) $fatal(1,"B second write");
    @(negedge clk); b.aw_valid=0; b.w_valid=0; reply.b_valid=1; reply.b.id=2;
    @(posedge clk); if(!br.b_valid || ar.b_valid || !joined.b_ready) $fatal(1,"first B return");
    @(negedge clk); reply.b.id=0; b.b_ready=0;
    @(posedge clk); if(!br.b_valid || ar.ar_ready || joined.b_ready) $fatal(1,"stalled B return");
    @(negedge clk); b.b_ready=1; @(posedge clk); if(!br.b_valid || ar.b_valid || !joined.b_ready) $fatal(1,"last B return");
    @(negedge clk); reply.b_valid=0; @(posedge clk); if(!ar.ar_ready || !joined.ar_valid) $fatal(1,"no A recovery");
    // keep a.ar_valid one more cycle: simultaneous AR and RLAST
    @(negedge clk); reply.r_valid=1; reply.r.last=1; a.ar.addr=64'h88;
    @(posedge clk); if(!ar.ar_ready || !ar.r_valid) $fatal(1,"replace read");
    @(negedge clk); a.ar_valid=0; b.ar_valid=1; @(posedge clk); if(!ar.r_valid || br.r_valid || br.ar_ready) $fatal(1,"replacement lost");
    @(negedge clk); b.ar_valid=0; reply.r_valid=0;

    // ---- read-credit exhaustion: 64 deep, 65th stalls, then drains ----
    // A streams 64 reads (id=0); at 64 the rd_q credit is full so the
    // offered 65th is neither forwarded nor accepted.  One R-last frees a
    // credit, the 65th is accepted, the rest drain while parked B stays
    // blocked, and B recovers once empty.  Checks both faces.
    reset();
    b.ar_valid=1; b.ar.addr=64'h2000; b.ar.id=7; b.ar.size=3; b.r_ready=1;   // parked B read
    a.ar_valid=1; a.ar.id=0; a.ar.size=3; a.r_ready=1;
    reply.ar_ready=1;
    for (int k=0; k<64; k++) begin
      a.ar.addr = 64'h1000 + 64'(k)*8;
      @(posedge clk); if(!ar.ar_ready || !joined.ar_valid || br.ar_ready) $fatal(1,"credit stream");
      @(negedge clk);
    end
    a.ar.addr = 64'h1400;                                    // 65th, still offered
    repeat (2) @(negedge clk);
    if (joined.ar_valid || ar.ar_ready) begin
      $display("CREDIT full: 65th not stalled jv=%0b ar_ready=%0b", joined.ar_valid, ar.ar_ready); errors++;
    end
    // free exactly one credit by retiring read#0's R-last
    reply.r_valid=1; reply.r.last=1; reply.r.id=0; reply.r.data=64'hAAAA;
    @(posedge clk); @(negedge clk); reply.r_valid=0;
    // the held 65th now forwards and is accepted
    do @(posedge clk); while (!(joined.ar_valid && ar.ar_ready));
    @(negedge clk);
    a.ar_valid=0;                                            // no new A offers
    // drain the remaining 64 outstanding reads (reads #1..#63 + 65th)
    for (int k=0; k<64; k++) begin
      reply.r_valid=1; reply.r.last=1; reply.r.id=0; reply.r.data=64'hb000+64'(k);
      @(posedge clk);
      if (!ar.r_valid || br.r_valid || br.ar_ready || !joined.r_ready) $fatal(1,"credit misroute");
      @(negedge clk);
    end
    reply.r_valid=0;
    @(posedge clk);
    if (!joined.ar_valid || !br.ar_ready || joined.ar.addr!=64'h2000 || joined.ar.id!=7) $fatal(1,"credit recovery");
    @(negedge clk); b.ar_valid=0; reply.r_valid=1; reply.r.id=7; reply.r.data=64'hc0de;
    @(posedge clk);
    if(!br.r_valid || br.r.id!=7 || !joined.r_ready || ar.r_valid) $fatal(1,"credit recovery response");
    @(negedge clk); reply.r_valid=0;

    if (errors != 0) begin
      $display("tb_g6lc_apu_axi_ownership violations=%0d", errors);
      $fatal(1,"ownership contract violations");
    end
    $display("PASS tb_g6lc_apu_axi_ownership");
    $finish;
  end
  initial #20000 $fatal(1,"watchdog");
endmodule
