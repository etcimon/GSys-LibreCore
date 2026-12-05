// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Endpoint-shaped legacy loopback integration test: legacy registers/MAC,
// frame mux, byte loopback and RX fork in one composition.
`timescale 1ns/1ps
module tb_g6lc_net_legacy_system_loopback;
  initial forever begin #500; $display("mon t=%0t rst=%b txact=%b pos=%0d mtx=%0d mux=%0d lb=%0d mrx=%0d forkbc=%0d rsrfirst=%0d next=%0d",$time,rst_n,dut.tx_active_q,dut.tx_pos_q,mactx.state_q,mux.state_q,lb.count_q,macrx.state_q,fork0.b_cnt_q,dut.firstbuf_q,dut.nextbuf_q); $fflush(); end
  logic clk=0, rst_n=0; always #5 clk=~clk;
  integer clkmon=0; always @(posedge clk) begin clkmon=clkmon+1; if(clkmon<80) begin $display("clkmon %0d t=%0t legv=%b legready=%b mtxv=%b mtxr=%b wirev=%b wirer=%b lbv=%b lbr=%b",clkmon,$time,leg_txv,leg_txr,mactx_v,mactx_r,wire_v,wire_r,lb_v,lb_r); $fflush(); end end
  logic req,we; logic [15:0] addr; logic [63:0] wdata, rdata; logic [7:0] wstrb;
  logic rvalid,error,irq;
  logic leg_txv,leg_txr,leg_txl; logic [7:0] leg_txd;
  logic leg_rxv,leg_rxr,leg_rxl,leg_rxe; logic [7:0] leg_rxd; logic [15:0] leg_rxlen;
  g6lc_net_legacy dut(.clk_i(clk),.rst_ni(rst_n),.req_i(req),.we_i(we),.addr_i(addr),.wdata_i(wdata),.wstrb_i(wstrb),.rdata_o(rdata),.rvalid_o(rvalid),.error_o(error),.irq_o(irq),.phy_mdio_i(1'b1),.phy_mdio_o(),.phy_mdio_oe_o(),.phy_mdc_o(),.tx_valid_o(leg_txv),.tx_ready_i(leg_txr),.tx_data_o(leg_txd),.tx_last_o(leg_txl),.rx_valid_i(leg_rxv),.rx_ready_o(leg_rxr),.rx_data_i(leg_rxd),.rx_last_i(leg_rxl),.rx_error_i(leg_rxe),.rx_len_i(leg_rxlen));

  logic crc_start,crc_valid; logic [7:0] crc_data; logic [31:0] crc_fcs;
  g6lc_net_crc32 crc(.clk_i(clk),.rst_ni(rst_n),.start_i(crc_start),.valid_i(crc_valid),.data_i(crc_data),.crc_o(),.fcs_o(crc_fcs));
  logic mactx_v,mactx_r,mactx_s,mactx_e; logic [7:0] mactx_d;
  g6lc_net_mac_tx mactx(.clk_i(clk),.rst_ni(rst_n),.s_valid_i(leg_txv),.s_ready_o(leg_txr),.s_data_i(leg_txd),.s_last_i(leg_txl),.m_valid_o(mactx_v),.m_ready_i(mactx_r),.m_data_o(mactx_d),.m_sof_o(mactx_s),.m_eof_o(mactx_e),.crc_start_o(crc_start),.crc_valid_o(crc_valid),.crc_data_o(crc_data),.crc_fcs_i(crc_fcs));

  logic wire_v,wire_r,wire_s,wire_e; logic [7:0] wire_d;
  g6lc_net_frame_mux mux(.clk_i(clk),.rst_ni(rst_n),.a_valid_i(1'b0),.a_ready_o(),.a_data_i(8'h0),.a_sof_i(1'b0),.a_eof_i(1'b0),.b_valid_i(mactx_v),.b_ready_o(mactx_r),.b_data_i(mactx_d),.b_sof_i(mactx_s),.b_eof_i(mactx_e),.m_valid_o(wire_v),.m_ready_i(wire_r),.m_data_o(wire_d),.m_sof_o(wire_s),.m_eof_o(wire_e));

  logic lb_v,lb_r,lb_l; logic [7:0] lb_d;
  g6lc_net_loopback lb(.clk_i(clk),.rst_ni(rst_n),.tx_valid_i(wire_v),.tx_ready_o(wire_r),.tx_data_i(wire_d),.tx_eof_i(wire_e),.rx_valid_o(lb_v),.rx_ready_i(lb_r),.rx_data_o(lb_d),.rx_last_o(lb_l));

  logic fork_av,fork_al; logic [7:0] fork_ad;
  logic macrx_v,macrx_r,macrx_last; logic [7:0] macrx_d;
  g6lc_net_rx_fork fork0(.clk_i(clk),.rst_ni(rst_n),.s_valid_i(lb_v),.s_ready_o(lb_r),.s_data_i(lb_d),.s_last_i(lb_l),.a_valid_o(fork_av),.a_ready_i(1'b1),.a_data_o(fork_ad),.a_last_o(fork_al),.b_valid_o(macrx_v),.b_ready_i(macrx_r),.b_data_o(macrx_d),.b_last_o(macrx_last));
  g6lc_net_mac_rx macrx(.clk_i(clk),.rst_ni(rst_n),.s_valid_i(macrx_v),.s_ready_o(macrx_r),.s_data_i(macrx_d),.s_last_i(macrx_last),.m_valid_o(leg_rxv),.m_ready_i(leg_rxr),.m_data_o(leg_rxd),.m_last_o(leg_rxl),.m_error_o(leg_rxe),.m_len_o(leg_rxlen));

  task csr_write(input logic [15:0] a,input logic [63:0] d);
    begin @(negedge clk); addr=a; wdata=d; we=1; req=1; @(negedge clk); req=0; we=0; end
  endtask
  task csr_read(input logic [15:0] a,output logic [63:0] d);
    begin @(negedge clk); addr=a; we=0; req=1; #1 d=rdata; @(negedge clk); req=0; end
  endtask

  logic [63:0] val; int timeout;
  initial begin #100; $display("alive100 t=%0t",$time); $fflush(); end
  initial begin
    req=0;we=0;addr=0;wdata=0;wstrb=8'hff;
    repeat(5) @(negedge clk); rst_n=1;
    $display("stage ctrl t=%0t",$time); $fflush(); csr_write(16'h0808,64'h00c02301);
    $display("stage pkt t=%0t",$time); $fflush(); csr_write(16'h1000,64'h0002ffffffffffff);
    wstrb=8'h0f; csr_write(16'h1008,64'h0000000001000000);
    wstrb=8'hf0; csr_write(16'h1008,64'h3647b58800000000);
    wstrb=8'h0f; csr_write(16'h1010,64'h0000000000004e4c);
    wstrb=8'hff;
    $display("stage trigger t=%0t",$time); $fflush(); csr_write(16'h0810,64'd18);
    timeout=0;
    do begin csr_read(16'h0830,val); timeout++; if(timeout>2000) begin $display("FAIL legacy system loopback timeout rsr=%h mactx=%0d mux=%0d lb_cnt=%0d macrx=%0d legtxact=%0d legtxpos=%0d",val,mactx.state_q,mux.state_q,lb.count_q,macrx.state_q,dut.tx_active_q,dut.tx_pos_q); $fatal; end end while(!val[12]);
    if(val[13]!==1'b1) begin $display("FAIL irq missing rsr=%h",val); $fatal; end
    csr_read(16'h0840,val);
    if(val[15:0]!==16'd64) begin $display("FAIL len got %h",val); $fatal; end
    csr_read(16'h4000,val);
    if(val!==64'h0002ffffffffffff) begin $display("FAIL first8 got %h",val); $fatal; end
    $display("PASS tb_g6lc_net_legacy_system_loopback rsr=%h",val);
    $finish;
  end
endmodule
