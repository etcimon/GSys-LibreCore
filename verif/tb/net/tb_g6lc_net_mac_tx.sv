// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

module tb_g6lc_net_mac_tx;
  logic clk=0,rst_n=0;
  logic sv=0,sr,sl=0; logic [7:0] sd=0;
  logic mv,mr=1,ms,me; logic [7:0] md;
  logic cs,cv; logic [7:0] cd; logic [31:0] cr,ff;
  logic [7:0] cap[0:255]; int n=0; int errors=0;
  logic [7:0] frame[0:13];
  int i;

  always #5 clk=~clk;
  g6lc_net_crc32 crc(.clk_i(clk),.rst_ni(rst_n),.start_i(cs),.valid_i(cv),.data_i(cd),.crc_o(cr),.fcs_o(ff));
  g6lc_net_mac_tx dut(.clk_i(clk),.rst_ni(rst_n),.s_valid_i(sv),.s_ready_o(sr),.s_data_i(sd),.s_last_i(sl),
    .m_valid_o(mv),.m_ready_i(mr),.m_data_o(md),.m_sof_o(ms),.m_eof_o(me),
    .crc_start_o(cs),.crc_valid_o(cv),.crc_data_o(cd),.crc_fcs_i(ff));

  always @(posedge clk) if (mv && mr) begin cap[n]=md; n++; end

  task automatic send(input logic [7:0] b,input logic last);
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
    repeat(4) @(negedge clk); rst_n=1;
    for(i=0;i<14;i++) send(frame[i],i==13);
    repeat(100) @(negedge clk);
    if(n!=72) begin $display("FAIL mac_tx bytes=%0d expected=72",n); errors++; end
    if(n>=72) begin
      for(i=0;i<7;i++) if(cap[i]!==8'h55) errors++;
      if(cap[7]!==8'hd5) errors++;
      for(i=0;i<14;i++) if(cap[8+i]!==frame[i]) begin $display("FAIL frame byte %0d got %02x exp %02x",i,cap[8+i],frame[i]); errors++; end
      for(i=22;i<68;i++) if(cap[i]!==8'h00) errors++;
      if(cap[68]!==8'h13 || cap[69]!==8'h07 || cap[70]!==8'h13 || cap[71]!==8'h2a) begin
        $display("FAIL fcs got %02x%02x%02x%02x exp 1307132a",cap[68],cap[69],cap[70],cap[71]); errors++;
      end
    end
    if(errors==0) $display("PASS tb_g6lc_net_mac_tx");
    else $fatal(1,"FAIL tb_g6lc_net_mac_tx errors=%0d",errors);
    $finish;
  end
endmodule
