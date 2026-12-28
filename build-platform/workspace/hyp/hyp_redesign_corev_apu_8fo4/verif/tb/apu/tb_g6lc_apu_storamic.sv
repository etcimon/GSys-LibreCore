// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps
// End-to-end APU->Storamic drain bench: real g6lc_apu_apmem_cluster
// (MemChannels=2; only slice-0 stripe addresses are exercised) feeds
// g6lc_apu_tdma (A=m/r, B idle) into the enabled g6lc_apu_storamic_mem
// bridge and on to the actual Hyp8 g6lc_storamic_axi_memory frontend.
// Only the backend command responder is modeled (cmd/grant + rvalid/data).
// Exercises the pause/quiesce epoch handshake, a combined flush on a
// committed six-beat burst still draining through Storamic, then sequence
// renewal and stale-completion injection.  Stimulus on negedges, sampling
// on posedges; $fatal on the first hard violation; PASS only when clean.
module tb_g6lc_apu_storamic;
  import g6lc_apu_mp_pkg::*;
  import g6lc_apu_bus_pkg::*;
  bit clk, rst_n, pause_req, policy, seal, grant;
  always #5 clk=~clk;
  logic [1:0] valid,ready,rv; apu_mp_req_t [1:0] req; apu_mp_rsp_t [1:0] rsp;
  apu_dma_axi_req_t m,joined,mem; apu_dma_axi_resp_t r,reply,resp;
  logic idle,paused,busy,sealed_o,inflight,cmd,we,rvalid;
  logic [31:0] ack,epoch; logic [2:0] faults,aw_ch,ar_ch; logic [1:0] aw_tier,ar_tier;
  logic [63:0] data,wdata,addr; logic [7:0] be;
  g6lc_storamic_pkg::txn_id_t tag,tag_q,first_tag,injected;
  g6lc_storamic_pkg::model_events_t events;
  bit manual, send;
  int writes=0,reads=0,naw=0,nw=0,nb=0,nar=0,nr=0,responses=0;
  bit flush;
  apu_dma_axi_req_t channels [1:0];
  apu_dma_axi_resp_t back [1:0];
  assign m=channels[0];
  assign back[0]=r;
  assign back[1]='0;

  // AP-side memory: MemChannels=2 cluster (slice 0 exercised via stripe
  // metadata 3), N=2 ports, slots enabled, 4-deep outstanding, 16 vtx
  // carve entries, guest/record/vtx carves off.  AP window is
  // [0x82000000,0x82010000); MP addr is the offset added to ap_base_i.
  g6lc_apu_apmem_cluster #(.Enable(1), .N(2), .SlotsEn(1), .MemChannels(2), .VtxCacheEntries(16),
    .MemOutstPerPort(4)) apmem (
    .clk_i(clk), .rst_ni(rst_n), .testmode_i(1'b0), .flush_i(flush),
    .req_valid_i(valid), .req_ready_o(ready), .req_i(req),
    .rsp_valid_o(rv), .rsp_o(rsp), .guest_base_i('0), .guest_bytes_i('0),
    .ap_base_i(64'h82000000), .ap_bytes_i(64'h10000), .rec_base_i('0),
    .rec_en_i(1'b0), .vtx_base_i('0), .vtx_en_i(1'b0),
    .axi_req_o(channels), .axi_rsp_i(back), .outstanding_o(), .fault_cnt_o(),
    .idle_o(idle));

  // 2:1 TDMA join: only the A (AP) channel is used; B is tied idle.
  g6lc_apu_tdma #(.Enable(1)) tdma (
    .clk_i(clk), .rst_ni(rst_n), .a_req_i(m), .a_rsp_o(r), .b_req_i('0),
    .b_rsp_o(), .mst_req_o(joined), .mst_rsp_i(reply));

  // Enabled APU Storamic bridge: forwards joined/reply to the frontend
  // command channel mem/resp and reports pause/inflight/epoch-ack status.
  g6lc_apu_storamic_mem #(.Enable(1),.StoramicChannels(4)) gate (
    .clk_i(clk),.rst_ni(rst_n),.apu_req_i(joined),.apu_resp_o(reply),.apu_idle_i(idle),
    .mem_req_o(mem),.mem_resp_i(resp),.aw_chan_o(aw_ch),.ar_chan_o(ar_ch),.aw_tier_o(aw_tier),.ar_tier_o(ar_tier),
    .storamic_pause_req_i(pause_req),.storamic_policy_quiesce_i(policy),.storamic_policy_epoch_i(epoch),
    .apu_paused_o(paused),.apu_inflight_o(busy),.apu_epoch_ack_o(ack));

  // Real Hyp8 Storamic frontend; backend command responder is the `always`
  // monitor below (rvalid <= cmd && grant once granted).
  g6lc_storamic_axi_memory #(.BaseAddr(64'h82000000),.req_t(apu_dma_axi_req_t),.resp_t(apu_dma_axi_resp_t),.SeqWidth(3)) front (
    .clk_i(clk),.rst_ni(rst_n),.testmode_i(1'b0),.quiesce_i(seal),.quiesced_o(sealed_o),
    .req_i(mem),.resp_o(resp),.source_i(8'd2),.reset_generation_i(32'd7),.service_ready_o(),.sequence_exhausted_o(),
    .faults_o(faults),.events_o(events),.inflight_o(inflight),.mem_ready_i(1'b1),.mem_req_o(cmd),.mem_gnt_i(grant),
    .mem_we_o(we),.mem_addr_o(addr),.mem_wdata_o(wdata),.mem_be_o(be),.mem_tag_o(tag),.mem_slot_o(),
    .mem_rvalid_i(manual ? send : rvalid), .mem_rdata_i(manual && injected!=tag_q ? ~data : data),
    .mem_error_i(1'b0),.mem_tag_i(manual ? injected : tag_q),
    .map_valid_i(1'b0),.slot_map_i('0),.region_map_i('0));

  // Backend command responder + transaction accounting.  `cmd` is the
  // frontend's request; once `grant` is applied the responder returns the
  // captured write data on reads via `data`/`rvalid`.
  always @(posedge clk) begin
    rvalid <= rst_n && cmd && grant;
    if (!rst_n) tag_q <= '0;
    else if (cmd && grant) begin
      if(be!='1 || tag.source!=2 || tag.axi_id!=1 || tag.reset_generation!=7) $fatal(1,"command identity");
      tag_q<=tag;
      if(we) begin
        if(writes==0) begin
          if(addr!=64'h300 || tag.beat!=0 || tag.seq!=0) $fatal(1,"first write");
          data<=wdata;
          first_tag<=tag;
        end else begin
          // Sequence numbers 0 and 1 were used by the first write/read.
          if(writes>6 || addr!=64'h380+64'(writes-1)*8 || wdata!=64'hca00+64'(writes-1) ||
             tag.beat!=8'(writes-1) || tag.epoch!=0 || tag.seq!=32'(writes+1))
            $fatal(1,"drain command %0d",writes);
        end
        writes++;
      end else begin
        if(addr!=64'h300 || tag.beat!=0) $fatal(1,"read address");
        reads++;
      end
    end
    if(mem.aw_valid && resp.aw_ready) begin naw++; if (aw_ch!=3 || aw_tier!=0) $fatal(1,"AW metadata"); end
    if(mem.ar_valid && resp.ar_ready) begin nar++; if (ar_ch!=3 || ar_tier!=0) $fatal(1,"AR metadata"); end
    if(rst_n && (channels[1].ar_valid || channels[1].aw_valid || channels[1].w_valid))
      $fatal(1,"unexpected slice");
    if(mem.w_valid && resp.w_ready) begin
      if(mem.w.last!=(nw==0 || nw==6)) $fatal(1,"WLAST on beat %0d",nw);
      nw++;
    end
    if(mem.b_ready && resp.b_valid) nb++;
    if(mem.r_ready && resp.r_valid && resp.r.last) nr++;
    if(rst_n && |rv) begin
      if(rv!=2'b10) $fatal(1,"wrong MP port");
      responses++;
    end
    if(rst_n && paused && (mem.aw_valid || mem.ar_valid || mem.w_valid || inflight)) $fatal(1,"premature close");
  end

  task automatic issue(input bit write);
    req[1]='{dom:1'b1,we:write,addr:64'h300,wdata:64'haded_beef_4321_cdef,wstrb:'1,beats:4'd1}; valid[1]=1;
    do @(posedge clk); while(!ready[1]); @(negedge clk); valid[1]=0;
  endtask

  initial begin
    req='0; valid=0; epoch=0; repeat(3) @(negedge clk); rst_n=1;
    issue(1);
    do @(posedge clk); while(!(joined.aw_valid && reply.aw_ready));
    if(reply.w_ready || !joined.w_valid) $fatal(1,"expected split AW/W");
    @(negedge clk); pause_req=1; epoch=11;
    while(!cmd) @(negedge clk);
    repeat(3) begin
      if (ack!=0 || paused || !busy || !inflight || !cmd || !we) $fatal(1,"write not drained");
      @(negedge clk);
    end
    grant=1;
    do @(posedge clk); while(!rv[1]); if(rsp[1].err || !rsp[1].last) $fatal(1,"write completion");
    repeat(3) @(negedge clk);
    if(!paused || busy || ack!=11 || writes!=1 || naw!=1 || nw!=1 || nb!=1 || data!=64'haded_beef_4321_cdef) $fatal(1,"quiesced write");
    // Only seal backend after upstream commit drains: sealing both together can deadlock.
    seal=1; grant=0; issue(0);
    repeat(8) begin @(negedge clk); if(!paused || !sealed_o || nar!=0 || reads!=0 || !busy) $fatal(1,"closed boundary"); end
    if(!joined.ar_valid || reply.ar_ready) $fatal(1,"missing held request");
    seal=0; pause_req=0;
    do @(posedge clk); while(!(mem.ar_valid && resp.ar_ready));
    @(negedge clk); policy=1; seal=1; epoch=12;
    while(!cmd) @(negedge clk);
    repeat(3) begin
      if(ack!=11 || paused || sealed_o || !busy || !cmd || we) $fatal(1,"read not drained");
      @(negedge clk);
    end
    grant=1; do @(posedge clk); while(!rv[1]);
    if(rsp[1].err || !rsp[1].last || rsp[1].rdata!=64'haded_beef_4321_cdef) $fatal(1,"readback");
    repeat(3) @(negedge clk);
    if(!paused || !sealed_o || busy || ack!=12 || faults!=0 || nar!=1 || nr!=1 || reads!=1 || naw!=1 || nw!=1 || nb!=1 || writes!=1 || responses!=2) $fatal(1,"final counts");
    // AW has reached the frontend, but the backend has not granted any
    // data. Flush with both skid and requester beats still to drain.
    begin
      automatic int sent=0;
      automatic bit accepted;
      policy=0; seal=0; grant=0;
      valid[1]=1;
      while(sent<6) begin
        req[1]='{dom:1'b1,we:1'b1,addr:64'h380,wdata:64'hca00+64'(sent),wstrb:'1,beats:4'd6};
        @(posedge clk); accepted=ready[1];
        @(negedge clk);
        if(accepted) begin
          sent++;
          if(sent==4) begin
            valid[1]=0;
            while(naw!=2) @(negedge clk);
            if(!inflight || writes!=1 || !busy) $fatal(1,"burst was not in flight");
            flush=1; pause_req=1; seal=1; epoch=13;
            @(negedge clk); flush=0;
            while(!cmd) @(negedge clk);
            repeat(3) begin
              if(paused || sealed_o || !inflight || !busy || !cmd || !we || ack!=12 || nb!=1)
                $fatal(1,"burst closed before grant");
              @(negedge clk);
            end
            grant=1; valid[1]=1;
          end
        end
      end
      valid[1]=0;
      do @(posedge clk); while(!rv[1]);
      if(rsp[1].err || !rsp[1].last) $fatal(1,"burst response");
      repeat(3) @(negedge clk);
      if(!paused || !sealed_o || busy || ack!=13 || faults!=0 || writes!=7 || naw!=2 || nw!=7 ||
         nb!=2 || responses!=3) $fatal(1,"burst drain counts");
      pause_req=0;
    end
    // The same AXI ID and sequence are reused after renewal. A stale
    // completion must not retire the new request or release the gate.
    manual=1; grant=0; seal=0; policy=0;
    issue(0);
    while(!cmd) @(negedge clk);
    if(we || tag.seq!=0 || tag.epoch!=1 || first_tag.seq!=0 || first_tag.epoch!=0)
      $fatal(1,"missing sequence renewal");
    epoch=14; policy=1; seal=1; grant=1;
    @(negedge clk); grant=0; send=1;
    for(int field=0; field<6; field++) begin
      injected=tag_q;
      case(field)
        0: injected=first_tag;
        1: injected.reset_generation[0]=~tag_q.reset_generation[0];
        2: injected.seq[0]=~tag_q.seq[0];
        3: injected.source[0]=~tag_q.source[0];
        4: injected.axi_id[0]=~tag_q.axi_id[0];
        5: injected.beat[0]=~tag_q.beat[0];
        default: $fatal(1,"bad tag field");
      endcase
      @(posedge clk);
      if(!events.stale_completion || events.mem_read || events.mem_write || resp.r_valid || |rv ||
         cmd || !inflight || paused || sealed_o || !busy || ack!=13)
        $fatal(1,"stale completion escaped: field %0d",field);
      @(negedge clk);
    end
    injected=tag_q;
    @(posedge clk);
    if(!events.mem_read || events.stale_completion || resp.r_valid || |rv || faults!=3'b001)
      $fatal(1,"matching tag not accepted after stale completions");
    @(negedge clk); send=0;
    do @(posedge clk); while(!rv[1]);
    if(rsp[1].err || !rsp[1].last || rsp[1].rdata!=64'haded_beef_4321_cdef) $fatal(1,"stale readback");
    repeat(3) @(negedge clk);
    if(!paused || !sealed_o || busy || ack!=14 || faults!=3'b001 || nar!=2 || nr!=2 || reads!=2 ||
       naw!=2 || nw!=7 || nb!=2 || writes!=7 || responses!=4) $fatal(1,"recovery counts");
    $display("PASS tb_g6lc_apu_storamic"); $finish;
  end
  initial #20000 $fatal(1,"Storamic drain timeout");
endmodule
