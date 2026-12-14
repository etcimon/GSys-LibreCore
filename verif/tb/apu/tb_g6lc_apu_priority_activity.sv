// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps
// Differential simulator probe, not a replacement for the pump RTL.
module tb_g6lc_apu_priority_activity;
  import g6lc_apu_bitops_pkg::*;
  logic [63:0] pending, alive, live, fatal, killed;
  logic [63:0] cached_fault, cached_alive;
  logic [63:0] prev_pending, prev_alive, prev_live, prev_fatal, prev_killed;
  logic valid;
  logic [6:0] previous_index;
  logic [63:0] previous_mask;
  int changes, selections;

  task automatic sample(input bit reset_epoch);
    logic [63:0] dirty, faults, beats, selected;
    logic [6:0] expected, actual;
    if (reset_epoch) valid = 0;
    dirty = !valid ? '1 : ((pending ^ prev_pending) | (alive ^ prev_alive) |
                          (live ^ prev_live) | (fatal ^ prev_fatal) | (killed ^ prev_killed));
    if ($test$plusargs("mutate") && valid) dirty &= ~64'd1;
    if (|dirty) begin
      changes++;
      cached_fault = (cached_fault & ~dirty) | (pending & live & ~killed & dirty);
      cached_alive = (cached_alive & ~dirty) | (alive & live & ~fatal & ~killed & dirty);
    end
    selected = |cached_fault ? cached_fault : cached_alive;
    if (!valid || selected != previous_mask) begin
      previous_mask = selected;
      previous_index = f_ctz64(selected);
      selections++;
    end
    actual = previous_index;
    // Independent scan: faults outrank heartbeat and low lanes win ties.
    expected = 64;
    for (int i = 63; i >= 0; --i) begin
      faults[i] = pending[i] && live[i] && !killed[i];
      beats[i] = alive[i] && live[i] && !fatal[i] && !killed[i];
      if (beats[i]) expected = 7'(i);
    end
    for (int i = 63; i >= 0; --i)
      if (faults[i]) expected = 7'(i);
    if (actual !== expected || faults !== cached_fault || beats !== cached_alive)
      $fatal(1, "priority mismatch actual=%0d expected=%0d", actual, expected);
    {prev_pending, prev_alive, prev_live, prev_fatal, prev_killed} =
        {pending, alive, live, fatal, killed};
    valid = 1;
  endtask

  initial begin
    pending = '0; alive = '0; live = '1; fatal = '0; killed = '0;
    sample(1);
    alive[0] = 1;
    sample(0);
    pending[63] = 1;
    sample(0);
    killed[63] = 1;
    sample(0);
    for (int i = 0; i < 4096; ++i) begin
      automatic int lane = i % 64;
      #1;
      case (i % 8)
        0: live = {$urandom, $urandom};
        1: pending[lane] = ~pending[lane];
        2: alive = {$urandom, $urandom};
        3: killed = {$urandom, $urandom};
        4: fatal = {$urandom, $urandom};
        5: begin pending = '0; pending[lane] = 1; end
        6: begin pending = '0; alive = '0; end
        7: begin pending = '1; killed = '0; end
      endcase
      sample(i % 101 == 0);
      repeat (3) sample(0);
    end
    if (changes >= 16388 || selections >= changes) $fatal(1, "no unchanged evaluations");
    $display("PASS tb_g6lc_apu_priority_activity checks=16388 dirty=%0d selections=%0d",
             changes, selections);
    $finish;
  end
endmodule
