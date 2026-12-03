// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

module tb_g6lc_net_txq64_stream;
  logic clk=0,rst_n=0;
  logic enable=0,notify=0,nc;
  logic mrv,mrr,mrw; logic [63:0] ma,mwd; logic [2:0] ml; logic [7:0] mws;
  logic msrv=0; logic [63:0] mrd;
  logic fv,fr=1,fl,ue,busy,fault; logic [7:0] fd; logic [63:0] f8d; logic [3:0] f8l; logic [15:0] la;
  logic [7:0] mem [0:65535];
  logic [7:0] cap [0:2047];
  int capn=0,errors=0,i,cycle_count=0;
  int first_beat_cycle=-1,last_beat_cycle=-1,beats=0,frames=0;

  always #5 clk=~clk;
  assign mrr=1'b1;

  g6lc_net_txq #(.WideOutput(1'b1)) dut(.clk_i(clk),.rst_ni(rst_n),.enable_i(enable),.checksum_en_i(1'b1),.notify_i(notify),.notify_clear_o(nc),
    .desc_base_i(64'h1000),.avail_base_i(64'h2000),.used_base_i(64'h3000),.queue_num_i(16'd8),
    .mem_req_valid_o(mrv),.mem_req_ready_i(mrr),.mem_req_write_o(mrw),.mem_addr_o(ma),.mem_len_o(ml),
    .mem_wdata_o(mwd),.mem_wstrb_o(mws),.mem_rsp_valid_i(msrv),.mem_rdata_i(mrd),
    .frame_valid_o(fv),.frame_ready_i(fr),.frame_data_o(fd),.frame8_data_o(f8d),.frame8_len_o(f8l),.frame_last_o(fl),
    .used_event_o(ue),.last_avail_o(la),.busy_o(busy),.fault_o(fault));

  // Four-cycle pipelined memory-read latency, matching the latency class used
  // by the queue-level pipeline tests. Payload length is exact but read data
  // is always right-packed in the low lanes.
  logic [3:0] rd_pipe_v=0;
  logic [63:0] rd_pipe_d [0:3];
  wire read_fire = mrv && mrr && !mrw;
  wire write_fire = mrv && mrr && mrw;
  always_ff @(posedge clk) begin
    if (rst_n) cycle_count <= cycle_count + 1;
    if (write_fire) begin
      for (int b=0;b<8;b++) if (mws[b]) mem[ma+b] <= mwd[b*8 +: 8];
    end
    msrv <= rd_pipe_v[3] || write_fire;
    mrd <= write_fire ? 64'h0 : rd_pipe_d[3];
    rd_pipe_v <= {rd_pipe_v[2:0], read_fire};
    rd_pipe_d[3] <= rd_pipe_d[2];
    rd_pipe_d[2] <= rd_pipe_d[1];
    rd_pipe_d[1] <= rd_pipe_d[0];
    for (int b=0;b<8;b++) rd_pipe_d[0][b*8 +: 8] <= mem[ma+b];
  end

  always @(posedge clk) if (fv&&fr) begin
    if (beats==0) first_beat_cycle=cycle_count;
    last_beat_cycle=cycle_count;
    beats++;
    for (int lane=0;lane<8;lane++) if (lane<f8l) begin
      cap[capn]=f8d[lane*8 +: 8];
      capn++;
    end
    if (fl) frames++;
  end

  task automatic put16(input logic [15:0] a,input logic [15:0] d); begin mem[a]=d[7:0]; mem[a+1]=d[15:8]; end endtask
  task automatic put32(input logic [15:0] a,input logic [31:0] d); begin for(int b=0;b<4;b++) mem[a+b]=d[b*8 +: 8]; end endtask
  task automatic put64(input logic [15:0] a,input logic [63:0] d); begin for(int b=0;b<8;b++) mem[a+b]=d[b*8 +: 8]; end endtask

  initial begin
    for(i=0;i<65536;i++) mem[i]=0;
    // One descriptor contains the 12-byte virtio header followed by a
    // 1024-byte payload. The payload base is 4 mod 8, forcing the capture
    // writes to cross packet-RAM word boundaries.
    put64(16'h1000,64'h5000); put32(16'h1008,32'd1036); put16(16'h100c,16'h0000); put16(16'h100e,16'h0);
    put16(16'h2000,16'h0); put16(16'h2002,16'h1); put16(16'h2004,16'h0);
    for(i=0;i<1024;i++) mem[16'h500c+i]=8'((i*7)+3);

    repeat(4) @(negedge clk); rst_n=1; repeat(2) @(negedge clk); enable=1;
    @(negedge clk); notify=1; @(negedge clk); notify=0;
    repeat(1200) @(negedge clk);

    if(frames!==1) begin $display("FAIL stream frames %0d",frames); errors++; end
    if(beats!==128) begin $display("FAIL stream beats %0d exp 128",beats); errors++; end
    if(capn!==1024) begin $display("FAIL stream bytes %0d",capn); errors++; end
    if(first_beat_cycle>=0 && last_beat_cycle-first_beat_cycle!==127) begin
      $display("FAIL stream emission bubbles first=%0d last=%0d span=%0d",first_beat_cycle,last_beat_cycle,last_beat_cycle-first_beat_cycle);
      errors++;
    end
    for(i=0;i<1024 && i<capn;i++) begin
      if(cap[i]!==8'((i*7)+3)) begin
        $display("FAIL stream byte %0d got %02x exp %02x",i,cap[i],8'((i*7)+3));
        errors++;
        i=1024;
      end
    end
    if(fault) begin $display("FAIL txq stream fault"); errors++; end
    $display("INFO txq64 stream beats %0d span %0d",beats,last_beat_cycle-first_beat_cycle);
    if(errors==0) $display("PASS tb_g6lc_net_txq64_stream");
    else $fatal(1,"FAIL tb_g6lc_net_txq64_stream errors=%0d",errors);
    $finish;
  end
endmodule
