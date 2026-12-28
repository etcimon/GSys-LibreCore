// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps
// Match the vgsys channel-0 transfer join and the sys_mc 4:2/4:1 trees.
// Test AXI masters, not the complete engines or the system wrapper.
module tb_g6lc_apu_tdma_tree;
  bit clk;
  logic one, two;
  always #5 clk=~clk;
  tdma_tree_case #(.Ports(1)) merged(clk,one);
  tdma_tree_case #(.Ports(2)) split(clk,two);
  initial begin
    wait(one && two);
    $display("PASS tb_g6lc_apu_tdma_tree");
    $finish;
  end
  initial #10000 $fatal(1,"tree timeout");
endmodule

module tdma_tree_case #(parameter int Ports=1)(input logic clk, output bit done);
  import g6lc_apu_bus_pkg::*;
  bit rst_n;
  apu_dma_axi_req_t [4:0] src;
  apu_dma_axi_resp_t [4:0] ret;
  apu_dma_axi_req_t ch0, pair0, pair1;
  apu_dma_axi_resp_t cr, pr0, pr1;
  apu_dma_axi_req_t [Ports-1:0] bus;
  apu_dma_axi_resp_t [Ports-1:0] reply;
  g6lc_apu_tdma #(.Enable(1)) xfer(clk,rst_n,src[0],ret[0],src[4],ret[4],ch0,cr);
  g6lc_apu_tdma #(.Enable(1)) p01(clk,rst_n,ch0,cr,src[1],ret[1],pair0,pr0);
  g6lc_apu_tdma #(.Enable(1)) p23(clk,rst_n,src[2],ret[2],src[3],ret[3],pair1,pr1);
  if(Ports==1) begin : g_merge
    g6lc_apu_tdma #(.Enable(1)) both(clk,rst_n,pair0,pr0,pair1,pr1,bus[0],reply[0]);
  end else begin : g_split
    assign bus={pair1,pair0};
    assign {pr1,pr0}=reply;
  end

  // Xfer (4) and ch3 offer before the higher-priority channels.
  function automatic int owner(input int round, input int port);
    if(port==1) return round==0 ? 3 : (round==1 ? 2 : -1);
    case(round)
      0: return 4;
      1: return 0;
      2: return 1;
      3: return 3;
      default: return 2;
    endcase
  endfunction
  task automatic offer(input int s);
    src[s].ar_valid=1; src[s].ar.addr=64'h1000+64'(s)*256; src[s].ar.id=1; src[s].ar.size=3;
    src[s].aw_valid=1; src[s].aw.addr=64'h2000+64'(s)*256; src[s].aw.id=1; src[s].aw.size=3;
    src[s].w_valid=1; src[s].w.last=1; src[s].w.data=64'hca00+64'(s); src[s].w.strb='1;
  endtask
  initial begin
    src='0; reply='0; done=0;
    repeat(3) @(negedge clk); rst_n=1;
    offer(4); offer(3);
    @(negedge clk); for(int s=0;s<3;s++) offer(s);
    @(negedge clk);
    for(int round=0; round<(Ports==1 ? 5 : 3); round++) begin
      for(int step=0; step<7; step++) begin
        reply='0;
        for(int p=0;p<Ports;p++) begin
          automatic int s=owner(round,p);
          if(s>=0) begin
            reply[p].ar_ready=1; reply[p].aw_ready=1; reply[p].w_ready=(step!=0);
            reply[p].r_valid=(step>=2 && step<=4); reply[p].r.last=1;
            reply[p].r.id=step==4 ? 1 : 2; reply[p].r.data=64'hd000+64'(s)+64'(reply[p].r.id)*16;
            reply[p].b_valid=step>=5; reply[p].b.id=1; reply[p].b.resp=axi_pkg::RESP_SLVERR;
            src[s].r_ready=step>=3; src[s].b_ready=step==6;
          end
        end
        @(posedge clk);
        for(int p=0;p<Ports;p++) begin
          automatic int s=owner(round,p);
          if(s<0) begin
            if(bus[p].ar_valid || bus[p].aw_valid || bus[p].w_valid) $fatal(1,"extra offer");
          end else begin
            if(bus[p].ar_valid!==src[s].ar_valid || bus[p].aw_valid!==src[s].aw_valid || bus[p].w_valid!==src[s].w_valid ||
               (src[s].ar_valid && bus[p].ar!==src[s].ar) || (src[s].aw_valid && bus[p].aw!==src[s].aw) ||
               (src[s].w_valid && bus[p].w!==src[s].w) || ret[s].ar_ready!==reply[p].ar_ready ||
               ret[s].aw_ready!==reply[p].aw_ready || ret[s].w_ready!==reply[p].w_ready ||
               ret[s].r_valid!==reply[p].r_valid || ret[s].b_valid!==reply[p].b_valid ||
               (reply[p].r_valid && (ret[s].r!==reply[p].r || bus[p].r_ready!==src[s].r_ready)) ||
               (reply[p].b_valid && (ret[s].b!==reply[p].b || bus[p].b_ready!==src[s].b_ready)))
              $fatal(1,"tree %0d port %0d src %0d step %0d",Ports,p,s,step);
          end
        end
        for(int s=0;s<5;s++) begin
          if(s!=owner(round,0) && (Ports==1 || s!=owner(round,1)) &&
             (ret[s].ar_ready || ret[s].aw_ready || ret[s].w_ready || ret[s].r_valid || ret[s].b_valid))
            $fatal(1,"tree %0d parked source %0d",Ports,s);
        end
        @(negedge clk);
        for(int p=0;p<Ports;p++) begin
          automatic int s=owner(round,p);
          if(s>=0 && step==0) begin
            src[s].aw_valid=0; src[s].ar.id=2; src[s].ar.addr+=8;
          end
          if(s>=0 && step==1) begin src[s].ar_valid=0; src[s].w_valid=0; end
        end
      end
    end
    reply='0;
    repeat(2) begin
      @(posedge clk);
      for(int p=0;p<Ports;p++) if(bus[p].ar_valid || bus[p].aw_valid || bus[p].w_valid) $fatal(1,"replayed request");
    end
    $display("TDMA 4:%0d + xfer: 10 reads, 5 split writes retired", Ports);
    done=1;
  end
endmodule
