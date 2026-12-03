// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Directed independent-backpressure test for the receive fork. Both consumers
// must receive the same ordered byte/last stream even though their ready
// phases differ.

`timescale 1ns/1ps
module tb_g6lc_net_rx_fork;
  logic clk=0, rst_n=0;
  always #5 clk = ~clk;

  logic sv, sr, sl;
  logic [7:0] sd;
  logic av, ar, al, bv, br, bl;
  logic [7:0] ad, bd;

  g6lc_net_rx_fork #(.Depth(8)) dut (
    .clk_i(clk), .rst_ni(rst_n),
    .s_valid_i(sv), .s_ready_o(sr), .s_data_i(sd), .s_last_i(sl),
    .a_valid_o(av), .a_ready_i(ar), .a_data_o(ad), .a_last_o(al),
    .b_valid_o(bv), .b_ready_i(br), .b_data_o(bd), .b_last_o(bl)
  );

  integer sent=0, gota=0, gotb=0, errors=0, cyc=0;
  logic [7:0] expect_byte;

  function automatic logic [7:0] byte_at(input integer i);
    return 8'(8'h40 + i);
  endfunction
  function automatic logic last_at(input integer i);
    return ((i % 17) == 16) || (i == 99);
  endfunction

  always_ff @(posedge clk) begin
    cyc <= cyc + 1;
    if (!rst_n) begin
      sv <= 0; sd <= 0; sl <= 0; ar <= 0; br <= 0;
    end else begin
      if (!sv) begin
        if (sent < 100 && ((cyc % 3) != 2)) begin
          sv <= 1; sd <= byte_at(sent); sl <= last_at(sent);
        end
      end else if (sr) begin
        sent <= sent + 1;
        if (sent + 1 < 100) begin
          sd <= byte_at(sent + 1);
          sl <= last_at(sent + 1);
          sv <= ((cyc % 7) != 3);
        end else begin
          sv <= 0;
          sl <= 0;
        end
      end
      // Deliberately asymmetric but deterministic consumer backpressure.
      ar <= ((cyc % 5) != 1) && ((cyc % 7) != 4);
      br <= ((cyc % 4) != 2) && ((cyc % 9) != 6);
    end

    if (rst_n && av && ar) begin
      expect_byte = byte_at(gota);
      if (ad !== expect_byte || al !== last_at(gota)) begin
        $display("A mismatch idx=%0d data=%h exp=%h last=%0d explast=%0d", gota, ad, expect_byte, al, last_at(gota));
        errors = errors + 1;
      end
      gota <= gota + 1;
    end
    if (rst_n && bv && br) begin
      expect_byte = byte_at(gotb);
      if (bd !== expect_byte || bl !== last_at(gotb)) begin
        $display("B mismatch idx=%0d data=%h exp=%h last=%0d explast=%0d", gotb, bd, expect_byte, bl, last_at(gotb));
        errors = errors + 1;
      end
      gotb <= gotb + 1;
    end
    if (gota == 100 && gotb == 100) begin
      if (errors == 0) $display("PASS tb_g6lc_net_rx_fork bytes=100");
      else $fatal(1, "rx fork errors=%0d", errors);
      $finish;
    end
    if (cyc > 5000) $fatal(1, "rx fork timeout sent=%0d gota=%0d gotb=%0d", sent, gota, gotb);
  end

  initial begin
    repeat (4) @(posedge clk);
    rst_n <= 1;
  end
endmodule
