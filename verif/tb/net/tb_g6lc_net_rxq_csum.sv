// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

module tb_g6lc_net_rxq_csum;
  logic clk=0,rst_n=0;
  logic enable=0,notify=0,nc;
  logic mrv,mrr,mrw; logic [63:0] ma,mwd; logic [2:0] ml; logic [7:0] mws;
  logic msrv=0; logic [63:0] mrd;
  logic rxv=0,rxr,rxl=0,rxe=0; logic [63:0] rxd=0; logic [3:0] rxlen=0;
  logic ue,busy,fault,drop; logic [15:0] la;
  logic [7:0] mem [0:65535];
  logic [7:0] frame [0:59];
  int errors=0; int i; int payload_writes=0;
  logic [63:0] desc_base=64'h1000, avail_base=64'h2000, used_base=64'h3000;

  always #5 clk=~clk;
  assign mrr=1'b1;
  g6lc_net_rxq dut(.clk_i(clk),.rst_ni(rst_n),.enable_i(enable),.checksum_en_i(1'b1),.notify_i(notify),.notify_clear_o(nc),
    .desc_base_i(desc_base),.avail_base_i(avail_base),.used_base_i(used_base),.queue_num_i(16'd8),
    .mem_req_valid_o(mrv),.mem_req_ready_i(mrr),.mem_req_write_o(mrw),.mem_addr_o(ma),.mem_len_o(ml),
    .mem_wdata_o(mwd),.mem_wstrb_o(mws),.mem_rsp_valid_i(msrv),.mem_rdata_i(mrd),
    .rx_valid_i(rxv),.rx_ready_o(rxr),.rx_data_i(rxd),.rx_len_i(rxlen),.rx_last_i(rxl),.rx_error_i(rxe),
    .used_event_o(ue),.last_avail_o(la),.busy_o(busy),.fault_o(fault),.packet_dropped_o(drop));

  // Pipelined exact-length byte memory model. Reads may be accepted on
  // consecutive cycles and return in order four cycles later, matching the
  // DMA infrastructure contract used by the integrated endpoint.
  logic [3:0] rd_pipe_v=0;
  logic [63:0] rd_pipe_d [0:3];
  wire read_fire = mrv && mrr && !mrw;
  wire write_fire = mrv && mrr && mrw;
  always_ff @(posedge clk) begin
    if (mrv && mrr && mrw) begin
      for (int b=0;b<8;b++) if (mws[b]) mem[ma+b] <= mwd[b*8 +: 8];
      if (ma >= 16'h4000 && ma < 16'h6000) payload_writes++;
    end
    msrv <= rd_pipe_v[3] || write_fire;
    mrd <= write_fire ? 64'h0 : rd_pipe_d[3];
    rd_pipe_v <= {rd_pipe_v[2:0], read_fire};
    rd_pipe_d[3] <= rd_pipe_d[2];
    rd_pipe_d[2] <= rd_pipe_d[1];
    rd_pipe_d[1] <= rd_pipe_d[0];
    for (int b=0;b<8;b++) rd_pipe_d[0][b*8 +: 8] <= mem[ma+b];
  end

  task automatic put16(input logic [15:0] a,input logic [15:0] d); begin mem[a]=d[7:0]; mem[a+1]=d[15:8]; end endtask
  task automatic put32(input logic [15:0] a,input logic [31:0] d); begin for(int b=0;b<4;b++) mem[a+b]=d[b*8 +: 8]; end endtask
  task automatic put64(input logic [15:0] a,input logic [63:0] d); begin for(int b=0;b<8;b++) mem[a+b]=d[b*8 +: 8]; end endtask
  function automatic logic [31:0] rd32(input logic [15:0] a); return {mem[a+3],mem[a+2],mem[a+1],mem[a]}; endfunction
  function automatic logic [15:0] rd16(input logic [15:0] a); return {mem[a+1],mem[a]}; endfunction
  function automatic logic [7:0] framebyte(input integer pos);
    return frame[pos];
  endfunction
  task automatic rxbeat(input integer start, input integer n, input logic last);
    integer b;
    begin
      rxd = 64'h0;
      for (b = 0; b < n; b++) rxd[b*8 +: 8] = framebyte(start + b);
      @(negedge clk); rxlen = 4'(n); rxl = last; rxv = 1;
      @(negedge clk); rxv = 0; rxl = 0; rxlen = 0;
    end
  endtask

  initial begin
    for(i=0;i<60;i++) frame[i]=8'h0;
    frame[0]=8'haa; frame[1]=8'hbb; frame[2]=8'hcc; frame[3]=8'hdd; frame[4]=8'hee; frame[5]=8'hff;
    frame[6]=8'h02; frame[11]=8'h01; frame[12]=8'h08; frame[13]=8'h00;
    frame[14]=8'h45; frame[16]=8'h00; frame[17]=8'h20; frame[18]=8'h00; frame[19]=8'h01;
    frame[22]=8'h40; frame[23]=8'h11; frame[26]=8'hc0; frame[27]=8'ha8; frame[28]=8'h00; frame[29]=8'h01;
    frame[30]=8'hc0; frame[31]=8'ha8; frame[32]=8'h00; frame[33]=8'h02;
    frame[34]=8'h30; frame[35]=8'h39; frame[36]=8'h00; frame[37]=8'h35; frame[38]=8'h00; frame[39]=8'h0c;
    frame[40]=8'hc9; frame[41]=8'h8d;
    frame[42]=8'h41; frame[43]=8'h42; frame[44]=8'h43; frame[45]=8'h44;
    for(i=0;i<65536;i++) mem[i]=8'hff;
    // desc0: writable 12-byte virtio header; desc1: writable 128-byte packet buffer.
    put64(16'h1000,64'h4000); put32(16'h1008,32'd12); put16(16'h100c,16'h0003); put16(16'h100e,16'd1);
    put64(16'h1010,64'h5003); put32(16'h1018,32'd128); put16(16'h101c,16'h0002); put16(16'h101e,16'h0);
    put64(16'h1020,64'h4100); put32(16'h1028,32'd12); put16(16'h102c,16'h0003); put16(16'h102e,16'd3);
    put64(16'h1030,64'h5103); put32(16'h1038,32'd128); put16(16'h103c,16'h0002); put16(16'h103e,16'h0);
    put16(16'h2000,16'h0); put16(16'h2002,16'h1); put16(16'h2004,16'h0); put16(16'h2006,16'h2);

    repeat(4) @(negedge clk); rst_n=1; repeat(2) @(negedge clk); enable=1;
    // Feed a 60-byte frame without FCS in aligned beats, as emitted by the
    // wide RX MAC after preamble/FCS stripping.
    i=0;
    while(i<60) begin
      if(60-i>=8) rxbeat(i,8,i+8==60);
      else rxbeat(i,60-i,1);
      if(60-i>=8) i=i+8; else i=60;
    end
    repeat(1200) @(negedge clk);

    if(mem[16'h4000]!==8'h02) begin $display("FAIL rx DATA_VALID header %02x exp 02",mem[16'h4000]); errors++; end
    for(i=1;i<12;i++) if(mem[16'h4000+i]!==8'h0) begin $display("FAIL rx hdr byte %0d %02x",i,mem[16'h4000+i]); errors++; end
    for(i=0;i<46;i++) if(mem[16'h5003+i]!==frame[i]) begin $display("FAIL rx payload byte %0d got %02x exp %02x",i,mem[16'h5003+i],frame[i]); errors++; end
    if(rd32(16'h3004)!==32'd0) begin $display("FAIL used id %08x",rd32(16'h3004)); errors++; end
    if(rd32(16'h3008)!==32'd72) begin $display("FAIL used len %08x exp 72",rd32(16'h3008)); errors++; end
    if(rd16(16'h3002)!==16'd1) begin $display("FAIL first used idx %04x",rd16(16'h3002)); errors++; end

    // A bad checksum must not drop the packet or suppress DMA completion; it
    // only clears DATA_VALID in the second virtio header.
    frame[41]=8'h8e;
    put16(16'h2002,16'd2);
    @(negedge clk); notify=1; @(negedge clk); notify=0;
    i=0;
    while(i<60) begin
      if(60-i>=8) rxbeat(i,8,i+8==60);
      else rxbeat(i,60-i,1);
      if(60-i>=8) i=i+8; else i=60;
    end
    repeat(1200) @(negedge clk);

    if(mem[16'h4100]!==8'h00) begin $display("FAIL bad-csum DATA_VALID header %02x exp 00",mem[16'h4100]); errors++; end
    for(i=1;i<12;i++) if(mem[16'h4100+i]!==8'h0) begin $display("FAIL bad rx hdr byte %0d %02x",i,mem[16'h4100+i]); errors++; end
    for(i=0;i<46;i++) if(mem[16'h5103+i]!==frame[i]) begin $display("FAIL bad rx payload byte %0d got %02x exp %02x",i,mem[16'h5103+i],frame[i]); errors++; end
    if(rd32(16'h300c)!==32'd2) begin $display("FAIL second used id %08x exp 2",rd32(16'h300c)); errors++; end
    if(rd32(16'h3010)!==32'd72) begin $display("FAIL second used len %08x exp 72",rd32(16'h3010)); errors++; end
    if(rd16(16'h3002)!==16'd2) begin $display("FAIL second used idx %04x exp 2",rd16(16'h3002)); errors++; end
    if(la!==16'd2) begin $display("FAIL last avail %04x exp 2",la); errors++; end
    if(fault) begin $display("FAIL rxq fault"); errors++; end
    if(payload_writes!=20) begin $display("FAIL rxq payload write batches %0d exp 20",payload_writes); errors++; end
    else $display("INFO rxq payload write batches %0d",payload_writes);

    if(errors==0) $display("PASS tb_g6lc_net_rxq_csum");
    else $fatal(1,"FAIL tb_g6lc_net_rxq_csum errors=%0d",errors);
    $finish;
  end
endmodule
