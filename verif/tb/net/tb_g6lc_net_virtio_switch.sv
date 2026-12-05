// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
module tb_g6lc_net_virtio_switch;
  logic clk=0,rst_n=0,req=0,we=0,rv,er; logic [15:0] addr=0; logic [31:0] wd=0,rd; logic [1:0] irq;
  logic [1:0] mv; logic [1:0] mr=0; logic [1:0] mw; logic [1:0] ms=0; logic [127:0] ma,mwd,mri=0; logic [5:0] ml; logic [15:0] mws;
  logic [1:0] txv; logic [1:0] txr=2'b11; logic [1:0] txs,txe; logic [1:0] rxv=0,rxr,rxl=0; logic [15:0] txd,rxd=0;
  int errors=0; logic [31:0] tmp;
  always #5 clk=~clk;
  g6lc_net_virtio_switch #(.NumPorts(2),.QueueDepth(8),.SpeedMbps(1000),
    .PortSpeedMbps({224'h0, 32'd10000, 32'd1000})) dut(.clk_i(clk),.rst_ni(rst_n),.testmode_i(1'b0),.link_up_i(2'b11),
    .req_i(req),.we_i(we),.addr_i(addr),.wdata_i(wd),.wstrb_i(4'hf),.rdata_o(rd),.rvalid_o(rv),.error_o(er),.irq_o(irq),
    .mem_req_valid_o(mv),.mem_req_ready_i(mr),.mem_req_write_o(mw),.mem_addr_o(ma),.mem_len_o(ml),.mem_wdata_o(mwd),.mem_wstrb_o(mws),.mem_rsp_valid_i(ms),.mem_rdata_i(mri),
    .eth_tx_valid_o(txv),.eth_tx_ready_i(txr),.eth_tx_data_o(txd),.eth_tx_sof_o(txs),.eth_tx_eof_o(txe),
    .eth_rx_valid_i(rxv),.eth_rx_ready_o(rxr),.eth_rx_data_i(rxd),.eth_rx_last_i(rxl));
  task automatic rr(input logic[15:0] a,output logic[31:0] d);
    begin @(negedge clk); addr=a; req=1; we=0; #1 d=rd; @(negedge clk); req=0; end
  endtask
  task automatic rrerr(input logic[15:0] a,output logic e);
    begin @(negedge clk); addr=a; req=1; we=0; #1 e=er; @(negedge clk); req=0; end
  endtask
  initial begin
    logic e;
    repeat(3) @(negedge clk); rst_n=1;
    rr(16'h8000,tmp); if(tmp!==32'h74726976) begin $display("FAIL slot0 magic %x",tmp); errors++; end
    rr(16'h8200,tmp); if(tmp!==32'h74726976) begin $display("FAIL slot1 magic %x",tmp); errors++; end
    rr(16'h810c,tmp); if(tmp!==32'd1000) begin $display("FAIL slot0 per-port speed %x",tmp); errors++; end
    rr(16'h830c,tmp); if(tmp!==32'd10000) begin $display("FAIL slot1 per-port speed %x",tmp); errors++; end
    rrerr(16'h8400,e); if(e!==1'b1) begin $display("FAIL out of range error behavior"); errors++; end
    if(errors==0) $display("PASS tb_g6lc_net_virtio_switch"); else $fatal(1,"FAIL tb_g6lc_net_virtio_switch");
    $finish;
  end
endmodule
