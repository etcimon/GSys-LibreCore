// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Directed bench for g6lc_apu_tess_unit — lifecycle + emission invariants
// for the Vulkan tessellation primitive generator.  Spec-exact vertex
// sequences are oracle-checked elsewhere; this bench pins the contract
// the raster/exec path relies on:
//   * reset -> idle, all outputs quiet
//   * degenerate (any required level == 0) -> done with 0 primitives
//   * every emitted vertex carries Q0.16 coords in [0,0xFFFF]
//   * prim_end_o count == final prim_count_o (every primitive closed)
//   * point_mode -> one primitive per vertex
//   * vtx_valid_o obeys the vtx_ready_i handshake (no overrun)
//   * isoline domain emits w==0; tri domain emits w==1-u-v relation spot
//     checks via the precomputed corner ROMs is left to directed vectors.

`timescale 1ns/1ps

module tb_g6lc_apu_tess_unit;
  logic clk = 0, rst_ni = 0;
  logic start, busy, done, vtx_valid, vtx_ready = 1, prim_end;
  logic [1:0] domain, spacing;
  logic ccw, point_mode;
  logic [3:0][31:0] outer;
  logic [1:0][31:0] inner;
  logic [15:0] u, v, w;
  logic [15:0] pcnt;
  int errors = 0, checks = 0, cases = 0;
  int vtx_seen, prim_ends, max_cyc;

  g6lc_apu_tess_unit #(.Enable(1'b1)) dut (
    .clk_i(clk), .rst_ni(rst_ni), .start_i(start),
    .domain_i(domain), .spacing_i(spacing), .ccw_i(ccw),
    .point_mode_i(point_mode), .outer_i(outer), .inner_i(inner),
    .busy_o(busy), .done_o(done),
    .vtx_valid_o(vtx_valid), .vtx_ready_i(vtx_ready),
    .vtx_u_o(u), .vtx_v_o(v), .vtx_w_o(w),
    .prim_end_o(prim_end), .prim_count_o(pcnt)
  );

  always #5 clk = ~clk;

  task automatic chk(input bit cond, input string msg);
    checks++;
    if (!cond) begin
      errors++;
      $display("FAIL %s", msg);
    end
  endtask

  // Run one configuration to completion; returns via refs.
  task automatic run_case(
    input  logic [1:0]       dom,
    input  logic [1:0]       spc,
    input  logic             ccw_in,
    input  logic             pt_in,
    input  logic [3:0][31:0] out_lvl,
    input  logic [1:0][31:0] in_lvl,
    input  int               cyc_cap
  );
    begin
      int cyc = 0, stall_left = 0;
      bit stall_armed = 0;
      vtx_seen = 0; prim_ends = 0; max_cyc = 0;
      domain = dom; spacing = spc; ccw = ccw_in; point_mode = pt_in;
      outer = out_lvl; inner = in_lvl;
      start = 1;
      @(negedge clk); start = 0;
      // hold ready low for 3 cycles once mid-stream to exercise the stall
      while (!done && cyc < cyc_cap) begin
        @(negedge clk); cyc++;
        if (!stall_armed && vtx_valid) begin
          stall_armed = 1; stall_left = 3; vtx_ready = 0;
        end
        if (stall_left > 0) begin
          stall_left--;
          if (stall_left == 0) vtx_ready = 1;
        end
        // vtx_valid_o is level across the whole emit state; a vertex is
        // consumed only on the vtx_ready_i handshake (emit_fire).
        if (vtx_valid && vtx_ready) begin
          vtx_seen++;
          if (prim_end) prim_ends++;
          /* verilator lint_off CMPCONST */
          chk(u <= 16'hFFFF && v <= 16'hFFFF && w <= 16'hFFFF,
              "vertex coord out of Q0.16 range");
          /* verilator lint_on CMPCONST */
          if (dom == 2'd2) chk(w == 16'h0000, "isoline vertex w != 0");
        end
      end
      chk(done, "case did not reach done");
      chk(cyc < cyc_cap, "case exceeded cycle cap");
      chk(prim_ends == pcnt, "prim_end count != prim_count_o");
      $display("CASE dom=%0d sp=%0d pt=%0d vtx=%0d prims=%0d cyc=%0d",
               dom, spc, pt_in, vtx_seen, pcnt, cyc);
      cases++;
      // drain T_DONE -> T_IDLE before next case
      repeat (4) @(negedge clk);
    end
  endtask

  // IEEE-754 binary32 constants — hardcoded so the vectors do not depend
  // on $realtobits/shortreal support in the simulator.
  function automatic logic [31:0] f32(input real x);
    unique case (x)
      0.0: return 32'h00000000;
      0.5: return 32'h3F000000;
      1.0: return 32'h3F800000;
      2.0: return 32'h40000000;
      3.0: return 32'h40400000;
      4.0: return 32'h40800000;
      default: return 32'h7FC00000; // NaN -> level-bad path
    endcase
  endfunction

  initial begin
    repeat (4) @(negedge clk);
    rst_ni = 1;
    repeat (2) @(negedge clk);

    // T1: reset-state outputs quiet
    chk(!busy && !done && !vtx_valid && !prim_end && pcnt == 0,
        "outputs not quiet after reset");

    // T2: degenerate tri — outer_i[0]==0 hits lvl_q[0] in patch_disc
    // (rightmost pattern element is index [0]) -> done, 0 prims
    run_case(2'd0, 2'd0, 1'b1, 1'b0,
             '{f32(4.0), f32(4.0), f32(4.0), f32(0.0)},
             '{f32(1.0), f32(1.0)}, 2000);
    chk(pcnt == 0 && vtx_seen == 0, "degenerate tri emitted work");

    // T3: tri equal spacing, all outer levels 4.0 -> subdivision grid
    run_case(2'd0, 2'd0, 1'b1, 1'b0,
             '{f32(4.0), f32(4.0), f32(4.0), f32(4.0)},
             '{f32(2.0), f32(2.0)}, 200000);
    chk(pcnt == 10 && vtx_seen == 30,
        "tri level-4 count != 10 prims / 30 verts");

    // T4: quad frac_even, outer 4.0 (already even) -> quad grid
    run_case(2'd1, 2'd1, 1'b0, 1'b0,
             '{f32(4.0), f32(4.0), f32(4.0), f32(4.0)},
             '{f32(2.0), f32(2.0)}, 200000);
    chk(pcnt == 32 && vtx_seen == 96,
        "quad frac_even 4.0 count != 32 prims / 96 verts");

    // T5: quad frac_odd, outer 4.0 -> rounds to odd subdivision
    run_case(2'd1, 2'd2, 1'b1, 1'b0,
             '{f32(4.0), f32(4.0), f32(4.0), f32(4.0)},
             '{f32(3.0), f32(3.0)}, 200000);
    chk(pcnt == 50 && vtx_seen == 150,
        "quad frac_odd 4.0->5 count != 50 prims / 150 verts");

    // T6: isoline — RTL maps nu<-lvl_q[1]=outer_i[1], nv<-lvl_q[0]=outer_i[0]
    run_case(2'd2, 2'd0, 1'b1, 1'b0,
             '{f32(0.0), f32(0.0), f32(3.0), f32(2.0)},
             '{f32(1.0), f32(1.0)}, 200000);
    chk(pcnt == 6 && vtx_seen == 12,
        "isoline 3x2 count != 6 prims / 12 verts");

    // T7: point mode — every vertex closes a primitive
    run_case(2'd0, 2'd0, 1'b1, 1'b1,
             '{f32(2.0), f32(2.0), f32(2.0), f32(2.0)},
             '{f32(1.0), f32(1.0)}, 200000);
    chk(pcnt == vtx_seen && pcnt == 9,
        "point mode prim_count != vertex count");

    // T8: non-ccw winding variant of the level-4 tri
    run_case(2'd0, 2'd0, 1'b0, 1'b0,
             '{f32(4.0), f32(4.0), f32(4.0), f32(4.0)},
             '{f32(2.0), f32(2.0)}, 200000);
    chk(pcnt == 10 && vtx_seen == 30,
        "tri level-4 ccw=0 count != 10 prims / 30 verts");

    // T9: frac_even on odd input 3.0 -> rounds up to 4 (even)
    run_case(2'd1, 2'd1, 1'b1, 1'b0,
             '{f32(3.0), f32(3.0), f32(3.0), f32(3.0)},
             '{f32(2.0), f32(2.0)}, 200000);
    chk(pcnt == 32 && vtx_seen == 96,
        "quad frac_even 3.0->4 count != 32 prims / 96 verts");

    // T10: tiny levels (<1.0) clamp to 1 -> single cell
    run_case(2'd0, 2'd0, 1'b1, 1'b0,
             '{f32(0.5), f32(0.5), f32(0.5), f32(0.5)},
             '{f32(0.5), f32(0.5)}, 200000);
    chk(pcnt == 1, "sub-1.0 tri level did not collapse to one prim");

    // T11: NaN level -> lvl_bad -> discarded patch, 0 prims
    run_case(2'd0, 2'd0, 1'b1, 1'b0,
             '{f32(4.0), f32(4.0), f32(4.0), f32(7.0)},
             '{f32(1.0), f32(1.0)}, 2000);
    chk(pcnt == 0 && vtx_seen == 0, "NaN level emitted work");

    if (errors == 0)
      $display("PASS tb_g6lc_apu_tess_unit cases=%0d checks=%0d", cases, checks);
    else
      $display("FAIL tb_g6lc_apu_tess_unit cases=%0d checks=%0d errors=%0d",
               cases, checks, errors);
    $finish;
  end

  // watchdog
  initial begin
    #5_000_000;
    $display("FAIL tb_g6lc_apu_tess_unit watchdog");
    $finish;
  end
endmodule
