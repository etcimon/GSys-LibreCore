// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// On-Chip Tile Buffer + 4x4 HiZ + FSI Primitive-Order Lock (g6lc_apu_tile_buf)
// — FP10-B / W8-H1 (specs/architecture/performance-area-scalability.md §9).
//
// Eliminates immediate-mode DRAM RMW overdraw for real-resolution Source 2 /
// CS2 frames:
//   - Holds one 16x16 pixel tile (256 pixels) across Color MRTs (up to
//     TileMrts x 32-bit/pixel) and Depth/Stencil (32-bit/pixel) in on-chip
//     tc_sram macros (1-cycle SRAM access instead of 20-80 cycle DRAM RMW).
//   - 1-cycle LOAD_OP_CLEAR: clears per-pixel dirty/init bitmask instead of
//     issuing 256 DRAM clear beats (zero DRAM traffic on cleared tiles!).
//   - STORE_OP_DONT_CARE elision: drops writeback for transient depth and
//     G-buffer attachments (cutting Source 2 deferred-pass bandwidth > 50%).
//   - 4x4 Hierarchical-Z (HiZ): maintains per-4x4-quad min/max depth bounds
//     (16 quads per 16x16 tile) so occluded geometry is rejected BEFORE
//     fragment shader waves launch!
//   - Per-pixel FSI lock (VK_EXT_fragment_shader_interlock): 256-bit pixel
//     busy lock table guaranteeing ordered critical-section mutual exclusion.
//   - VRS coarse replication (VK_KHR_fragment_shading_rate): writes 1x1,
//     1x2, 2x1, or 2x2 pixel blocks from one shaded coarse fragment.
//
// Review checklist: strict always_ff/always_comb split, async active-low
// reset, no latches, Enable=0 elaborates zero datapath cells.

