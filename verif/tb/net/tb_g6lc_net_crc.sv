// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

module tb_g6lc_net_crc;
  logic clk = 0;
  logic rst_n = 0;
  logic start = 0, valid = 0;
  logic [7:0] data = 0;
  logic [31:0] crc, fcs;
  int errors = 0;

  always #5 clk = ~clk;

  g6lc_net_crc32 dut(
    .clk_i(clk), .rst_ni(rst_n), .start_i(start), .valid_i(valid),
    .data_i(data), .crc_o(crc), .fcs_o(fcs)
  );

  task automatic feed(input logic [7:0] b);
    begin
      @(negedge clk); data = b; valid = 1'b1;
      @(negedge clk); valid = 1'b0;
    end
  endtask

  initial begin
    repeat (4) @(negedge clk);
    rst_n = 1;
    @(negedge clk); start = 1;
    @(negedge clk); start = 0;
    feed(8'h31); feed(8'h32); feed(8'h33); feed(8'h34); feed(8'h35);
    feed(8'h36); feed(8'h37); feed(8'h38); feed(8'h39);
    repeat (2) @(negedge clk);
    if (fcs !== 32'hCBF43926) begin
      $display("FAIL crc32 check fcs=%08x expected=cbf43926", fcs);
      errors++;
    end
    if (errors == 0) $display("PASS tb_g6lc_net_crc");
    else $fatal(1, "FAIL tb_g6lc_net_crc errors=%0d", errors);
    $finish;
  end
endmodule
