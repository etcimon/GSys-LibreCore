// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

module tb_g6lc_net_virtio_mmio;
  localparam int NQ=2;
  logic clk=0,rst_n=0;
  logic link_up=1;
  logic req=0,we=0; logic [15:0] addr=0; logic [31:0] wd=0; logic [3:0] ws=4'hf;
  logic [31:0] rd; logic rv,er,irq;
  logic [NQ*64-1:0] vqd,vqa,vqu; logic [NQ*16-1:0] vqn; logic [NQ-1:0] vqr,qe,np,nc,ue;
  logic rstp,cfgv,txen,rxen; logic [31:0] dbg;
  int errors=0; logic [31:0] tmp;

  always #5 clk=~clk;
  g6lc_net_virtio_mmio #(.NumQueues(NQ),.QueueDepth(256)) dut(
    .clk_i(clk),.rst_ni(rst_n),.testmode_i(1'b0),.link_up_i(link_up),.req_i(req),.we_i(we),.addr_i(addr),.wdata_i(wd),.wstrb_i(ws),
    .rdata_o(rd),.rvalid_o(rv),.error_o(er),.irq_o(irq),.vq_desc_o(vqd),.vq_avail_o(vqa),.vq_used_o(vqu),.vq_num_o(vqn),
    .vq_ready_o(vqr),.queue_enable_o(qe),.notify_pending_o(np),.notify_clear_i(nc),.reset_pulse_o(rstp),.tx_csum_en_o(txen),.rx_csum_en_o(rxen),
    .used_event_i(ue),.config_event_i(cfgv),.debug_status_o(dbg));

  task automatic wr(input logic [15:0] a,input logic [31:0] d);
    begin
      @(negedge clk); addr=a; wd=d; we=1; req=1;
      @(negedge clk); req=0; we=0; addr=0; wd=0;
    end
  endtask
  task automatic rr(input logic [15:0] a,output logic [31:0] d);
    begin
      @(negedge clk); addr=a; we=0; req=1; #1 d=rd;
      @(negedge clk); req=0; addr=0;
    end
  endtask
  task automatic chk(input logic [31:0] got,input logic [31:0] exp,input string name);
    begin
      if(got!==exp) begin $display("FAIL %s got %08x exp %08x",name,got,exp); errors++; end
    end
  endtask
  task automatic program_queue(input integer q,input logic [31:0] desc,input logic [31:0] avail,input logic [31:0] used);
    begin
      wr(16'h030,q); wr(16'h038,8);
      wr(16'h080,desc); wr(16'h084,0);
      wr(16'h090,avail); wr(16'h094,0);
      wr(16'h0a0,used); wr(16'h0a4,0);
      wr(16'h044,1);
    end
  endtask

  initial begin
    nc=0; ue=0; cfgv=0;
    repeat(4) @(negedge clk); rst_n=1;

    rr(16'h000,tmp); chk(tmp,32'h74726976,"magic");
    rr(16'h004,tmp); chk(tmp,32'd2,"version");
    rr(16'h008,tmp); chk(tmp,32'd1,"net device id");
    rr(16'h00c,tmp); chk(tmp,32'h47534c43,"vendor");
    rr(16'h070,tmp); chk(tmp,0,"reset status");
    #1 if(txen!==1'b0 || rxen!==1'b0) begin $display("FAIL checksum enables after reset tx=%b rx=%b",txen,rxen); errors++; end

    // Pre-driver silence contract: config-change sources must not raise
    // interrupt status before the driver has claimed the device with
    // DRIVER_OK. The level line would otherwise assert permanently into
    // the pre-kernel boot (the netboot witness campaign root cause).
    link_up=0; @(negedge clk);
    rr(16'h060,tmp); chk(tmp,32'h0,"pre-driver link-down silent");
    #1 if(irq!==1'b0) begin $display("FAIL pre-driver irq pin asserted"); errors++; end
    link_up=1; @(negedge clk);
    rr(16'h060,tmp); chk(tmp,32'h0,"pre-driver link-up silent");
    cfgv=1; @(negedge clk); cfgv=0;
    rr(16'h060,tmp); chk(tmp,32'h0,"pre-driver config-event silent");
    // The generation counter tracks changes regardless of driver state
    // (spec behavior); the toggles above shift later expectations by +3.
    wr(16'h070,32'h1);
    wr(16'h070,32'h3);
    rr(16'h010,tmp); chk(tmp,32'h0001002b,"device feature low");
    wr(16'h014,1); rr(16'h010,tmp); chk(tmp,32'h00000101,"device feature high");
    wr(16'h024,0); wr(16'h020,32'h0001002b);
    wr(16'h024,1); wr(16'h020,32'h00000101);
    wr(16'h070,32'h0b);
    rr(16'h070,tmp); chk(tmp,32'h0b,"features ok status");
    #1 if(txen!==1'b1 || rxen!==1'b1) begin $display("FAIL checksum enables after negotiation tx=%b rx=%b",txen,rxen); errors++; end

    program_queue(0,32'h1000,32'h2000,32'h3000);
    program_queue(1,32'h4000,32'h5000,32'h6000);
    wr(16'h070,32'h0f);
    rr(16'h070,tmp); chk(tmp,32'h0f,"driver ok status");
    #1 if(qe!==2'b11) begin $display("FAIL queue enable got %b",qe); errors++; end

    wr(16'h050,1);
    #1 if(np[1]!==1'b1) begin $display("FAIL notify pending"); errors++; end
    nc=2'b10; repeat(2) @(negedge clk); nc=0;
    #1 if(np!==2'b00) begin $display("FAIL notify clear np=%b",np); errors++; end

    ue=2'b10; @(negedge clk); ue=0;
    rr(16'h060,tmp); chk(tmp,32'h1,"used interrupt status");
    wr(16'h064,1);
    rr(16'h060,tmp); chk(tmp,32'h0,"interrupt ack");

    cfgv=1; @(negedge clk); cfgv=0;
    rr(16'h060,tmp); chk(tmp,32'h2,"config interrupt status");
    rr(16'h0fc,tmp); chk(tmp,32'h4,"config generation");
    wr(16'h064,2);

    // VIRTIO_F_RING_RESET is offered and negotiated in the feature bitmap.
    // Resetting queue 0 must clear only that queue; the implementation is
    // synchronous, so a following read already observes reset completion (0).
    wr(16'h030,0);
    wr(16'h0c0,1);
    rr(16'h0c0,tmp); chk(tmp,32'h0,"queue0 reset complete");
    rr(16'h070,tmp); chk(tmp,32'h0f,"ring reset preserves status");
    #1 if(qe!==2'b10) begin $display("FAIL ring reset queue enables got %b",qe); errors++; end
    rr(16'h038,tmp); chk(tmp,0,"queue0 size cleared");
    wr(16'h030,1);
    rr(16'h038,tmp); chk(tmp,8,"queue1 size preserved");

    rr(16'h100,tmp); chk(tmp,32'h00000002,"mac bytes 0..3");
    rr(16'h104,tmp); chk(tmp,32'h00010100,"mac bytes 4..5 + link status up");
    link_up=0;
    rr(16'h104,tmp); chk(tmp,32'h00000100,"mac bytes 4..5 + link status down");
    rr(16'h060,tmp); chk(tmp,32'h2,"link-down config interrupt");
    rr(16'h0fc,tmp); chk(tmp,32'h5,"link-down config generation");
    wr(16'h064,2);
    link_up=1;
    rr(16'h108,tmp); chk(tmp,{16'd1500,16'd1},"mtu/max pairs");
    rr(16'h10c,tmp); chk(tmp,32'd1000,"speed");
    rr(16'h110,tmp); chk(tmp,32'h1,"full duplex");

    wr(16'h070,0);
    rr(16'h070,tmp); chk(tmp,0,"device reset status");
    #1 if(vqr!==0 || qe!==0) begin $display("FAIL queues cleared"); errors++; end
    #1 if(txen!==1'b0 || rxen!==1'b0) begin $display("FAIL checksum enables cleared tx=%b rx=%b",txen,rxen); errors++; end

    // Re-negotiate without checksum bits 0/1. The device may offer them,
    // but checksum behavior must remain disabled unless the driver accepts
    // those specific features before FEATURES_OK.
    wr(16'h070,32'h1);
    wr(16'h070,32'h3);
    wr(16'h024,0); wr(16'h020,32'h00010028);
    wr(16'h024,1); wr(16'h020,32'h00000101);
    wr(16'h070,32'h0b);
    rr(16'h070,tmp); chk(tmp,32'h0b,"partial features ok status");
    #1 if(txen!==1'b0 || rxen!==1'b0) begin $display("FAIL unnegotiated checksum enables tx=%b rx=%b",txen,rxen); errors++; end

    if(errors==0) $display("PASS tb_g6lc_net_virtio_mmio");
    else $fatal(1,"FAIL tb_g6lc_net_virtio_mmio errors=%0d",errors);
    $finish;
  end
endmodule
