// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

module tb_g6lc_net_mac_rx;
  logic clk=0,rst_n=0;
  logic sv=0,sr,sl=0; logic [7:0] sd=0;
  logic mv,mr=1,ml,me; logic [7:0] md; logic [15:0] ml16;
  logic [7:0] cap[0:2047]; int n=0; int errors=0; int i;
  logic [7:0] frame[0:59];
  logic [7:0] fcs[0:3];

  always #5 clk=~clk;
  g6lc_net_mac_rx dut(.clk_i(clk),.rst_ni(rst_n),.s_valid_i(sv),.s_ready_o(sr),.s_data_i(sd),.s_last_i(sl),
    .m_valid_o(mv),.m_ready_i(mr),.m_data_o(md),.m_last_o(ml),.m_error_o(me),.m_len_o(ml16));

  always @(posedge clk) if (mv && mr) begin
    cap[n]=md;
    if (ml) begin
      if (me) begin $display("FAIL rx frame error flag"); errors++; end
      if (ml16 !== (n[15:0] + 16'd1)) begin $display("FAIL rx len meta %0d n %0d",ml16,n); errors++; end
    end
    n++;
  end

  task automatic wirebyte(input logic [7:0] b,input logic last);
    begin
      @(negedge clk); sd=b; sl=last; sv=1;
      while (!sr) @(negedge clk);
      @(negedge clk); sv=0; sl=0;
    end
  endtask

  initial begin
    frame[0]=8'hd0; frame[1]=8'hd1; frame[2]=8'hd2; frame[3]=8'hd3; frame[4]=8'hd4; frame[5]=8'hd5;
    frame[6]=8'ha0; frame[7]=8'ha1; frame[8]=8'ha2; frame[9]=8'ha3; frame[10]=8'ha4; frame[11]=8'ha5;
    frame[12]=8'h08; frame[13]=8'h00;
    for(i=14;i<60;i++) frame[i]=8'h0;
    // zlib.crc32(frame) = 2a130713; wire order is little endian.
    fcs[0]=8'h13; fcs[1]=8'h07; fcs[2]=8'h13; fcs[3]=8'h2a;
    repeat(4) @(negedge clk); rst_n=1;
    for(i=0;i<7;i++) wirebyte(8'h55,0);
    wirebyte(8'hd5,0);
    for(i=0;i<60;i++) wirebyte(frame[i],0);
    for(i=0;i<4;i++) wirebyte(fcs[i],i==3);
    repeat(30) @(negedge clk);
    if(n!=60) begin $display("FAIL rx bytes %0d expected 60",n); errors++; end
    if(n>=60) for(i=0;i<60;i++) if(cap[i]!==frame[i]) begin $display("FAIL rx byte %0d got %02x exp %02x",i,cap[i],frame[i]); errors++; end
    if(errors==0) $display("PASS tb_g6lc_net_mac_rx");
    else $fatal(1,"FAIL tb_g6lc_net_mac_rx errors=%0d",errors);
    $finish;
  end
endmodule
