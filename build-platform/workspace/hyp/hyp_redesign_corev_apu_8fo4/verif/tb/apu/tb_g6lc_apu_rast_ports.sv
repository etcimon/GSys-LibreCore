// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
module tb_g6lc_apu_rast_ports;
  import g6lc_apu_mp_pkg::*;
  bit clk, rst_n;
  logic [4:0] valid, ready, rsp_valid;
  apu_mp_req_t req [5];
  apu_mp_rsp_t rsp [5];
  logic [1:0] mv, mr, rv;
  apu_mp_req_t [1:0] mreq;
  apu_mp_rsp_t [1:0] mrsp;

  g6lc_apu_rast_ports #(.Clients(5), .Ports(2)) dut (
    .clk_i(clk), .rst_ni(rst_n), .valid_i(valid), .ready_o(ready), .req_i(req),
    .rsp_valid_o(rsp_valid), .rsp_o(rsp), .mp_valid_o(mv), .mp_ready_i(mr),
    .mp_req_o(mreq), .mp_rsp_valid_i(rv), .mp_rsp_i(mrsp)
  );
  task automatic tick;
    #2; clk = 1; #2; clk = 0;
  endtask
  initial begin
    for (int i = 0; i < 5; i++) req[i] = '{addr:64'(i)*8, default:'0};
    req[2].beats = 2;
    req[1].we = 1;
    req[1].beats = 2;
    valid = 0; mr = 0; rv = 0; mrsp = '0;
    tick();
    rst_n = 1;
    valid = 5'b00110;
    mr = 2'b10;
    #1; assert (mv == 3 && ready == 2 && mreq[0].addr == 16);
    tick();
    // A new, higher-priority request must not displace the stalled owner.
    valid = '1; mr = 3;
    #1; assert (ready == 6 && mreq[0].addr == 16 && mreq[1].addr == 8);
    tick();
    valid = 5'b11001;
    rv = 3; mrsp[1].last = 1; mrsp[0].rdata = 42;
    #1; assert (mv == 0 && rsp_valid == 6 && rsp[2].rdata == 42);
    tick();
    // Port 1 can move on while the port 0 read still owns its stripe.
    rv = 1; mrsp[0].last = 1; mrsp[0].err = 1;
    #1; assert ((ready & valid) == 8 && rsp_valid == 4 && rsp[2].err);
    tick();
    rv = 2; valid = 5'b10001;
    #1; assert ((ready & valid) == 16 && rsp_valid == 8 && mreq[0].addr == 32);
    tick();
    rv = 1; valid = 1;
    #1; assert (rsp_valid == 16 && (ready & valid) == 0);
    tick();
    rv = 0;
    #1; assert (ready == 1 && mreq[0].addr == 0);
    $display("PASS tb_g6lc_apu_rast_ports");
    $finish;
  end
endmodule
