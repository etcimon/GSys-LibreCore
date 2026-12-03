// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
module tb_g6lc_net_axi_slave32;
  logic clk=0,rst_n=0;
  logic [3:0] awid=0, bid, arid=0, rid; logic [63:0] awaddr=0,wdata=0,araddr=0,rdata;
  logic [7:0] awlen=0,wstrb=0,arlen=0; logic [2:0] awsize=3'd2,arsize=3'd2;
  logic awv=0,awr,wv=0,wr,wl=1,bv,br=1,arv=0,arr,rv,rr=1,rlast;
  logic [1:0] bresp,rresp;
  logic rrreq,rrwe,rrerr=0; logic[15:0] rraddr; logic[31:0] rrwd,rrrd; logic[3:0] rrws;
  logic [31:0] rf[0:255]; int errors=0;
  always #5 clk=~clk;
  g6lc_net_axi_slave32 #(.AxiIdWidth(4),.AxiUserWidth(1)) dut(.clk_i(clk),.rst_ni(rst_n),
    .aw_id_i(awid),.aw_addr_i(awaddr),.aw_len_i(awlen),.aw_size_i(awsize),.aw_valid_i(awv),.aw_ready_o(awr),
    .w_data_i(wdata),.w_strb_i(wstrb),.w_last_i(wl),.w_valid_i(wv),.w_ready_o(wr),
    .b_id_o(bid),.b_resp_o(bresp),.b_user_o(),.b_valid_o(bv),.b_ready_i(br),
    .ar_id_i(arid),.ar_addr_i(araddr),.ar_len_i(arlen),.ar_size_i(arsize),.ar_valid_i(arv),.ar_ready_o(arr),
    .r_id_o(rid),.r_data_o(rdata),.r_resp_o(rresp),.r_last_o(rlast),.r_user_o(),.r_valid_o(rv),.r_ready_i(rr),
    .reg_req_o(rrreq),.reg_we_o(rrwe),.reg_addr_o(rraddr),.reg_wdata_o(rrwd),.reg_wstrb_o(rrws),.reg_rdata_i(rrrd),.reg_error_i(rrerr));
  assign rrrd=rf[rraddr[9:2]];
  always_ff @(posedge clk) if(rrreq&&rrwe) rf[rraddr[9:2]]<=rrwd;
  task automatic awrite(input logic hi,input logic[15:0] a,input logic[31:0] d,input bit wfirst);
    begin
      if(wfirst) begin
        @(negedge clk); wdata=hi?{d,32'h0}:{32'h0,d}; wstrb=hi?8'hf0:8'h0f; wv=1;
        @(negedge clk); wv=0; awaddr=a; awv=1; @(negedge clk); awv=0;
      end else begin
        @(negedge clk); awaddr=a; awv=1; @(negedge clk); awv=0;
        wdata=hi?{d,32'h0}:{32'h0,d}; wstrb=hi?8'hf0:8'h0f; wv=1; @(negedge clk); wv=0;
      end
      repeat(6) @(negedge clk);
    end
  endtask
  task automatic awrite64(input logic[15:0] a,input logic[63:0] d,input bit wfirst);
    begin
      if(wfirst) begin
        @(negedge clk); wdata=d; wstrb=8'hff; wv=1;
        @(negedge clk); wv=0; awaddr=a; awsize=3'd3; awv=1; @(negedge clk); awv=0; awsize=3'd2;
      end else begin
        @(negedge clk); awaddr=a; awsize=3'd3; awv=1; @(negedge clk); awv=0; awsize=3'd2;
        wdata=d; wstrb=8'hff; wv=1; @(negedge clk); wv=0;
      end
      repeat(7) @(negedge clk);
    end
  endtask
  task automatic aread(input logic[15:0] a,output logic[63:0] d);
    begin @(negedge clk); araddr=a; arsize=3'd2; arv=1; @(negedge clk); arv=0; repeat(4) @(negedge clk); d=rdata; end
  endtask
  task automatic aread_sz(input logic[15:0] a,input logic[2:0] sz,output logic[63:0] d,output logic[1:0] resp);
    begin @(negedge clk); araddr=a; arsize=sz; arv=1; @(negedge clk); arv=0; repeat(4) @(negedge clk); d=rdata; resp=rresp; end
  endtask
  initial begin
    logic[63:0] got; logic [1:0] nresp;
    for(int i=0;i<256;i++) rf[i]=0;
    repeat(3) @(negedge clk); rst_n=1;
    awrite(0,16'h10,32'hdeadbeef,0);
    if(rf[4]!==32'hdeadbeef) begin $display("FAIL low write %x",rf[4]); errors++; end
    awrite(1,16'h14,32'hcafebabe,1);
    if(rf[5]!==32'hcafebabe) begin $display("FAIL high write-first %x",rf[5]); errors++; end
    aread(16'h10,got); if(got[31:0]!==32'hdeadbeef) begin $display("FAIL low read %x",got); errors++; end
    aread(16'h14,got); if(got[63:32]!==32'hcafebabe) begin $display("FAIL high read %x",got); errors++; end
    begin
      logic [63:0] ngot;
      aread_sz(16'h11,3'd0,ngot,nresp);
      if(nresp!==2'b00 || ngot[15:8]!==8'hbe) begin $display("FAIL byte read data=%x resp=%0d",ngot,nresp); errors++; end
      aread_sz(16'h12,3'd1,ngot,nresp);
      if(nresp!==2'b00 || ngot[31:16]!==16'hdead) begin $display("FAIL half read data=%x resp=%0d",ngot,nresp); errors++; end
      aread_sz(16'h16,3'd1,ngot,nresp);
      if(nresp!==2'b00 || ngot[63:48]!==16'hcafe) begin $display("FAIL high half read data=%x resp=%0d",ngot,nresp); errors++; end
      aread_sz(16'h13,3'd1,ngot,nresp);
      if(nresp!==2'b10) begin $display("FAIL crossing half accepted resp=%0d",nresp); errors++; end
      aread_sz(16'h10,3'd3,ngot,nresp);
      if(nresp!==2'b00 || ngot!==64'hcafebabedeadbeef) begin
        $display("FAIL wide read data=%x resp=%0d",ngot,nresp); errors++;
      end
    end
    awrite64(16'h20,64'h1122334455667788,0);
    if(rf[8]!==32'h55667788 || rf[9]!==32'h11223344) begin
      $display("FAIL wide write low=%x high=%x",rf[8],rf[9]); errors++;
    end
    awrite64(16'h28,64'haabbccddEEFF0011,1);
    if(rf[10]!==32'heeff0011 || rf[11]!==32'haabbccdd) begin
      $display("FAIL wide write-first low=%x high=%x",rf[10],rf[11]); errors++;
    end
    aread_sz(16'h20,3'd3,got,nresp);
    if(nresp!==2'b00 || got!==64'h1122334455667788) begin
      $display("FAIL wide readback data=%x resp=%0d",got,nresp); errors++;
    end
    if(errors==0) $display("PASS tb_g6lc_net_axi_slave32"); else $fatal(1,"FAIL tb_g6lc_net_axi_slave32");
    $finish;
  end
endmodule
