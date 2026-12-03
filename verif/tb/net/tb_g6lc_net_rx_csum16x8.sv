// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

module tb_g6lc_net_rx_csum16x8;
  logic clk=0,rst_n=0;
  logic valid=0,last=0;
  logic [63:0] data=0;
  logic [3:0] len=0;
  logic done,supported,ok;
  int errors=0;
  logic [7:0] frame [0:59];

  always #5 clk=~clk;
  g6lc_net_rx_csum16x8 dut(.clk_i(clk),.rst_ni(rst_n),.valid_i(valid),.data_i(data),.len_i(len),.last_i(last),
    .done_o(done),.supported_o(supported),.csum_valid_o(ok));

  task automatic init_udp_frame;
    logic [7:0] base [0:45];
    int i;
    begin
      for(i=0;i<46;i++) base[i]=8'h0;
      base[0]=8'haa; base[1]=8'hbb; base[2]=8'hcc; base[3]=8'hdd; base[4]=8'hee; base[5]=8'hff;
      base[6]=8'h02; base[11]=8'h01; base[12]=8'h08; base[13]=8'h00;
      base[14]=8'h45; base[16]=8'h00; base[17]=8'h20; base[18]=8'h00; base[19]=8'h01;
      base[23]=8'h11; base[26]=8'hc0; base[27]=8'ha8; base[28]=8'h00; base[29]=8'h01;
      base[30]=8'hc0; base[31]=8'ha8; base[32]=8'h00; base[33]=8'h02;
      base[34]=8'h30; base[35]=8'h39; base[36]=8'h00; base[37]=8'h35; base[38]=8'h00; base[39]=8'h0c;
      base[40]=8'hc9; base[41]=8'h8d;
      base[42]=8'h41; base[43]=8'h42; base[44]=8'h43; base[45]=8'h44;
      for(i=0;i<60;i++) frame[i]=i<46?base[i]:8'h0;
    end
  endtask

  task automatic send_frame;
    int pos,l,b;
    begin
      pos=0;
      while(pos<60) begin
        l=(60-pos)>=8?8:(60-pos);
        data=64'h0;
        for(b=0;b<l;b++) data[b*8 +: 8]=frame[pos+b];
        len=l[3:0]; last=(pos+l)==60; valid=1;
        @(negedge clk);
        pos=pos+l;
      end
      valid=0; last=0; len=0; data=0;
    end
  endtask

  task automatic check_result(input bit exp_sup,input bit exp_ok,input string name);
    int n;
    begin
      n=0;
      while(!done && n<20) begin @(negedge clk); n++; end
      if(!done) begin $display("FAIL %s no done",name); errors++; end
      if(supported!==exp_sup || ok!==exp_ok) begin
        $display("FAIL %s supported=%0d valid=%0d exp %0d/%0d",name,supported,ok,exp_sup,exp_ok);
        errors++;
      end
    end
  endtask

  initial begin
    repeat(4) @(negedge clk); rst_n=1;
    init_udp_frame();

    // Positive: the externally validated UDP checksum 0xc98d must fold to
    // all ones together with the IPv4 pseudo-header; padding is excluded.
    send_frame(); check_result(1,1,"udp valid padded");

    // Negative: one flipped checksum bit must not be reported DATA_VALID.
    repeat(4) @(negedge clk);
    frame[41]=8'hcc;
    send_frame(); check_result(1,0,"udp bad checksum");

    // Zero UDP checksum is the no-checksum escape, not hardware validation.
    repeat(4) @(negedge clk);
    frame[40]=8'h00; frame[41]=8'h00;
    send_frame(); check_result(1,0,"udp zero checksum");

    // Unsupported EtherType must be checked-but-not-valid, never DATA_VALID.
    repeat(4) @(negedge clk);
    init_udp_frame(); frame[12]=8'h08; frame[13]=8'h06;
    send_frame(); check_result(0,0,"arp unsupported");

    if(errors==0) $display("PASS tb_g6lc_net_rx_csum16x8");
    else $fatal(1,"FAIL tb_g6lc_net_rx_csum16x8 errors=%0d",errors);
    $finish;
  end
endmodule
