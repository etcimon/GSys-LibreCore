// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Directed corner-case bench for g6lc_ai_policy_publish — the telemetry
// publish/hold handshake.  It joins a `done` completion and a `result_valid`
// telemetry capture in EITHER order, holds the captured result, and emits one
// snapshot on publish.  cancel_i aborts and clears.  This bench exercises:
//   * done-before-result and result-before-done orderings
//   * result value held across a later change (capture-at-valid, not publish)
//   * live result_i used when result_valid_i is still high at publish
//   * result_valid coincident with start_i is NOT captured (start resets)
//   * cancel mid-operation (priority over start) and snapshot clear
//   * ready_o low while a publish is in flight (start is gated by the assert)
//   * non-default Width parameter
//
// NOTE: the DUT asserts `start_i |-> ready_o`, so start_i is never pulsed
// while busy — that would be an illegal stimulus, not a functional corner.

`timescale 1ns/1ps

module tb_g6lc_ai_policy_publish;

  localparam int unsigned W = 64;

  logic             clk_i, rst_ni;
  logic             start_i, done_i, cancel_i, result_valid_i;
  logic [W-1:0]     result_i;
  logic             ready_o;
  logic [W-1:0]     snapshot_o;

  int unsigned errors, checks;

  g6lc_ai_policy_publish #(.Width(W)) dut (
      .clk_i, .rst_ni, .start_i, .done_i, .cancel_i, .result_valid_i,
      .result_i, .ready_o, .snapshot_o
  );

  initial clk_i = 0;
  always #5 clk_i = ~clk_i;

  task automatic idle;
    begin
      start_i=0; done_i=0; cancel_i=0; result_valid_i=0; result_i='0;
    end
  endtask

  task automatic tick; @(posedge clk_i); #1; endtask

  task automatic ck(input bit cond, input string tag);
    begin
      checks++;
      if (!cond) begin errors++; $display("FAIL %s", tag); end
    end
  endtask

  // Begin a fresh operation: pulse start_i for exactly one cycle.
  task automatic begin_op;
    begin
      @(negedge clk_i); start_i = 1'b1;
      @(posedge clk_i); #1; start_i = 1'b0;
      @(posedge clk_i); #1;   // let active_q settle to 1
    end
  endtask

  initial begin
    errors = 0; checks = 0;
    idle(); rst_ni = 0;
    repeat (3) tick();
    rst_ni = 1;
    repeat (2) tick();
    #1;

    ck(ready_o === 1'b1, "idle ready_o");
    ck(snapshot_o === '0, "idle snapshot zero");

    // ---- Case 1: result BEFORE done (either order must publish) ----
    begin_op();
    // deliver result first (active now), then done
    @(negedge clk_i); result_valid_i = 1'b1; result_i = 64'hDEAD_BEEF_1234_5678;
    @(posedge clk_i); #1;                 // result_q<=1, held_q<=DEAD...
    result_valid_i = 1'b0; result_i = '0;  // drop result early
    @(negedge clk_i); done_i = 1'b1;       // done arrives later
    @(posedge clk_i); #1;                 // publish fires -> snapshot=held
    ck(snapshot_o === 64'hDEAD_BEEF_1234_5678, "c1 snapshot holds early result");
    done_i = 1'b0;
    @(posedge clk_i); #1;
    ck(ready_o === 1'b1, "c1 ready after publish");

    // ---- Case 2: done BEFORE result; held value survives a live change ----
    begin_op();
    @(negedge clk_i); done_i = 1'b1;                 // done first
    @(posedge clk_i); #1;                            // done_q latched
    done_i = 1'b0;
    @(negedge clk_i);
    result_valid_i = 1'b1; result_i = 64'hAAAA_BBBB_CCCC_DDDD;
    @(posedge clk_i); #1;                            // held_q<=AAAA, result_q=1
    // mutate result_i while valid still high, then drop valid before next edge
    result_i = 64'h1111_2222_3333_4444;
    @(negedge clk_i); result_valid_i = 1'b0;
    @(posedge clk_i); #1;                            // publish uses held_q=AAAA
    ck(snapshot_o === 64'hAAAA_BBBB_CCCC_DDDD, "c2 held result not live-changed");
    ck(ready_o === 1'b1, "c2 ready after publish");

    // ---- Case 3: live result_i at publish (result_valid still high) ----
    begin_op();
    @(negedge clk_i);
    done_i = 1'b1; result_valid_i = 1'b1; result_i = 64'h5555_6666_7777_8888;
    @(posedge clk_i); #1;                 // publish uses live result_i
    ck(snapshot_o === 64'h5555_6666_7777_8888, "c3 live result at publish");
    done_i = 1'b0; result_valid_i = 1'b0; result_i = '0;
    @(posedge clk_i); #1;

    // ---- Case 4: cancel mid-operation clears and blocks ready ----
    begin_op();
    @(negedge clk_i); done_i = 1'b1;                 // only done so far
    @(posedge clk_i); #1; done_i = 1'b0;
    @(negedge clk_i); cancel_i = 1'b1;              // cancel while active
    @(posedge clk_i); #1;
    ck(ready_o === 1'b0, "c4 ready low during cancel");
    cancel_i = 1'b0;
    @(posedge clk_i); #1;
    ck(ready_o === 1'b1, "c4 ready restored after cancel");
    ck(snapshot_o === '0, "c4 snapshot cleared");

    // ---- Case 5: ready_o stays low while a publish is in flight ----
    begin_op();
    // active, nothing delivered yet -> busy, ready low (do NOT pulse start)
    ck(ready_o === 1'b0, "c5 busy ready_o low");
    @(posedge clk_i); #1;
    ck(ready_o === 1'b0, "c5 still busy next cycle");
    // finish it cleanly: done+result -> publish
    @(negedge clk_i); done_i = 1'b1; result_valid_i = 1'b1; result_i = 64'h9999;
    @(posedge clk_i); #1;
    done_i = 1'b0; result_valid_i = 1'b0;
    @(posedge clk_i); #1;
    ck(ready_o === 1'b1, "c5 clean after publish");

    // ---- Case 6: cancel has priority over start on the same cycle ----
    @(negedge clk_i); start_i = 1'b1; cancel_i = 1'b1;
    @(posedge clk_i); #1;
    start_i = 1'b0; cancel_i = 1'b0;
    @(posedge clk_i); #1;
    // cancel won: left idle -> ready high; a lone done/result won't publish
    ck(ready_o === 1'b1, "c6 cancel priority leaves idle");
    @(negedge clk_i); done_i = 1'b1; result_valid_i = 1'b1; result_i = 64'h1234;
    @(posedge clk_i); #1;
    ck(snapshot_o === '0, "c6 no publish without start");
    done_i = 1'b0; result_valid_i = 1'b0;
    @(posedge clk_i); #1;

    // ---- Case 7: result_valid coincident with start is dropped ----
    // start resets result_q/held; a result_valid on the start edge is not
    // captured because active_q was still 0.  Deliver result next cycle.
    @(negedge clk_i);
    start_i = 1'b1; result_valid_i = 1'b1; result_i = 64'hCAFE_F00D_DEAD_BEEF;
    @(posedge clk_i); #1;
    start_i = 1'b0; result_valid_i = 1'b0; result_i = '0;
    @(posedge clk_i); #1;                 // active=1 now; held_q did NOT take CAFE
    // done alone cannot publish (result_q still 0, valid now 0)
    @(negedge clk_i); done_i = 1'b1;
    @(posedge clk_i); #1;
    ck(snapshot_o === '0, "c7 coincident result dropped, no publish");
    done_i = 1'b0;
    // now deliver a real result -> publish
    @(negedge clk_i); result_valid_i = 1'b1; result_i = 64'h0BAD_F00D_1234_5678;
    @(posedge clk_i); #1;
    ck(snapshot_o === 64'h0BAD_F00D_1234_5678, "c7 later result publishes");
    result_valid_i = 1'b0;
    @(posedge clk_i); #1;

    $display("POLICY_PUBLISH checks=%0d errors=%0d", checks, errors);
    if (errors == 0) $display("PASS tb_g6lc_ai_policy_publish");
    else             $display("FAIL tb_g6lc_ai_policy_publish errors=%0d", errors);
    $finish;
  end

endmodule
