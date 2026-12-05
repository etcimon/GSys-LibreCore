// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

module tb_g6lc_net_frame_mux;
  logic clk=0,rst_n=0;
  logic av=0,ar,bv=0,br,mv,mr=1;
  logic [7:0] ad=0,bd=0,md;
  logic as=0,ae=0,bs=0,be=0,ms,me;
  logic [7:0] cap[0:31]; int n=0; int errors=0;
  always #5 clk=~clk;
  g6lc_net_frame_mux dut(.clk_i(clk),.rst_ni(rst_n),
    .a_valid_i(av),.a_ready_o(ar),.a_data_i(ad),.a_sof_i(as),.a_eof_i(ae),
    .b_valid_i(bv),.b_ready_o(br),.b_data_i(bd),.b_sof_i(bs),.b_eof_i(be),
    .m_valid_o(mv),.m_ready_i(mr),.m_data_o(md),.m_sof_o(ms),.m_eof_o(me));
  always @(posedge clk) begin if(mv&&mr) begin cap[n]=md; n++; end if($time<500) $display("t%0t av%b ar%b bv%b br%b mv%b md%02x sof%b eof%b",$time,av,ar,bv,br,mv,md,ms,me); end

  task automatic beat_a(input logic[7:0] d,input logic s,input logic e);
    begin @(negedge clk); ad=d; as=s; ae=e; av=1; wait(ar); @(negedge clk); av=0; as=0; ae=0; end
  endtask
  task automatic beat_b(input logic[7:0] d,input logic s,input logic e);
    begin @(negedge clk); bd=d; bs=s; be=e; bv=1; wait(br); @(negedge clk); bv=0; bs=0; be=0; end
  endtask

  initial begin
    #1000 $display("TIMEOUT n=%0d av%b ar%b bv%b br%b",n,av,ar,bv,br); $finish;
  end
  initial begin
    repeat(3) @(negedge clk); rst_n=1;
    fork
      begin beat_a(8'ha0,1,0); beat_a(8'ha1,0,0); beat_a(8'ha2,0,1); end
      begin beat_b(8'hb0,1,0); beat_b(8'hb1,0,1); end
    join
    repeat(4) @(negedge clk);
    if(n!=5) begin $display("FAIL mux count %0d exp 5",n); errors++; end
    if(!((cap[0]==8'ha0&&cap[1]==8'ha1&&cap[2]==8'ha2&&cap[3]==8'hb0&&cap[4]==8'hb1) ||
         (cap[0]==8'hb0&&cap[1]==8'hb1&&cap[2]==8'ha0&&cap[3]==8'ha1&&cap[4]==8'ha2))) begin
      $display("FAIL mux order %02x %02x %02x %02x %02x",cap[0],cap[1],cap[2],cap[3],cap[4]); errors++;
    end
    if(errors==0) $display("PASS tb_g6lc_net_frame_mux"); else $fatal(1,"FAIL tb_g6lc_net_frame_mux");
    $finish;
  end
endmodule
