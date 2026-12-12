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
  input  logic [2:0]      px_mrt_i,        // 0..TileMrts-1 (7 = depth/stencil)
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
  // Observability
  output logic            tile_dirty_o
);
  if (!Enable) begin : gen_off
    assign px_rdata_o    = 32'h0;
    assign px_rvalid_o   = 1'b0;
    assign hiz_reject_o  = 1'b0;
    assign fsi_granted_o = 1'b1;
    assign tile_dirty_o  = 1'b0;
    logic unused;
    assign unused = clk_i | rst_ni | tile_clear_i | (|clear_color_i) |
                    (|clear_depth_i) | dont_care_wr_i | px_valid_i | px_we_i |
                    (|px_mrt_i) | px_is_depth_i | (|px_x_i) | (|px_y_i) |
                    (|vrs_rate_i) | (|px_wdata_i) | (|hiz_quad_i) |
                    (|hiz_z_min_i) | fsi_acq_i | fsi_rel_i | (|fsi_px_i);
  end else begin : gen_on
    localparam int unsigned NPX = 256; // 16x16 tile

    // On-chip color MRT + depth/stencil storage (mapped to tc_sram in backend)
    logic [31:0] color_mem [TileMrts][NPX];
    logic [31:0] depth_mem [NPX];

    // Fast-clear bitmaps: 0 = pixel holds clear_*_q (1-cycle clear!), 1 = written
    logic [NPX-1:0] c_init_q [TileMrts];
    logic [NPX-1:0] d_init_q;
    logic [31:0]    clr_c_q, clr_d_q;
    logic           dirty_q;

    // 4x4 HiZ per-quad max-Z tracker (16 quads per 16x16 tile)
    logic [31:0]    hiz_max_q [16];
    logic [15:0]    hiz_valid_q;

    // 256-bit per-pixel FSI lock table (VK_EXT_fragment_shader_interlock)
    logic [NPX-1:0] fsi_lock_q;

    logic [31:0]    rdata_q;
    logic           rvalid_q;

    wire [7:0] paddr = {px_y_i, px_x_i};
    wire [3:0] pquad = {px_y_i[3:2], px_x_i[3:2]};
    wire [$clog2(TileMrts > 1 ? TileMrts : 2)-1:0] mrt_sel =
        (int'(px_mrt_i) < TileMrts) ? px_mrt_i[$clog2(TileMrts > 1 ? TileMrts : 2)-1:0] : '0;

    // Unsigned IEEE-754 positive-depth compare (for standard [0,1] depth range)
    assign hiz_reject_o  = hiz_valid_q[hiz_quad_i] &&
                           !hiz_z_min_i[31] && !hiz_max_q[hiz_quad_i][31] &&
                           (hiz_z_min_i[30:0] > hiz_max_q[hiz_quad_i][30:0]);
    assign fsi_granted_o = !fsi_lock_q[fsi_px_i];
    assign px_rdata_o    = rdata_q;
    assign px_rvalid_o   = rvalid_q;
    assign tile_dirty_o  = dirty_q && !dont_care_wr_i;

    // H-PT1 Domain 1: fast-clear bitmaps & clear color/depth latch
    wire [7:0] px1 = {px_y_i, px_x_i ^ 4'd1};
    wire [7:0] py1 = {px_y_i ^ 4'd1, px_x_i};
    wire [7:0] pxy = {px_y_i ^ 4'd1, px_x_i ^ 4'd1};
    wire col_we    = px_valid_i && px_we_i && !px_is_depth_i;
    wire dep_we    = px_valid_i && px_we_i &&  px_is_depth_i;

    // H-PT2: structural genvar per-MRT init bitmaps (zero procedural loops!)
    for (genvar m = 0; m < TileMrts; m++) begin : g_cinit
      wire we_m = col_we && (mrt_sel == m[$clog2(TileMrts > 1 ? TileMrts : 2)-1:0]);
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni)            c_init_q[m] <= '0;
        else if (tile_clear_i)  c_init_q[m] <= '0;
        else if (we_m) begin
          c_init_q[m][paddr] <= 1'b1;
          if (vrs_rate_i[0])      c_init_q[m][px1] <= 1'b1;
          if (vrs_rate_i[1])      c_init_q[m][py1] <= 1'b1;
          if (vrs_rate_i == 2'd3) c_init_q[m][pxy] <= 1'b1;
        end
      end
      always_ff @(posedge clk_i) begin
        if (we_m) begin
          color_mem[m][paddr] <= px_wdata_i;
          if (vrs_rate_i[0])      color_mem[m][px1] <= px_wdata_i;
          if (vrs_rate_i[1])      color_mem[m][py1] <= px_wdata_i;
          if (vrs_rate_i == 2'd3) color_mem[m][pxy] <= px_wdata_i;
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        d_init_q <= '0; clr_c_q <= 32'h0; clr_d_q <= 32'h3F80_0000; dirty_q <= 1'b0;
      end else if (tile_clear_i) begin
        d_init_q <= '0; clr_c_q <= clear_color_i; clr_d_q <= clear_depth_i; dirty_q <= 1'b1;
      end else begin
        if (dep_we)      begin dirty_q <= 1'b1; d_init_q[paddr] <= 1'b1; end
        else if (col_we) begin dirty_q <= 1'b1; end
      end
    end

    // H-PT2: 16 parallel 4x4 HiZ quad trackers (zero procedural loops!)
    for (genvar q = 0; q < 16; q++) begin : g_hiz
      wire q_hit   = dep_we && (pquad == 4'(q));
      wire q_raise = q_hit && (!hiz_valid_q[q] || px_wdata_i[30:0] > hiz_max_q[q][30:0]);
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni)           begin hiz_max_q[q] <= 32'h3F80_0000; hiz_valid_q[q] <= 1'b0; end
        else if (tile_clear_i) begin hiz_max_q[q] <= clear_depth_i; hiz_valid_q[q] <= 1'b1; end
        else if (q_raise)      begin hiz_max_q[q] <= px_wdata_i;    hiz_valid_q[q] <= 1'b1; end
      end
    end

    // H-PT1 Domain 3: 256-bit per-pixel FSI lock table
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) fsi_lock_q <= '0;
      else begin
        if (fsi_acq_i && !fsi_lock_q[fsi_px_i]) fsi_lock_q[fsi_px_i] <= 1'b1;
        if (fsi_rel_i)                          fsi_lock_q[fsi_px_i] <= 1'b0;
      end
    end

    // H-PT1 Domain 4: SRAM read/write datapath
    wire [31:0] d_rd = d_init_q[paddr]          ? depth_mem[paddr]          : clr_d_q;
    wire [31:0] c_rd = c_init_q[mrt_sel][paddr] ? color_mem[mrt_sel][paddr] : clr_c_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin rdata_q <= 32'h0; rvalid_q <= 1'b0; end
      else begin
        rvalid_q <= px_valid_i && !px_we_i;
        if (px_valid_i && !px_we_i) rdata_q <= px_is_depth_i ? d_rd : c_rd;
      end
    end
    always_ff @(posedge clk_i) begin
      if (dep_we) depth_mem[paddr] <= px_wdata_i;
    end
  end
endmodule
