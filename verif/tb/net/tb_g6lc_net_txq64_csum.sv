// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

module tb_g6lc_net_txq64_csum;
  logic clk=0,rst_n=0;
  logic enable=0,notify=0,nc;
  logic mrv,mrr,mrw; logic [63:0] ma,mwd; logic [2:0] ml; logic [7:0] mws;
  logic msrv=0; logic [63:0] mrd;
  logic fv,fr=1,fl,ue,busy,fault; logic [7:0] fd; logic [63:0] f8d; logic [3:0] f8l; logic [15:0] la;
  logic [7:0] mem [0:65535];
  logic [7:0] cap [0:2047];
  logic [7:0] exp [0:45];
  int capn=0,errors=0,i,frames=0;

  always #5 clk=~clk;
  assign mrr=1'b1;

  g6lc_net_txq #(.WideOutput(1'b1)) dut(.clk_i(clk),.rst_ni(rst_n),.enable_i(enable),.checksum_en_i(1'b1),.notify_i(notify),.notify_clear_o(nc),
    .desc_base_i(64'h1000),.avail_base_i(64'h2000),.used_base_i(64'h3000),.queue_num_i(16'd8),
    .mem_req_valid_o(mrv),.mem_req_ready_i(mrr),.mem_req_write_o(mrw),.mem_addr_o(ma),.mem_len_o(ml),
    .mem_wdata_o(mwd),.mem_wstrb_o(mws),.mem_rsp_valid_i(msrv),.mem_rdata_i(mrd),
    .frame_valid_o(fv),.frame_ready_i(fr),.frame_data_o(fd),.frame8_data_o(f8d),.frame8_len_o(f8l),.frame_last_o(fl),
    .used_event_o(ue),.last_avail_o(la),.busy_o(busy),.fault_o(fault));

  logic [3:0] rd_pipe_v=0;
  logic [63:0] rd_pipe_d [0:3];
  wire read_fire = mrv && mrr && !mrw;
  wire write_fire = mrv && mrr && mrw;
  always_ff @(posedge clk) begin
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
    // Virtio header: NEEDS_CSUM, no GSO, csum_start=34, csum_offset=6.
    mem[16'h5000]=8'h01;
    mem[16'h5006]=8'd34; mem[16'h5007]=8'h0;
    mem[16'h5008]=8'd6; mem[16'h5009]=8'h0;
    // A header-only first descriptor is chained to the 46-byte UDP/IPv4
    // payload descriptor, matching the production-relevant split layout. The UDP checksum field initially contains the
    // uncomplemented IPv4 pseudo-header sum 0x8171; hardware must emit 0xc98d.
    put64(16'h1000,64'h5000); put32(16'h1008,32'd12); put16(16'h100c,16'h0001); put16(16'h100e,16'd1);
    put64(16'h1010,64'h500c); put32(16'h1018,32'd46); put16(16'h101c,16'h0000); put16(16'h101e,16'h0);
    put16(16'h2000,16'h0); put16(16'h2002,16'h1); put16(16'h2004,16'h0);
    mem[16'h500c]=8'haa;
    mem[16'h500d]=8'hbb;
    mem[16'h500e]=8'hcc;
    mem[16'h500f]=8'hdd;
    mem[16'h5010]=8'hee;
    mem[16'h5011]=8'hff;
    mem[16'h5012]=8'h02;
    mem[16'h5013]=8'h00;
    mem[16'h5014]=8'h00;
    mem[16'h5015]=8'h00;
    mem[16'h5016]=8'h00;
    mem[16'h5017]=8'h01;
    mem[16'h5018]=8'h08;
    mem[16'h5019]=8'h00;
    mem[16'h501a]=8'h45;
    mem[16'h501b]=8'h00;
    mem[16'h501c]=8'h00;
    mem[16'h501d]=8'h20;
    mem[16'h501e]=8'h00;
    mem[16'h501f]=8'h01;
    mem[16'h5020]=8'h00;
    mem[16'h5021]=8'h00;
    mem[16'h5022]=8'h40;
    mem[16'h5023]=8'h11;
    mem[16'h5024]=8'h00;
    mem[16'h5025]=8'h00;
    mem[16'h5026]=8'hc0;
    mem[16'h5027]=8'ha8;
    mem[16'h5028]=8'h00;
    mem[16'h5029]=8'h01;
    mem[16'h502a]=8'hc0;
    mem[16'h502b]=8'ha8;
    mem[16'h502c]=8'h00;
    mem[16'h502d]=8'h02;
    mem[16'h502e]=8'h30;
    mem[16'h502f]=8'h39;
    mem[16'h5030]=8'h00;
    mem[16'h5031]=8'h35;
    mem[16'h5032]=8'h00;
    mem[16'h5033]=8'h0c;
    mem[16'h5034]=8'h81;
    mem[16'h5035]=8'h71;
    mem[16'h5036]=8'h41;
    mem[16'h5037]=8'h42;
    mem[16'h5038]=8'h43;
    mem[16'h5039]=8'h44;
    exp[0]=8'haa;
    exp[1]=8'hbb;
    exp[2]=8'hcc;
    exp[3]=8'hdd;
    exp[4]=8'hee;
    exp[5]=8'hff;
    exp[6]=8'h02;
    exp[7]=8'h00;
    exp[8]=8'h00;
    exp[9]=8'h00;
    exp[10]=8'h00;
    exp[11]=8'h01;
    exp[12]=8'h08;
    exp[13]=8'h00;
    exp[14]=8'h45;
    exp[15]=8'h00;
    exp[16]=8'h00;
    exp[17]=8'h20;
    exp[18]=8'h00;
    exp[19]=8'h01;
    exp[20]=8'h00;
    exp[21]=8'h00;
    exp[22]=8'h40;
    exp[23]=8'h11;
    exp[24]=8'h00;
    exp[25]=8'h00;
    exp[26]=8'hc0;
    exp[27]=8'ha8;
    exp[28]=8'h00;
    exp[29]=8'h01;
    exp[30]=8'hc0;
    exp[31]=8'ha8;
    exp[32]=8'h00;
    exp[33]=8'h02;
    exp[34]=8'h30;
    exp[35]=8'h39;
    exp[36]=8'h00;
    exp[37]=8'h35;
    exp[38]=8'h00;
    exp[39]=8'h0c;
    exp[40]=8'hc9;
    exp[41]=8'h8d;
    exp[42]=8'h41;
    exp[43]=8'h42;
    exp[44]=8'h43;
    exp[45]=8'h44;

    repeat(4) @(negedge clk); rst_n=1; repeat(2) @(negedge clk); enable=1;
    @(negedge clk); notify=1; @(negedge clk); notify=0;
    repeat(500) @(negedge clk);

    if(frames!==1) begin $display("FAIL csum frames %0d",frames); errors++; end
    if(capn!==46) begin $display("FAIL csum bytes %0d exp 46",capn); errors++; end
    for(i=0;i<46 && i<capn;i++) begin
      if(cap[i]!==exp[i]) begin
        $display("FAIL csum byte %0d got %02x exp %02x",i,cap[i],exp[i]);
        errors++;
      end
    end
    if(cap[40]!==8'hc9 || cap[41]!==8'h8d) begin
      $display("FAIL inserted checksum %02x%02x exp c98d",cap[40],cap[41]);
      errors++;
    end
    if(fault) begin $display("FAIL txq csum fault"); errors++; end

    // Negative control: an unsupported nonzero virtio GSO type must not be
    // emitted as a frame; it is a driver protocol fault/drop. Reset the
    // queue, reuse the same descriptor chain, and change only header byte 1.
    repeat(4) @(negedge clk); rst_n=0;
    repeat(4) @(negedge clk); rst_n=1;
    mem[16'h5001]=8'h01;
    capn=0; frames=0;
    @(negedge clk); notify=1; @(negedge clk); notify=0;
    repeat(300) @(negedge clk);
    if(frames!==0 || capn!==0) begin
      $display("FAIL unsupported gso emitted frames=%0d bytes=%0d",frames,capn);
      errors++;
    end
    if(!fault) begin $display("FAIL unsupported gso did not fault"); errors++; end

    if(errors==0) $display("PASS tb_g6lc_net_txq64_csum");
    else $fatal(1,"FAIL tb_g6lc_net_txq64_csum errors=%0d",errors);
    $finish;
  end
endmodule
