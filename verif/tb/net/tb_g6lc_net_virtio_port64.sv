// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

module tb_g6lc_net_virtio_port6464;
  logic clk=0,rst_n=0;
  logic req=0,we=0; logic [15:0] addr=0; logic [31:0] wd=0,rd; logic rv,er,irq;
  logic mrv,mrr,mrw; logic [63:0] ma,mwd; logic [2:0] ml; logic [7:0] mws;
  logic msrv=0; logic [63:0] mrd;
  logic txv,txr,txs,txe; logic [63:0] txd; logic [3:0] txln;
  logic rxv,rxr,rxl; logic [63:0] rxd; logic [3:0] rxln;
  logic rx_ue_pulse, tx_ue_pulse;
  int rx_ue_count=0, tx_ue_count=0;
  logic [7:0] mem [0:65535];
  logic [7:0] cap [0:127]; int capn=0; int errors=0; int i;

  always #5 clk=~clk;
  assign rxv=txv; assign rxd=txd; assign rxln=txln; assign rxl=txe; assign txr=rxr;
  assign mrr=1'b1;

  g6lc_net_virtio_port64 #(.QueueDepth(8)) dut(
    .clk_i(clk),.rst_ni(rst_n),.testmode_i(1'b0),.link_up_i(1'b1),
    .req_i(req),.we_i(we),.addr_i(addr),.wdata_i(wd),.wstrb_i(4'hf),.rdata_o(rd),.rvalid_o(rv),.error_o(er),.irq_o(irq),.rx_used_event_o(rx_ue_pulse),.tx_used_event_o(tx_ue_pulse),
    .mem_req_valid_o(mrv),.mem_req_ready_i(mrr),.mem_req_write_o(mrw),.mem_addr_o(ma),.mem_len_o(ml),
    .mem_wdata_o(mwd),.mem_wstrb_o(mws),.mem_rsp_valid_i(msrv),.mem_rdata_i(mrd),
    .eth_tx_valid_o(txv),.eth_tx_ready_i(txr),.eth_tx_data_o(txd),.eth_tx_len_o(txln),.eth_tx_sof_o(txs),.eth_tx_eof_o(txe),
    .eth_rx_valid_i(rxv),.eth_rx_ready_o(rxr),.eth_rx_data_i(rxd),.eth_rx_len_i(rxln),.eth_rx_sof_i(txs),.eth_rx_eof_i(rxl));

  always_ff @(posedge clk) begin
    if (rx_ue_pulse) rx_ue_count <= rx_ue_count + 1;
    if (tx_ue_pulse) tx_ue_count <= tx_ue_count + 1;
    if (mrv && mrr) begin
      if (mrw) begin
        for (int b=0;b<8;b++) if (mws[b]) mem[ma+b] <= mwd[b*8 +: 8];
        mrd <= 64'h0;
        msrv <= 1'b1;
      end else begin
        for (int b=0;b<8;b++) mrd[b*8 +: 8] <= mem[ma+b];
        msrv <= 1'b1;
      end
    end else msrv <= 1'b0;
    if (txv&&txr) begin
      for (int lane=0;lane<8;lane++) if (lane<txln) begin cap[capn]=txd[lane*8 +: 8]; capn++; end
    end
  end

  task automatic wr(input logic [15:0] a,input logic [31:0] d);
    begin @(negedge clk); addr=a; wd=d; we=1; req=1; @(negedge clk); req=0; we=0; end
  endtask
  task automatic rr(input logic [15:0] a,output logic [31:0] d);
    begin @(negedge clk); addr=a; we=0; req=1; #1 d=rd; @(negedge clk); req=0; end
  endtask
  task automatic put16(input logic [15:0] a,input logic [15:0] d); begin mem[a]=d[7:0]; mem[a+1]=d[15:8]; end endtask
  task automatic put32(input logic [15:0] a,input logic [31:0] d); begin for(int b=0;b<4;b++) mem[a+b]=d[b*8 +: 8]; end endtask
  task automatic put64(input logic [15:0] a,input logic [63:0] d); begin for(int b=0;b<8;b++) mem[a+b]=d[b*8 +: 8]; end endtask
  function automatic logic [31:0] rd32(input logic [15:0] a); return {mem[a+3],mem[a+2],mem[a+1],mem[a]}; endfunction
  function automatic logic [15:0] rd16(input logic [15:0] a); return {mem[a+1],mem[a]}; endfunction
  task automatic progq(input logic [31:0] q,input logic [31:0] db,input logic [31:0] ab,input logic [31:0] ub);
    begin
      wr(16'h030,q); wr(16'h038,32'd8);
      wr(16'h080,db); wr(16'h084,0); wr(16'h090,ab); wr(16'h094,0); wr(16'h0a0,ub); wr(16'h0a4,0);
      wr(16'h044,32'd1);
    end
  endtask
  task automatic chk(input logic [31:0] got,input logic [31:0] exp,input string name);
    begin if(got!==exp) begin $display("FAIL %s got %08x exp %08x",name,got,exp); errors++; end end
  endtask

  initial begin
    logic [31:0] st;
    for(i=0;i<65536;i++) mem[i]=8'hff;
    // RX queue 0 descriptors: separate writable header and payload buffers.
    put64(16'h1000,64'h7000); put32(16'h1008,32'd12); put16(16'h100c,16'h0003); put16(16'h100e,16'd1);
    put64(16'h1010,64'h8000); put32(16'h1018,32'd128); put16(16'h101c,16'h0002); put16(16'h101e,16'h0);
    put16(16'h2000,16'h0); put16(16'h2002,16'h1); put16(16'h2004,16'h0);
    // TX queue 1 descriptors: header then 60-byte frame payload.
    put64(16'h4000,64'h9000); put32(16'h4008,32'd12); put16(16'h400c,16'h0001); put16(16'h400e,16'd1);
    for(i=0;i<12;i++) mem[16'h9000+i]=8'h0; // no GSO/checksum offload in this baseline witness
    put64(16'h4010,64'ha000); put32(16'h4018,32'd60); put16(16'h401c,16'h0000); put16(16'h401e,16'h0);
    put16(16'h5000,16'h0); put16(16'h5002,16'h1); put16(16'h5004,16'h0);
    mem[16'ha000]=8'hd0; mem[16'ha001]=8'hd1; mem[16'ha002]=8'hd2; mem[16'ha003]=8'hd3;
    mem[16'ha004]=8'hd4; mem[16'ha005]=8'hd5; mem[16'ha006]=8'ha0; mem[16'ha007]=8'ha1;
    mem[16'ha008]=8'ha2; mem[16'ha009]=8'ha3; mem[16'ha00a]=8'ha4; mem[16'ha00b]=8'ha5;
    mem[16'ha00c]=8'h08; mem[16'ha00d]=8'h00;
    for(i=14;i<60;i++) mem[16'ha000+i]=8'h0;

    repeat(4) @(negedge clk); rst_n=1; repeat(2) @(negedge clk);
    rr(16'h000,st); chk(st,32'h74726976,"virtio magic");
    rr(16'h004,st); chk(st,32'd2,"virtio version");
    rr(16'h008,st); chk(st,32'd1,"virtio net device id");
    wr(16'h070,0); wr(16'h070,1); wr(16'h070,3);
    wr(16'h024,0); wr(16'h020,0);
    wr(16'h024,1); wr(16'h020,1); // VIRTIO_F_VERSION_1
    wr(16'h070,32'h0b); rr(16'h070,st); chk(st,32'h0b,"features ok status");
    progq(0,32'h1000,32'h2000,32'h3000);
    progq(1,32'h4000,32'h5000,32'h6000);
    wr(16'h070,32'h0f); rr(16'h070,st); chk(st,32'h0f,"driver ok status");
    wr(16'h050,32'd1); // notify TX queue
    repeat(5000) @(negedge clk);

    if(capn!=72) begin $display("FAIL loopback wire bytes %0d exp 72",capn); errors++; end
    if(capn>=22) begin
      for(i=0;i<7;i++) if(cap[i]!==8'h55) begin $display("FAIL preamble byte %0d",i); errors++; end
      if(cap[7]!==8'hd5 || cap[8]!==8'hd0 || cap[20]!==8'h08 || cap[21]!==8'h00) begin
        $display("FAIL loopback frame header"); errors++;
      end
    end
    for(i=0;i<12;i++) if(mem[16'h7000+i]!==8'h0) begin $display("FAIL rx virtio hdr %0d",i); errors++; end
    if(mem[16'h8000]!==8'hd0 || mem[16'h8005]!==8'hd5 || mem[16'h800c]!==8'h08 || mem[16'h800d]!==8'h00) begin
      $display("FAIL rx loopback payload"); errors++;
    end
    chk(rd32(16'h3008),32'd72,"rx used length");
    chk({16'h0,rd16(16'h3002)},32'd1,"rx used index");
    chk({16'h0,rd16(16'h6002)},32'd1,"tx used index");
    rr(16'h060,st); chk(st & 32'h1,32'h1,"used interrupt status");
    chk(rx_ue_count,1,"rx used event count");
    chk(tx_ue_count,1,"tx used event count");

    if(errors==0) $display("PASS tb_g6lc_net_virtio_port64");
    else $fatal(1,"FAIL tb_g6lc_net_virtio_port64 errors=%0d",errors);
    $finish;
  end
endmodule
