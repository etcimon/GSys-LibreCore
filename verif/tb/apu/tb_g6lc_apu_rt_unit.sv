// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// tb_g6lc_apu_rt_unit — directed bench for the RT-H1 watertight
// Woop–Benthin–Wald ray-triangle intersector + RT-H2/H3 BVH2 closest-hit
// traversal engine (g6lc_apu_rt_unit).  Loads the shared BVH2 memory image
// (S1 single-tri, S2 watertight unit square, S3 3-level BVH, S4
// TerminateOnFirstHit scene) emitted by gen_rt_golden.py, fires all 32
// golden rays through the synchronous 1-cycle-latency word read port, and
// checks hit_valid/t/u/v/prim/geom/front_face plus perf_nodes/perf_tris
// bit-exactly.  Case 2 is the 16-ray shared-diagonal watertightness suite.
//
// Golden: rt_golden.svh (MEM_INIT + RAY_* inputs + EXP_* expected outputs),
// produced by verif/tb/apu/gen_rt_golden.py — an exact-Fraction IEEE-754
// model of the same Woop/slab/BVH2 algorithm.

`timescale 1ns/1ps

module tb_g6lc_apu_rt_unit;

  // ------------------------------------------------------------------
  // golden image (memory + per-ray inputs + expected outputs)
  // ------------------------------------------------------------------
  `include "rt_golden.svh"

  // per-case ray index ranges (from gen_rt_golden.py build())
  localparam int C1_LO = 0,  C1_HI = 5;    // single-tri hit/miss/clip/oblique
  localparam int C2_LO = 5,  C2_HI = 21;   // 16 watertight diagonal rays
  localparam int C3_LO = 21, C3_HI = 23;   // 3-level BVH closest-hit
  localparam int C4_LO = 23, C4_HI = 32;   // ray flags / cull / TOFH

  // ------------------------------------------------------------------
  // clock / reset
  // ------------------------------------------------------------------
  logic       clk;
  logic       rst_n;
  always #5 clk = ~clk;

  // ------------------------------------------------------------------
  // DUT signals
  // ------------------------------------------------------------------
  logic             start_i;
  logic [2:0][31:0] ray_org_i, ray_dir_i;
  logic [31:0]      t_min_i, t_max_i;
  logic [15:0]      ray_flags_i;
  logic [7:0]       cull_mask_i;
  logic [31:0]      bvh_root_i;
  logic             mem_rd_en_o;
  logic [31:0]      mem_rd_addr_o;
  logic [31:0]      mem_rd_data_i;
  logic             busy_o, done_o;
  logic             hit_valid_o;
  logic [31:0]      hit_t_o, hit_u_o, hit_v_o;
  logic [31:0]      hit_prim_id_o, hit_geom_id_o;
  logic             hit_front_face_o;
  logic [31:0]      perf_nodes_o, perf_tris_o;

  g6lc_apu_rt_unit #(
    .Enable(1'b1), .StackDepth(32)
  ) dut (
    .clk_i(clk), .rst_ni(rst_n),
    .start_i(start_i),
    .ray_org_i(ray_org_i), .ray_dir_i(ray_dir_i),
    .t_min_i(t_min_i), .t_max_i(t_max_i),
    .ray_flags_i(ray_flags_i), .cull_mask_i(cull_mask_i),
    .bvh_root_i(bvh_root_i),
    .mem_rd_en_o(mem_rd_en_o), .mem_rd_addr_o(mem_rd_addr_o),
    .mem_rd_data_i(mem_rd_data_i),
    .busy_o(busy_o), .done_o(done_o),
    .hit_valid_o(hit_valid_o), .hit_t_o(hit_t_o),
    .hit_u_o(hit_u_o), .hit_v_o(hit_v_o),
    .hit_prim_id_o(hit_prim_id_o), .hit_geom_id_o(hit_geom_id_o),
    .hit_front_face_o(hit_front_face_o),
    .perf_nodes_o(perf_nodes_o), .perf_tris_o(perf_tris_o)
  );

  // Enable=0 tie-off instance: inputs driven hard, every output must stay 0.
  logic             off_start, off_en, off_busy, off_done, off_hv, off_ff;
  logic [2:0][31:0] off_org, off_dir;
  logic [31:0]      off_tmin, off_tmax, off_addr, off_data;
  logic [15:0]      off_flags;
  logic [7:0]       off_cull;
  logic [31:0]      off_root, off_t, off_u, off_v, off_prim, off_geom;
  logic [31:0]      off_nodes, off_tris;
  g6lc_apu_rt_unit #(
    .Enable(1'b0), .StackDepth(32)
  ) dut_off (
    .clk_i(clk), .rst_ni(rst_n),
    .start_i(off_start),
    .ray_org_i(off_org), .ray_dir_i(off_dir),
    .t_min_i(off_tmin), .t_max_i(off_tmax),
    .ray_flags_i(off_flags), .cull_mask_i(off_cull),
    .bvh_root_i(off_root),
    .mem_rd_en_o(off_en), .mem_rd_addr_o(off_addr),
    .mem_rd_data_i(off_data),
    .busy_o(off_busy), .done_o(off_done),
    .hit_valid_o(off_hv), .hit_t_o(off_t),
    .hit_u_o(off_u), .hit_v_o(off_v),
    .hit_prim_id_o(off_prim), .hit_geom_id_o(off_geom),
    .hit_front_face_o(off_ff),
    .perf_nodes_o(off_nodes), .perf_tris_o(off_tris)
  );

  // ------------------------------------------------------------------
  // memory model: MEM_INIT image + 1-cycle synchronous read port
  // ------------------------------------------------------------------
  logic [31:0] mem [0:MEM_WORDS-1];
  logic [31:0] rd_data_q;

  always_ff @(posedge clk) begin
    if (mem_rd_en_o) begin
      rd_data_q <= mem[mem_rd_addr_o];
    end
  end
  assign mem_rd_data_i = rd_data_q;

  // ------------------------------------------------------------------
  // self-check plumbing
  // ------------------------------------------------------------------
  int unsigned checks;
  int unsigned errors;
  int unsigned wt_hits;      // case-2 watertight hits (expect 16/16)

  task automatic chk(input int idx, input string tag,
                     input logic [31:0] got, input logic [31:0] exp);
    checks++;
    if (got !== exp) begin
      if (errors < 24)
        $display("  MISMATCH ray%0d %-5s: got=%08h exp=%08h", idx, tag, got, exp);
      errors++;
    end
  endtask

  // ------------------------------------------------------------------
  // run one golden ray and compare all committed outputs + perf counts
  // ------------------------------------------------------------------
  task automatic run_ray(input int idx);
    int unsigned cyc;
    begin
      @(negedge clk);
      ray_org_i[0]  = RAY_ORG0[idx];
      ray_org_i[1]  = RAY_ORG1[idx];
      ray_org_i[2]  = RAY_ORG2[idx];
      ray_dir_i[0]  = RAY_D0[idx];
      ray_dir_i[1]  = RAY_D1[idx];
      ray_dir_i[2]  = RAY_D2[idx];
      t_min_i       = RAY_TMIN[idx];
      t_max_i       = RAY_TMAX[idx];
      ray_flags_i   = RAY_FLAGS[idx][15:0];
      cull_mask_i   = RAY_CULL[idx][7:0];
      bvh_root_i    = RAY_ROOT[idx];
      start_i       = 1'b1;
      @(posedge clk);
      @(negedge clk);
      start_i       = 1'b0;
      // wait for the 1-cycle done_o pulse (sample on negedge)
      cyc = 0;
      @(negedge clk);
      while (done_o !== 1'b1 && cyc < 4000000) begin
        @(negedge clk); cyc++;
      end
      if (done_o !== 1'b1) begin
        $display("FAIL ray%0d: done timeout after %0d cycles (busy=%b)",
                 idx, cyc, busy_o);
        errors++;
        return;
      end
      // outputs are registered at the done edge; let them settle one cycle
      @(negedge clk);
      chk(idx, "hitv",  {31'd0, hit_valid_o},      EXP_HITV[idx]);
      chk(idx, "t",     hit_t_o,                   EXP_T[idx]);
      chk(idx, "u",     hit_u_o,                   EXP_U[idx]);
      chk(idx, "v",     hit_v_o,                   EXP_V[idx]);
      chk(idx, "prim",  hit_prim_id_o,             EXP_PRIM[idx]);
      chk(idx, "geom",  hit_geom_id_o,             EXP_GEOM[idx]);
      chk(idx, "front", {15'd0, hit_front_face_o}, EXP_FRONT[idx]);
      chk(idx, "nodes", perf_nodes_o,              EXP_NODES[idx]);
      chk(idx, "tris",  perf_tris_o,               EXP_TRIS[idx]);
      // track watertight hits for the case-2 summary
      if (idx >= C2_LO && idx < C2_HI && hit_valid_o === 1'b1)
        wt_hits++;
      @(negedge clk);
    end
  endtask

  task automatic run_case(input int lo, input int hi, input string tag);
    for (int i = lo; i < hi; i++) run_ray(i);
    $display("CASE %-4s rays[%0d:%0d) done", tag, lo, hi);
  endtask

  // ------------------------------------------------------------------
  // main
  // ------------------------------------------------------------------
  initial begin
    checks = 0; errors = 0; wt_hits = 0;
    clk = 1'b0; rst_n = 1'b0; start_i = 1'b0;
    ray_org_i = '0; ray_dir_i = '0;
    t_min_i = '0; t_max_i = '0; ray_flags_i = '0;
    cull_mask_i = '0; bvh_root_i = '0;
    off_start = 1'b0; off_org = '0; off_dir = '0;
    off_tmin = '0; off_tmax = '0; off_flags = '0; off_cull = '0;
    off_root = '0; off_data = '0;

    // load the shared BVH2 memory image
    for (int i = 0; i < MEM_WORDS; i++) mem[i] = MEM_INIT[i];

    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // ---- cases 1-4: golden rays over the shared BVH2 image -------------
    run_case(C1_LO, C1_HI, "c1-single");
    run_case(C2_LO, C2_HI, "c2-watertight");
    run_case(C3_LO, C3_HI, "c3-bvh2");
    run_case(C4_LO, C4_HI, "c4-flags");

    // watertight summary: all 16 shared-diagonal rays must HIT
    $display("watertight diagonal rays: %0d/16 HIT", wt_hits);
    if (wt_hits != 16) begin
      $display("FAIL watertight: %0d/16 (expected 16/16)", wt_hits);
      errors++;
    end

    // ---- case 5: Enable=0 tie-off --------------------------------------
    begin : case5
      int bad5;
      bad5 = 0;
      // drive a real-looking request at the disabled instance
      @(negedge clk);
      off_start = 1'b1; off_org = '{32'h3F800000,32'h00000000,32'hBF800000};
      off_dir   = '{32'h40000000,32'h00000000,32'h3F800000};
      off_tmin  = 32'h00000000; off_tmax = 32'h42C80000;
      off_flags = 16'h000F; off_cull = 8'hFF; off_root = 32'h0000000C;
      @(posedge clk); @(negedge clk);
      off_start = 1'b0;
      repeat (40) @(negedge clk);
      if (off_en    !== 1'b0) begin $display("FAIL off: mem_rd_en=%b", off_en);    bad5++; end
      if (off_busy  !== 1'b0) begin $display("FAIL off: busy=%b",     off_busy);  bad5++; end
      if (off_done  !== 1'b0) begin $display("FAIL off: done=%b",     off_done);  bad5++; end
      if (off_hv    !== 1'b0) begin $display("FAIL off: hit_valid=%b",off_hv);    bad5++; end
      if (off_t     !== 32'h0) begin $display("FAIL off: hit_t=%h",    off_t);     bad5++; end
      if (off_u     !== 32'h0) begin $display("FAIL off: hit_u=%h",    off_u);     bad5++; end
      if (off_v     !== 32'h0) begin $display("FAIL off: hit_v=%h",    off_v);     bad5++; end
      if (off_prim  !== 32'h0) begin $display("FAIL off: prim=%h",     off_prim);  bad5++; end
      if (off_geom  !== 32'h0) begin $display("FAIL off: geom=%h",     off_geom);  bad5++; end
      if (off_ff    !== 1'b0) begin $display("FAIL off: front=%b",    off_ff);    bad5++; end
      if (off_nodes !== 32'h0) begin $display("FAIL off: nodes=%h",   off_nodes); bad5++; end
      if (off_tris  !== 32'h0) begin $display("FAIL off: tris=%h",    off_tris);  bad5++; end
      if (bad5 == 0) $display("CASE off   Enable=0 tie-off: all outputs 0  ok");
      else           errors += bad5;
    end

    $display("--------------------------------------------------------");
    $display("tb_g6lc_apu_rt_unit: checks=%0d errors=%0d", checks, errors);
    if (errors == 0)
      $display("PASS tb_g6lc_apu_rt_unit cases=5 checks=%0d watertight=%0d/16",
               checks, wt_hits);
    else
      $display("FAIL tb_g6lc_apu_rt_unit cases=5 checks=%0d errors=%0d",
               checks, errors);
    $finish;
  end

endmodule : tb_g6lc_apu_rt_unit
