// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

module tb_g6lc_net_txq6464;
  logic clk=0,rst_n=0;
  logic enable=0,notify=0,nc;
  logic mrv,mrr,mrw; logic [63:0] ma,mwd; logic [2:0] ml; logic [7:0] mws;
  logic msrv=0; logic [63:0] mrd;
  logic fv,fr=1,fl,ue,busy,fault; logic [7:0] fd; logic [63:0] f8d; logic [3:0] f8l; logic [15:0] la;
  logic [7:0] mem [0:65535];
  logic [7:0] cap [0:2047]; int capn=0; int errors=0; int i; int frames=0;
  logic [63:0] desc_base=64'h1000, avail_base=64'h2000, used_base=64'h3000;

  always #5 clk=~clk;
  assign mrr=1'b1;

  g6lc_net_txq #(.WideOutput(1'b1)) dut(.clk_i(clk),.rst_ni(rst_n),.enable_i(enable),.notify_i(notify),.notify_clear_o(nc),
    .desc_base_i(desc_base),.avail_base_i(avail_base),.used_base_i(used_base),.queue_num_i(16'd8),
    .mem_req_valid_o(mrv),.mem_req_ready_i(mrr),.mem_req_write_o(mrw),.mem_addr_o(ma),.mem_len_o(ml),
    .mem_wdata_o(mwd),.mem_wstrb_o(mws),.mem_rsp_valid_i(msrv),.mem_rdata_i(mrd),
    .frame_valid_o(fv),.frame_ready_i(fr),.frame_data_o(fd),.frame8_data_o(f8d),.frame8_len_o(f8l),.frame_last_o(fl),
    .used_event_o(ue),.last_avail_o(la),.busy_o(busy),.fault_o(fault));

  // Pipelined exact-length byte memory model. Read data are right-packed
  // and return four cycles after acceptance, so the TXQ cannot pass by
  // serializing every payload chunk behind the preceding response.
  logic [3:0] rd_pipe_v=0;
  logic [63:0] rd_pipe_d [0:3];
  int inflight=0, max_inflight=0;
  int cycle_count=0, done_cycle=-1;
  wire read_fire = mrv && mrr && !mrw;
  always_ff @(posedge clk) begin
    if (rst_n) cycle_count <= cycle_count + 1;
    if (ue && done_cycle < 0) done_cycle <= cycle_count;
    if (mrv && mrr && mrw) begin
      for (int b=0;b<8;b++) if (mws[b]) mem[ma+b] <= mwd[b*8 +: 8];
    end
    msrv <= rd_pipe_v[3];
    mrd <= rd_pipe_d[3];
    rd_pipe_v <= {rd_pipe_v[2:0], read_fire};
    rd_pipe_d[3] <= rd_pipe_d[2];
    rd_pipe_d[2] <= rd_pipe_d[1];
    rd_pipe_d[1] <= rd_pipe_d[0];
    for (int b=0;b<8;b++) rd_pipe_d[0][b*8 +: 8] <= mem[ma+b];
    unique case ({read_fire, msrv})
      2'b10: inflight <= inflight + 1;
      2'b01: inflight <= inflight - 1;
      default: inflight <= inflight;
    endcase
    if (inflight > max_inflight) max_inflight <= inflight;
  end


  always @(posedge clk) if (rst_n) begin
    if ((mrv&&mrr&&!mrw) || msrv || ue || (dut.state_q <= 4))
      $display("DBG c%0d st%0d rf%0b ma%x rsp%0b rd%x la%0d rp%0d anew%0b fc%0b ue%0b",cycle_count,dut.state_q,(mrv&&mrr&&!mrw),ma,msrv,mrd,dut.last_avail_q,dut.ring_pos_q,dut.avail_has_new_q,dut.avail_first_captured_q,ue);
  end

  always @(posedge clk) if (fv&&fr) begin
    for (int lane=0;lane<8;lane++) if (lane<f8l) begin cap[capn]=f8d[lane*8 +: 8]; capn++; end
    if (fl) begin
      frames++;
      if (capn != frames*60) begin $display("FAIL txq64 frame %0d alignment capn=%0d",frames,capn); errors++; end
    end
  end

  task automatic put8(input logic [15:0] a,input logic [7:0] d); mem[a]=d; endtask
  task automatic put16(input logic [15:0] a,input logic [15:0] d); begin mem[a]=d[7:0]; mem[a+1]=d[15:8]; end endtask
  task automatic put32(input logic [15:0] a,input logic [31:0] d); begin for(int b=0;b<4;b++) mem[a+b]=d[b*8 +: 8]; end endtask
  task automatic put64(input logic [15:0] a,input logic [63:0] d); begin for(int b=0;b<8;b++) mem[a+b]=d[b*8 +: 8]; end endtask
  function automatic logic [31:0] rd32(input logic [15:0] a);
    return {mem[a+3],mem[a+2],mem[a+1],mem[a]};
  endfunction
  function automatic logic [15:0] rd16(input logic [15:0] a);
    return {mem[a+1],mem[a]};
  endfunction

  initial begin
    for(i=0;i<65536;i++) mem[i]=0;
    // Descriptor 0: 12-byte virtio header, NEXT to descriptor 1.
    put64(16'h1000,64'h4000); put32(16'h1008,32'd12); put16(16'h100c,16'h0001); put16(16'h100e,16'd1);
    // Descriptor 1: 60-byte Ethernet frame payload.
    put64(16'h1010,64'h5003); put32(16'h1018,32'd60); put16(16'h101c,16'h0000); put16(16'h101e,16'h0);
    // Second independent two-descriptor chain, published in the same avail
    // batch behind one doorbell. The engine must drain it by re-checking the
    // avail index after the first completion rather than requiring a second notify.
    put64(16'h1020,64'h4100); put32(16'h1028,32'd12); put16(16'h102c,16'h0001); put16(16'h102e,16'd3);
    put64(16'h1030,64'h5103); put32(16'h1038,32'd60); put16(16'h103c,16'h0000); put16(16'h103e,16'h0);
    // Avail ring: idx 2, head descriptors zero and two.
    put16(16'h2000,16'h0); put16(16'h2002,16'h2); put16(16'h2004,16'h0); put16(16'h2006,16'd2);
    // Test frame bytes d0..d5 a0..a5 ethertype then zero padding.
    mem[16'h5003]=8'hd0; mem[16'h5004]=8'hd1; mem[16'h5005]=8'hd2; mem[16'h5006]=8'hd3;
    mem[16'h5007]=8'hd4; mem[16'h5008]=8'hd5; mem[16'h5009]=8'ha0; mem[16'h500a]=8'ha1;
    mem[16'h500b]=8'ha2; mem[16'h500c]=8'ha3; mem[16'h500d]=8'ha4; mem[16'h500e]=8'ha5;
    mem[16'h500f]=8'h08; mem[16'h5010]=8'h00;
    mem[16'h5103]=8'hd0; mem[16'h5104]=8'hd1; mem[16'h5105]=8'hd2; mem[16'h5106]=8'hd3;
    mem[16'h5107]=8'hd4; mem[16'h5108]=8'hd5; mem[16'h5109]=8'ha0; mem[16'h510a]=8'ha1;
    mem[16'h510b]=8'ha2; mem[16'h510c]=8'ha3; mem[16'h510d]=8'ha4; mem[16'h510e]=8'ha5;
    mem[16'h510f]=8'h08; mem[16'h5110]=8'h00;

    repeat(4) @(negedge clk); rst_n=1; repeat(2) @(negedge clk); enable=1;
    @(negedge clk); notify=1; @(negedge clk); notify=0;
    // After the first packet completes, notify again without advancing the
    // avail index. This exercises the speculative no-new-descriptor path; a
    // false positive would re-emit the frame or corrupt the used ring.
    repeat(150) @(negedge clk);
    notify=1; @(negedge clk); notify=0;
    repeat(348) @(negedge clk);

    if(capn!=120) begin $display("FAIL txq frame bytes %0d exp 120",capn); errors++; end
    if(capn>=74) begin
      if(cap[0]!==8'hd0 || cap[5]!==8'hd5 || cap[6]!==8'ha0 || cap[12]!==8'h08 || cap[13]!==8'h00 ||
         cap[60]!==8'hd0 || cap[65]!==8'hd5 || cap[66]!==8'ha0 || cap[72]!==8'h08 || cap[73]!==8'h00) begin
        $display("FAIL txq payload content"); errors++;
      end
    end
    if(rd32(16'h3004)!==32'd0) begin $display("FAIL used id %08x",rd32(16'h3004)); errors++; end
    if(rd32(16'h3008)!==32'd0) begin $display("FAIL used len %08x",rd32(16'h3008)); errors++; end
    if(rd32(16'h300c)!==32'd2) begin $display("FAIL second used id %08x",rd32(16'h300c)); errors++; end
    if(rd32(16'h3010)!==32'd0) begin $display("FAIL second used len %08x",rd32(16'h3010)); errors++; end
    if(rd16(16'h3002)!==16'd2) begin $display("FAIL used idx %04x",rd16(16'h3002)); errors++; end
    if(la!==16'd2) begin $display("FAIL last avail %04x",la); errors++; end
    if(fault) begin $display("FAIL txq fault"); errors++; end
    $display("INFO txq64 done_cycle %0d max_inflight %0d",done_cycle,max_inflight);
    if(max_inflight<3) begin $display("FAIL txq64 payload reads not pipelined max_inflight=%0d",max_inflight); errors++; end

    if(errors==0) $display("PASS tb_g6lc_net_txq64");
    else $fatal(1,"FAIL tb_g6lc_net_txq64 errors=%0d",errors);
    $finish;
  end
endmodule
