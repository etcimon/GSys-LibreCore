// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

module tb_g6lc_net_rxq_stream;
  logic clk=0,rst_n=0;
  logic enable=0,notify=0,nc;
  logic mrv,mrr,mrw; logic [63:0] ma,mwd; logic [2:0] ml; logic [7:0] mws;
  logic msrv=0; logic [63:0] mrd;
  logic rxv=0,rxr,rxl=0,rxe=0; logic [63:0] rxd=0; logic [3:0] rxlen=0;
  logic ue,busy,fault,drop; logic [15:0] la;
  logic [7:0] mem [0:65535];
  int errors=0,i,used_events=0;

  always #5 clk=~clk;
  assign mrr=1'b1;
  g6lc_net_rxq dut(.clk_i(clk),.rst_ni(rst_n),.enable_i(enable),.checksum_en_i(1'b1),.notify_i(notify),.notify_clear_o(nc),
    .desc_base_i(64'h1000),.avail_base_i(64'h2000),.used_base_i(64'h3000),.queue_num_i(16'd8),
    .mem_req_valid_o(mrv),.mem_req_ready_i(mrr),.mem_req_write_o(mrw),.mem_addr_o(ma),.mem_len_o(ml),
    .mem_wdata_o(mwd),.mem_wstrb_o(mws),.mem_rsp_valid_i(msrv),.mem_rdata_i(mrd),
    .rx_valid_i(rxv),.rx_ready_o(rxr),.rx_data_i(rxd),.rx_len_i(rxlen),.rx_last_i(rxl),.rx_error_i(rxe),
    .used_event_o(ue),.last_avail_o(la),.busy_o(busy),.fault_o(fault),.packet_dropped_o(drop));

  logic [3:0] rd_pipe_v=0;
  logic [63:0] rd_pipe_d [0:3];
  wire read_fire = mrv && mrr && !mrw;
  wire write_fire = mrv && mrr && mrw;
  always_ff @(posedge clk) begin
    if (write_fire) begin
      for (int b=0;b<8;b++) if (mws[b]) mem[ma+b] <= mwd[b*8 +: 8];
    end
    if (ue) used_events++;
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
  function automatic logic [7:0] framebyte(input integer frame,input integer pos);
    return 8'((frame*128) + (pos*5) + 1);
  endfunction
  task automatic rxframe(input integer frame,input integer len);
    integer pos,n;
    begin
      pos=0;
      while(pos<len) begin
        n=(len-pos>=8)?8:len-pos;
        rxd=64'h0;
        for(int b=0;b<n;b++) rxd[b*8 +: 8]=framebyte(frame,pos+b);
        @(negedge clk); rxlen=4'(n); rxl=(pos+n==len); rxv=1;
        @(negedge clk); rxv=0; rxl=0; rxlen=0;
        pos=pos+n;
      end
    end
  endtask
  task automatic check_frame(input integer frame,input integer len,input logic [15:0] base);
    int j;
    begin
      for(j=0;j<12;j++) if(mem[base+j]!==8'h0) begin
        $display("FAIL rx stream hdr frame %0d byte %0d %02x",frame,j,mem[base+j]); errors++;
      end
      for(j=0;j<len;j++) if(mem[base+12+j]!==framebyte(frame,j)) begin
        $display("FAIL rx stream frame %0d byte %0d got %02x exp %02x",frame,j,mem[base+12+j],framebyte(frame,j));
        errors++;
        j=len;
      end
    end
  endtask

  initial begin
    for(i=0;i<65536;i++) mem[i]=8'hff;
    // First frame: one unaligned writable descriptor covers both the 12-byte
    // header and a 1024-byte payload, forcing host-write batches to cross the
    // header/payload boundary and packet-RAM word boundaries.
    put64(16'h1000,64'h5003); put32(16'h1008,32'd1036); put16(16'h100c,16'h0002); put16(16'h100e,16'h0);
    // Second independent buffer validates readahead-ring reset and reuse with
    // a partial final 65-byte frame.
    put64(16'h1020,64'h6003); put32(16'h1028,32'd77); put16(16'h102c,16'h0002); put16(16'h102e,16'h0);
    put16(16'h2000,16'h0); put16(16'h2002,16'h2); put16(16'h2004,16'h0); put16(16'h2006,16'd2);

    repeat(4) @(negedge clk); rst_n=1; repeat(2) @(negedge clk); enable=1;
    rxframe(0,1024);
    wait(ue==1'b1);
    repeat(12) @(negedge clk);
    rxframe(1,65);
    repeat(3500) @(negedge clk);

    check_frame(0,1024,16'h5003);
    check_frame(1,65,16'h6003);
    if(used_events!==2) begin $display("FAIL rx stream used events %0d",used_events); errors++; end
    if(rd32(16'h3008)!==32'd1036) begin $display("FAIL first used len %08x",rd32(16'h3008)); errors++; end
    if(rd32(16'h3010)!==32'd77) begin $display("FAIL second used len %08x",rd32(16'h3010)); errors++; end
    if(rd16(16'h3002)!==16'd2) begin $display("FAIL used idx %04x",rd16(16'h3002)); errors++; end
    if(fault) begin $display("FAIL rx stream fault"); errors++; end
    $display("INFO rxq stream frames checked 1024,65");
    if(errors==0) $display("PASS tb_g6lc_net_rxq_stream");
    else $fatal(1,"FAIL tb_g6lc_net_rxq_stream errors=%0d",errors);
    $finish;
  end
endmodule
