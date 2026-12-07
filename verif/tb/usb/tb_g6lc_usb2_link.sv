// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

// USB2 port link FSM bench: attach debounce, reset sequencing, enable,
// suspend/resume, and disconnect transitions, with small parameterized
// counters.

module tb_g6lc_usb2_link;
  logic clk = 0;
  logic rst_n = 0;
  int errors = 0;

  logic connected = 0, ls_mode = 0;
  logic port_reset = 0, port_enable = 0, suspend = 0, resume = 0;
  logic conn_o, en_o, rst_o, sus_o, ls_o, chg_o;

  always #5 clk = ~clk;

  g6lc_usb2_link #(.RESET_BITS(32'd20), .DEBOUNCE_BITS(32'd5)) dut(
    .clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .connected_i(connected), .ls_mode_i(ls_mode),
    .port_reset_i(port_reset), .port_enable_i(port_enable),
    .suspend_i(suspend), .resume_i(resume),
    .connected_o(conn_o), .enabled_o(en_o), .reset_active_o(rst_o),
    .suspended_o(sus_o), .ls_o(ls_o), .state_change_o(chg_o)
  );

  initial begin
    repeat (4) @(negedge clk);
    rst_n = 1;
    repeat (2) @(negedge clk);

    if (conn_o) begin
      $display("FAIL link: connected before attach");
      errors++;
    end

    // attach (full speed wiring: ls_mode=0) and debounce
    connected = 1;
    repeat (10) @(negedge clk);
    if (!conn_o || en_o) begin
      $display("FAIL link: not attached after debounce conn=%0d en=%0d", conn_o, en_o);
      errors++;
    end

    // reset sequencing
    port_enable = 1;
    port_reset = 1;
    @(negedge clk);
    port_reset = 0;
    repeat (3) @(negedge clk);
    if (!rst_o) begin
      $display("FAIL link: reset not active during sequencing");
      errors++;
    end
    repeat (25) @(negedge clk);
    if (!en_o) begin
      $display("FAIL link: not enabled after reset");
      errors++;
    end

    // suspend/resume
    suspend = 1;
    @(negedge clk);
    suspend = 0;
    repeat (2) @(negedge clk);
    if (!sus_o || en_o) begin
      $display("FAIL link: suspend not entered");
      errors++;
    end
    resume = 1;
    @(negedge clk);
    resume = 0;
    repeat (2) @(negedge clk);
    if (!en_o) begin
      $display("FAIL link: resume did not restore enabled");
      errors++;
    end

    // disconnect
    connected = 0;
    repeat (2) @(negedge clk);
    if (conn_o || en_o) begin
      $display("FAIL link: disconnect not detected");
      errors++;
    end

    // low-speed attach latches ls
    ls_mode = 1;
    connected = 1;
    repeat (10) @(negedge clk);
    if (!ls_o) begin
      $display("FAIL link: low-speed not latched");
      errors++;
    end

    if (errors == 0) $display("PASS tb_g6lc_usb2_link");
    else $fatal(1, "FAIL tb_g6lc_usb2_link errors=%0d", errors);
    $finish;
  end
endmodule