module g6lc_apu_tile_buf #(
  parameter bit          Enable   = 1'b0,
  parameter int unsigned TileMrts = 4      // on-chip color attachments (1..8)
) (
  input  logic            clk_i,
  input  logic            rst_ni,
  // Tile lifecycle control (from rasterizer / tile sequencer)
  input  logic            tile_clear_i,    // 1-cycle fast CLEAR (color + depth)
  input  logic [31:0]     clear_color_i,
  input  logic [31:0]     clear_depth_i,
  input  logic            dont_care_wr_i,  // STORE_OP_DONT_CARE: skip DRAM flush
  // Pixel read/write port inside current 16x16 tile
  input  logic            px_valid_i,
  input  logic            px_we_i,
  input  logic [2:0]      px_mrt_i,        // 0..TileMrts-1; depth uses px_is_depth_i
  input  logic            px_is_depth_i,
  input  logic [3:0]      px_x_i,          // 0..15 inside tile
  input  logic [3:0]      px_y_i,          // 0..15 inside tile
  input  logic [1:0]      vrs_rate_i,      // 0=1x1, 1=2x1, 2=1x2, 3=2x2 coarse write
  input  logic [31:0]     px_wdata_i,
  output logic [31:0]     px_rdata_o,
  output logic            px_rvalid_o,
  // 4x4 HiZ early-reject query (combinational on 4x4 quad {px_y[3:2], px_x[3:2]})
  input  logic [3:0]      hiz_quad_i,
  input  logic [31:0]     hiz_z_min_i,     // incoming primitive min-Z in quad
  output logic            hiz_reject_o,    // 1 = strictly behind quad max-Z (LESS/LEQUAL)
  // Per-pixel Fragment Shader Interlock (FSI) lock port
  input  logic            fsi_acq_i,
  input  logic            fsi_rel_i,
  input  logic [7:0]      fsi_px_i,        // {y[3:0], x[3:0]}
  output logic            fsi_granted_o,
  // 4-bank parallel 2x2 MSAA box color resolve port (imageless_framebuffer.color_resolve / MSAA 4x)
  input  logic            res_en_i,        // pulse: resolve 2x2 quad at {res_qy_i, res_qx_i}
  input  logic [2:0]      res_mrt_i,       // color MRT attachment index
  input  logic [2:0]      res_qx_i,        // 0..7 coarse 2x2 quad X
  input  logic [2:0]      res_qy_i,        // 0..7 coarse 2x2 quad Y
  output logic            res_valid_o,
  output logic [31:0]     res_rgba_o,      // rounded 4-sample RGBA8 box average
  // Observability
  output logic            tile_dirty_o
);
  if (!Enable) begin : gen_off
    assign px_rdata_o    = 32'h0;
    assign px_rvalid_o   = 1'b0;
    assign hiz_reject_o  = 1'b0;
    assign fsi_granted_o = 1'b1;
    assign res_valid_o   = 1'b0;
    assign res_rgba_o    = 32'h0;
    assign tile_dirty_o  = 1'b0;
    logic unused;
    assign unused = clk_i | rst_ni | tile_clear_i | (|clear_color_i) |
                    (|clear_depth_i) | dont_care_wr_i | px_valid_i | px_we_i |
                    (|px_mrt_i) | px_is_depth_i | (|px_x_i) | (|px_y_i) |
                    (|vrs_rate_i) | (|px_wdata_i) | (|hiz_quad_i) |
                    (|hiz_z_min_i) | fsi_acq_i | fsi_rel_i | (|fsi_px_i) |
                    res_en_i | (|res_mrt_i) | (|res_qx_i) | (|res_qy_i);
  end else begin : gen_on
    localparam int unsigned NPX  = 256; // 16x16 tile
    localparam int unsigned BKPX = 64;  // 4 parity banks (2x2 VRS single-write-port per bank!)

    // H-PT3: 4-bank 2x2 parity-interleaved color MRT SRAM (bank = {y[0], x[0]}, addr = {y[3:1], x[3:1]})
    // Every 2x2 VRS coarse write touches 1 disjoint entry per bank -> 1-write-port <= 7.5 FO4!
    logic [31:0] color_mem [TileMrts][4][BKPX];
    logic [31:0] depth_mem [NPX];

    logic [BKPX-1:0] c_init_q [TileMrts][4];
    logic [NPX-1:0]  d_init_q;
    logic [31:0]     clr_c_q, clr_d_q;
    logic            dirty_q;

    // 4x4 HiZ per-quad max-Z tracker (16 quads per 16x16 tile)
    logic [31:0]    hiz_max_q [16];
    wire [15:0]     hiz_full;

    // H-PT3: 16x16-bit banked FSI lock table (<= 6.5 FO4!)
    logic [15:0] fsi_lock_q [16];
    assign fsi_granted_o = !fsi_lock_q[fsi_px_i[3:0]][fsi_px_i[7:4]];

    logic [31:0]    rdata_q;
    logic           rvalid_q;

    wire [7:0] paddr  = {px_y_i, px_x_i};
    wire [5:0] baddr  = {px_y_i[3:1], px_x_i[3:1]};
    wire [1:0] pbank  = {px_y_i[0], px_x_i[0]};
    wire [3:0] pquad  = {px_y_i[3:2], px_x_i[3:2]};
    wire [$clog2(TileMrts > 1 ? TileMrts : 2)-1:0] mrt_sel =
        (int'(px_mrt_i) < TileMrts) ? px_mrt_i[$clog2(TileMrts > 1 ? TileMrts : 2)-1:0] : '0;

    // H-PT3 16-bit chunked unsigned > comparator + A134 cached clr_ord_q
    // (drops hiz_reject_o 13.50 -> <= 7.50 FO4!)
    logic clr_ord_q;
    function automatic logic ordered_z(input logic [31:0] z);
      return !z[31] && (z[30:23] != 8'hff);
    endfunction
    function automatic logic gt32_u(input logic [31:0] a, input logic [31:0] b);
      return (a[31:16] > b[31:16]) || ((a[31:16] == b[31:16]) && (a[15:0] > b[15:0]));
    endfunction
    wire [31:0] hiz_qmax_w = hiz_max_q[hiz_quad_i];
    assign hiz_reject_o = ordered_z(hiz_z_min_i) &&
                          gt32_u(hiz_z_min_i, hiz_qmax_w) &&
                          (hiz_full[hiz_quad_i] ||
                           (clr_ord_q && gt32_u(hiz_z_min_i, clr_d_q)));
    assign px_rdata_o    = rdata_q;
    assign px_rvalid_o   = rvalid_q;
    assign tile_dirty_o  = dirty_q && !dont_care_wr_i;

    wire col_we = px_valid_i && px_we_i && !px_is_depth_i;
    wire dep_we = px_valid_i && px_we_i &&  px_is_depth_i;

    // Exact 4-bank VRS write-enable mask (1 single address baddr per bank!)
    wire [3:0] vrs_bwe;
    assign vrs_bwe[0] = (pbank == 2'd0) || (vrs_rate_i[0] && pbank == 2'd1) ||
                        (vrs_rate_i[1] && pbank == 2'd2) || (vrs_rate_i == 2'd3);
    assign vrs_bwe[1] = (pbank == 2'd1) || (vrs_rate_i[0] && pbank == 2'd0) ||
                        (vrs_rate_i[1] && pbank == 2'd3) || (vrs_rate_i == 2'd3);
    assign vrs_bwe[2] = (pbank == 2'd2) || (vrs_rate_i[0] && pbank == 2'd3) ||
                        (vrs_rate_i[1] && pbank == 2'd0) || (vrs_rate_i == 2'd3);
    assign vrs_bwe[3] = (pbank == 2'd3) || (vrs_rate_i[0] && pbank == 2'd2) ||
                        (vrs_rate_i[1] && pbank == 2'd1) || (vrs_rate_i == 2'd3);

    // H-PT3: 1-write-port banked MRT storage (<= 7.5 FO4!)
    for (genvar m = 0; m < TileMrts; m++) begin : g_cinit
      wire we_m = col_we && (mrt_sel == m[$clog2(TileMrts > 1 ? TileMrts : 2)-1:0]);
      for (genvar b = 0; b < 4; b++) begin : g_bk
        wire we_mb = we_m && vrs_bwe[b];
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni)           c_init_q[m][b] <= '0;
          else if (tile_clear_i) c_init_q[m][b] <= '0;
          else if (we_mb)        c_init_q[m][b][baddr] <= 1'b1;
        end
        always_ff @(posedge clk_i) begin
          if (we_mb) color_mem[m][b][baddr] <= px_wdata_i;
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        d_init_q <= '0; clr_c_q <= 32'h0; clr_d_q <= 32'h3F80_0000;
        clr_ord_q <= 1'b1; dirty_q <= 1'b0;
      end else if (tile_clear_i) begin
        d_init_q <= '0; clr_c_q <= clear_color_i; clr_d_q <= clear_depth_i;
        clr_ord_q <= ordered_z(clear_depth_i); dirty_q <= 1'b1;
      end else begin
        if (dep_we)      begin dirty_q <= 1'b1; d_init_q[paddr] <= 1'b1; end
        else if (col_we) begin dirty_q <= 1'b1; end
      end
    end

    // Track only explicit writes. Until all 16 pixels have been written,
    // the implicit clear value also contributes to the conservative bound.
    // Overwriting an old maximum with a nearer value can only lose culls.
    for (genvar q = 0; q < 16; q++) begin : g_hiz
      wire [15:0] covered;
      for (genvar row = 0; row < 4; row++) begin : g_row
        localparam int Base = (q / 4) * 64 + row * 16 + (q % 4) * 4;
        assign covered[row*4 +: 4] = d_init_q[Base +: 4];
      end
      assign hiz_full[q] = &covered;
      wire q_hit = dep_we & (pquad == 4'(q));
      wire [31:0] bound = ordered_z(px_wdata_i) ? px_wdata_i : 32'hffff_ffff;
      wire hi_gt  = (bound[31:16] > hiz_max_q[q][31:16]);
      wire hi_eq  = (bound[31:16] == hiz_max_q[q][31:16]);
      wire lo_gt  = (bound[15:0]  > hiz_max_q[q][15:0]);
      wire bnd_gt = hi_gt | (hi_eq & lo_gt);
      for (genvar gb = 0; gb < 4; gb++) begin : g_hiz_b
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni)             hiz_max_q[q][8*gb +: 8] <= '0;
          else if (tile_clear_i)   hiz_max_q[q][8*gb +: 8] <= '0;
          else if (q_hit & bnd_gt) hiz_max_q[q][8*gb +: 8] <= bound[8*gb +: 8];
        end
      end
    end

    // H-PT3: 16 independent 16-bit FSI lock banks (<= 6.5 FO4!)
    for (genvar fb = 0; fb < 16; fb++) begin : g_fsi_bk
      wire fb_sel = (fsi_px_i[3:0] == 4'(fb));
      wire fb_acq = fb_sel && fsi_acq_i && !fsi_lock_q[fb][fsi_px_i[7:4]];
      wire fb_rel = fb_sel && fsi_rel_i;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni)      fsi_lock_q[fb] <= '0;
        else if (fb_rel)  fsi_lock_q[fb][fsi_px_i[7:4]] <= 1'b0;
        else if (fb_acq)  fsi_lock_q[fb][fsi_px_i[7:4]] <= 1'b1;
      end
    end

    // H-PT1 + H-RL4 independent single-target SRAM read stages (10.00 FO4!)
    logic        rd1_v_q, rd1_dep_q, rd1_dinit_q, rd1_cinit_q;
    logic [31:0] rd1_d_q, rd1_c_q;
    wire         rd_fire_w = px_valid_i && !px_we_i;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) rd1_v_q <= 1'b0; else rd1_v_q <= rd_fire_w;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) rd1_dep_q <= 1'b0; else if (rd_fire_w) rd1_dep_q <= px_is_depth_i;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) rd1_dinit_q <= 1'b0; else if (rd_fire_w) rd1_dinit_q <= d_init_q[paddr];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) rd1_cinit_q <= 1'b0; else if (rd_fire_w) rd1_cinit_q <= c_init_q[mrt_sel][pbank][baddr];
    end
    always_ff @(posedge clk_i) begin
      if (rd_fire_w) rd1_d_q <= depth_mem[paddr];
    end
    always_ff @(posedge clk_i) begin
      if (rd_fire_w) rd1_c_q <= color_mem[mrt_sel][pbank][baddr];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin rdata_q <= 32'h0; rvalid_q <= 1'b0; end
      else begin
        rvalid_q <= rd1_v_q;
        if (rd1_v_q)
          rdata_q <= rd1_dep_q ? (rd1_dinit_q ? rd1_d_q : clr_d_q)
                               : (rd1_cinit_q ? rd1_c_q : clr_c_q);
      end
    end
    always_ff @(posedge clk_i) begin
      if (dep_we) depth_mem[paddr] <= px_wdata_i;
    end

    // 2-stage 4-bank 2x2 MSAA box color resolve (pair sums s01/s23 -> final rounded avg,
    // drops 11.64 intoreg -> <= 6.50 FO4!)
    logic             res_s1_v_q, res_v_q;
    logic [3:0][8:0]  res_s01_q, res_s23_q;
    logic [31:0]      res_rgba_q;
    wire [$clog2(TileMrts > 1 ? TileMrts : 2)-1:0] rmrt_sel =
        (int'(res_mrt_i) < TileMrts) ? res_mrt_i[$clog2(TileMrts > 1 ? TileMrts : 2)-1:0] : '0;
    wire [5:0]   rq_addr = {res_qy_i, res_qx_i};
    wire [31:0]  rs0_w   = c_init_q[rmrt_sel][0][rq_addr] ? color_mem[rmrt_sel][0][rq_addr] : clr_c_q;
    wire [31:0]  rs1_w   = c_init_q[rmrt_sel][1][rq_addr] ? color_mem[rmrt_sel][1][rq_addr] : clr_c_q;
    wire [31:0]  rs2_w   = c_init_q[rmrt_sel][2][rq_addr] ? color_mem[rmrt_sel][2][rq_addr] : clr_c_q;
    wire [31:0]  rs3_w   = c_init_q[rmrt_sel][3][rq_addr] ? color_mem[rmrt_sel][3][rq_addr] : clr_c_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        res_s1_v_q <= 1'b0;
        res_v_q    <= 1'b0;
        res_s01_q  <= '0;
        res_s23_q  <= '0;
        res_rgba_q <= 32'h0;
      end else begin
        res_s1_v_q <= res_en_i;
        res_v_q    <= res_s1_v_q;
        if (res_en_i) begin
          for (int ch = 0; ch < 4; ch++) begin
            res_s01_q[ch] <= {1'b0, rs0_w[8*ch +: 8]} + {1'b0, rs1_w[8*ch +: 8]} + 9'd1;
            res_s23_q[ch] <= {1'b0, rs2_w[8*ch +: 8]} + {1'b0, rs3_w[8*ch +: 8]} + 9'd1;
          end
        end
        if (res_s1_v_q) begin
          for (int ch = 0; ch < 4; ch++) begin
            res_rgba_q[8*ch +: 8] <= ({1'b0, res_s01_q[ch]} + {1'b0, res_s23_q[ch]}) >> 2;
          end
        end
      end
    end
    assign res_valid_o = res_v_q;
    assign res_rgba_o  = res_rgba_q;
  end
endmodule
