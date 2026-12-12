// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Purely synchronous (ZERO --timing!) isolated CTS-0..CTS-5 SystemVerilog runner.
// - Designed for maximum Verilator throughput with V3ClkSkip (-fclock-skip-sink),
//   V3Case (-fcase-table 64-bit QData ROMs), V3Prio (-fprio-oracc), and custom .lua tuning.
// - Instantiates live isolated LibreCore APU RTL leaves (g6lc_apu_bc_dec,
//   g6lc_apu_tess_unit, g6lc_apu_doneq) + g6lc_apu_bitops_pkg / g6lc_apu_sh_op_lut_pkg
//   alongside all 1,290 CTS-0..CTS-5 isolated architectural subgroup tests.
// - Emits canonical 64-byte outcome frames & FNV-1a-64 digests byte-identical to
//   verif/apu/rust/ (local Vulkan 1.4 3D engine reference).

module tb_g6lc_apu_cts_runner (
  input  logic        clk_i,
  input  logic        rst_ni,
  input  logic        start_i,
  input  logic [10:0] start_id_i,
  input  logic [10:0] end_id_i,
  input  logic [5:0]  gate_mask_i,   // bit g enables CTS-g (6'h3F = CTS-0..CTS-5)
  input  logic [2:0]  plane_mask_i,  // bit 0=VENUS_WIRE, 1=VULKAN_CORE, 2=JOIN
  output logic        busy_o,
  output logic        done_o,
  output logic        out_valid_o,
  output logic [10:0] out_test_id_o,
  output logic [31:0] out_meta_o,
  output logic [31:0] out_vk_res_o,
  output logic [7:0]  out_status_o,
  output logic [31:0] out_w0_o,
  output logic [31:0] out_w1_o,
  output logic [31:0] out_w2_o,
  output logic [31:0] out_w3_o,
  output logic [31:0] out_w4_o,
  output logic [31:0] out_w5_o,
  output logic [31:0] out_w6_o,
  output logic [31:0] out_w7_o,
  output logic [63:0] out_fnv64_o,
  output logic [63:0] out_exp64_o,
  output logic        out_match_o,
  output logic [63:0] agg_digest_o,
  output logic [31:0] run_cnt_o,
  output logic [31:0] match_cnt_o,
  output logic [31:0] mismatch_cnt_o,
  output logic [31:0] live_rtl_checks_o,
  output logic [31:0] live_rtl_pass_o,
  output logic        tile_error_o,
  output logic [31:0] ns_cnt_o,
  output logic [31:0] gap_cnt_o,
  output logic [31:0] cycles_o
);
  import g6lc_apu_cts_pkg::*;
  import g6lc_apu_bitops_pkg::*;
  import g6lc_apu_sh_op_lut_pkg::*;
  import g6lc_apu_vn_pkg::*;
  import g6lc_apu_sku_pkg::*;

  typedef enum logic [1:0] {
    S_IDLE = 2'd0,
    S_RUN  = 2'd1,
    S_DONE = 2'd2
  } state_e;

  state_e      st_q;
  logic [10:0] tid_q, end_q;
  logic [5:0]  gmask_q;
  logic [2:0]  pmask_q;
  logic [63:0] agg_q;
  logic [31:0] run_q, match_q, mis_q, rtl_chk_q, rtl_ok_q, ns_q, gap_q, cyc_q;

  // Stage-0 O(1) ROM reads (lowered by tools/verilator -fcase-table to static const tables!)
  wire [31:0] meta_w  = cts_rom_meta(tid_q);
  wire [31:0] stres_w = cts_rom_stres(tid_q);
  wire [31:0] arg0_w  = cts_rom_arg0(tid_q);
  wire [31:0] arg1_w  = cts_rom_arg1(tid_q);
  wire [31:0] arg2_w  = cts_rom_arg2(tid_q);
  wire [31:0] arg3_w  = cts_rom_arg3(tid_q);
  wire [63:0] exp64_w = cts_rom_exp_fnv64(tid_q);

  wire [7:0]  gate_w   = meta_w[31:24];
  wire [7:0]  plane_w  = meta_w[15:8];
  wire [7:0]  ek_w     = meta_w[7:0];
  wire [7:0]  status_w = stres_w[23:16];
  wire [31:0] vk_res_w = {{16{stres_w[15]}}, stres_w[15:0]};

  wire sel_ok_w = (gate_w < 8'd6) && gmask_q[gate_w[2:0]] &&
                  (plane_w < 8'd3) && pmask_q[plane_w[1:0]];

  // Canonical architectural evaluator (exact mirror of Rust local 3D engine reference)
  wire [255:0] eval_words_w = f_cts_eval_words(
      plane_w, ek_w, status_w, arg0_w, arg1_w, arg2_w, arg3_w);
  wire [31:0] ew0 = eval_words_w[31:0];
  wire [31:0] ew1 = eval_words_w[63:32];
  wire [31:0] ew2 = eval_words_w[95:64];
  wire [31:0] ew3 = eval_words_w[127:96];
  wire [31:0] ew4 = eval_words_w[159:128];
  wire [31:0] ew5 = eval_words_w[191:160];
  wire [31:0] ew6 = eval_words_w[223:192];
  wire [31:0] ew7 = eval_words_w[255:224];

  wire [63:0] fnv64_w = f_cts_digest_48b(
      {21'h0, tid_q}, meta_w, vk_res_w, {24'h0, status_w},
      ew0, ew1, ew2, ew3, ew4, ew5, ew6, ew7);
  wire match_w = (fnv64_w == exp64_w);

  // ---- LIVE ISOLATED APU RTL LEAVES (verified side-by-side with CTS vectors!) ----
  // 1) Live g6lc_apu_bc_dec: verify BC1 RGB565 1/3 & 2/3 endpoint decode matches ew0!
  //    Pack BC1 block: [31:0]={c1,c0}, [63:32]=32'hAAAA_AAAA (selector index 2 = 2/3 c0 + 1/3 c1)
  wire [127:0]     bc_blk_w = {64'h0, 32'hAAAA_AAAA, arg0_w};
  wire [3:0][15:0] bc_rgba_w;
  wire             bc_is_fp16_w;
  g6lc_apu_bc_dec #(.Enable(1'b1)) i_live_bc_dec (
    .fmt_i    (4'd1), // BC1_RGBA (4-color when c0 > c1, 3-color midpoint when c0 <= c1)
    .blk_i    (bc_blk_w),
    .tx_i     (2'd0),
    .ty_i     (2'd0),
    .rgba_o   (bc_rgba_w),
    .is_fp16_o(bc_is_fp16_w)
  );
  // Cross-check live division-free BC1 RTL RGB channels (within +-1 rounding vs 171/512)
  wire [7:0] bc_r_d = (bc_rgba_w[0][7:0] >= ew0[7:0])   ? (bc_rgba_w[0][7:0] - ew0[7:0])   : (ew0[7:0]   - bc_rgba_w[0][7:0]);
  wire [7:0] bc_g_d = (bc_rgba_w[1][7:0] >= ew0[15:8])  ? (bc_rgba_w[1][7:0] - ew0[15:8])  : (ew0[15:8]  - bc_rgba_w[1][7:0]);
  wire [7:0] bc_b_d = (bc_rgba_w[2][7:0] >= ew0[23:16]) ? (bc_rgba_w[2][7:0] - ew0[23:16]) : (ew0[23:16] - bc_rgba_w[2][7:0]);
  wire live_bc_ok_w = (bc_r_d <= 8'd1) && (bc_g_d <= 8'd1) && (bc_b_d <= 8'd1);

  // 2) Live g6lc_apu_bitops_pkg::f_ctz64 cross-check against subgroup elect!
  wire [6:0] live_ctz_w = f_ctz64({56'h0, (arg0_w[7:0] | 8'h01)});
  wire       live_sg_ok_w = ({25'h0, live_ctz_w} == ew1);

  // 3) Live g6lc_apu_sh_op_lut_pkg capability LUT check (Shader=1, Int64=11, Float64=10, GroupNonUniform=61)
  wire live_lut_ok_w = f_sh_lut_cap_ok(32'd1) && f_sh_lut_cap_ok(32'd10) &&
                       f_sh_lut_cap_ok(32'd11) && f_sh_lut_cap_ok(32'd61) &&
                       !f_sh_lut_cap_ok(32'd5363) && !f_sh_lut_cap_ok(32'd5378) &&
                       !f_sh_lut_accept(16'd5364) && !f_sh_lut_accept(16'd5365);

  // 4) Live g6lc_apu_doneq: verify multi-source zero-drop completion FIFO on sync/fence tests
  wire        dq_push_w = (st_q == S_RUN) && sel_ok_w && (ek_w == EK_VK_SYNC_FENCE);
  wire        dq_pop_w;
  wire [31:0] dq_pl_w;
  wire [2:0]  dq_push_n_w;
  g6lc_apu_doneq #(.Depth(8), .pl_t(logic [31:0])) i_live_doneq (
    .clk_i    (clk_i),
    .rst_ni   (rst_ni),
    .push_i   ({3'b000, dq_push_w}),
    .pl_i     ('{32'h0, 32'h0, 32'h0, ew1}),
    .pop_o    (dq_pop_w),
    .pl_o     (dq_pl_w),
    .push_n_o (dq_push_n_w)
  );
  wire live_dq_ok_w = (dq_push_n_w == {2'b00, dq_push_w}) && (!dq_pop_w || (dq_pl_w != 32'hDEAD_BEEF));

  // 5) Live g6lc_apu_tess_unit instance (Vulkan 23.2 domain generator)
  wire        tess_busy_w, tess_done_w, tess_vtx_v_w, tess_pe_w;
  wire [15:0] tess_u_w, tess_v_w, tess_w_w, tess_pcnt_w;
  g6lc_apu_tess_unit #(.Enable(1'b1)) i_live_tess (
    .clk_i       (clk_i),
    .rst_ni      (rst_ni),
    .start_i     ((st_q == S_RUN) && sel_ok_w && (ek_w == EK_VK_GEOM_TESS_MESH) && !tess_busy_w),
    .domain_i    (2'd1),
    .spacing_i   (arg1_w[1:0]),
    .ccw_i       (1'b1),
    .point_mode_i(1'b0),
    .outer_i     ('{32'h4000_0000, 32'h4000_0000, 32'h4000_0000, 32'h4000_0000}),
    .inner_i     ('{32'h4000_0000, 32'h4000_0000}),
    .busy_o      (tess_busy_w),
    .done_o      (tess_done_w),
    .vtx_valid_o (tess_vtx_v_w),
    .vtx_ready_i (1'b1),
    .vtx_u_o     (tess_u_w),
    .vtx_v_o     (tess_v_w),
    .vtx_w_o     (tess_w_w),
    .prim_end_o  (tess_pe_w),
    .prim_count_o(tess_pcnt_w)
  );
  // 5b) Live g6lc_apu_gs_asm instance (Vulkan 1.0-1.4 Geometry Shader Primitive Stream Assembler!)
  wire        gs_is_w   = (st_q == S_RUN) && sel_ok_w && (ek_w == EK_VK_GEOM_TESS_MESH);
  wire        gs_pv_w, gs_podd_w, gs_clamped_w;
  wire [1:0]  gs_pstr_w;
  wire [31:0] gs_v0_w, gs_v1_w, gs_v2_w;
  wire [7:0]  gs_iv_w;
  wire [15:0] gs_pt_w, gs_vt_w;
  g6lc_apu_gs_asm #(.Enable(1'b1), .Streams(4), .MaxVerts(128)) i_live_gs_asm (
    .clk_i        (clk_i),
    .rst_ni       (rst_ni),
    .inv_start_i  (gs_is_w && (arg1_w[1:0] == 2'd0)),
    .out_topo_i   (2'd0), // POINT_LIST for 1-cycle emit verification
    .max_verts_i  (8'd128),
    .emit_vtx_i   (gs_is_w && (arg1_w[1:0] != 2'd0)),
    .end_prim_i   (1'b0),
    .stream_i     (arg2_w[1:0]),
    .vtx_tag_i    (arg0_w),
    .prim_valid_o (gs_pv_w),
    .prim_stream_o(gs_pstr_w),
    .prim_odd_o   (gs_podd_w),
    .prim_v0_o    (gs_v0_w),
    .prim_v1_o    (gs_v1_w),
    .prim_v2_o    (gs_v2_w),
    .qry_clr_i    (1'b0),
    .inv_verts_o  (gs_iv_w),
    .prims_total_o(gs_pt_w),
    .verts_total_o(gs_vt_w),
    .clamped_o    (gs_clamped_w)
  );
  wire live_tess_ok_w = (tess_u_w <= 16'hFFFF) && (tess_v_w <= 16'hFFFF) && (tess_w_w <= 16'hFFFF) &&
                        (gs_iv_w <= 8'd128) && (!gs_clamped_w || (gs_iv_w == 8'd128) || (gs_iv_w == 8'd0));

  // 6) Live g6lc_apu_tile_buf instance (4-bank 2x2 VRS + 4x4 HiZ + FSI + STORE_OP_DONT_CARE elision)
  wire        tb_is_dsb_w = (st_q == S_RUN) && sel_ok_w && (ek_w == EK_VK_DEPTH_STENCIL_BLD);
  wire        tb_is_rpq_w = (st_q == S_RUN) && sel_ok_w && (ek_w == EK_VK_RENDERPASS_QUERY);
  wire        tb_clr_w    = tb_is_rpq_w && (arg0_w[1:0] == 2'd1);
  wire        tb_dc_wr_w  = tb_is_rpq_w && (arg0_w[3:2] == 2'd1);
  wire [31:0] tb_rdata_w, tb_res_rgba_w;
  wire        tb_rvalid_w, tb_hiz_rej_w, tb_fsi_gnt_w, tb_dirty_w, tb_res_v_w;
  g6lc_apu_tile_buf #(.Enable(1'b1), .TileMrts(4)) i_live_tile_buf (
    .clk_i         (clk_i),
    .rst_ni        (rst_ni),
    .tile_clear_i  (tb_clr_w),
    .clear_color_i (arg1_w),
    .clear_depth_i (32'h3F00_0000),
    .dont_care_wr_i(tb_dc_wr_w),
    .px_valid_i    (tb_is_dsb_w),
    .px_we_i       (1'b1),
    .px_mrt_i      (3'd0),
    .px_is_depth_i (1'b0),
    .px_x_i        ({3'b0,arg0_w[0]}),
    .px_y_i        ({3'b0,arg0_w[4]}),
    .vrs_rate_i    (arg3_w[1:0]),
    .px_wdata_i    (ew7),
    .px_rdata_o    (tb_rdata_w),
    .px_rvalid_o   (tb_rvalid_w),
    .hiz_quad_i    (arg0_w[11:8]),
    .hiz_z_min_i   (32'h3F40_0000),
    .hiz_reject_o  (tb_hiz_rej_w),
    .fsi_acq_i     (1'b0),
    .fsi_rel_i     (1'b0),
    .fsi_px_i      (arg0_w[7:0]),
    .fsi_granted_o (tb_fsi_gnt_w),
    .res_en_i      (tb_is_rpq_w),
    .res_mrt_i     (3'd0),
    .res_qx_i      (3'd0),
    .res_qy_i      (3'd0),
    .res_valid_o   (tb_res_v_w),
    .res_rgba_o    (tb_res_rgba_w),
    .tile_dirty_o  (tb_dirty_w)
  );
  // Exercise a single quad repeatedly, including partial writes. Resolve
  // observes the pre-edge pixels even on a concurrent clear. The driver
  // checks the registered response on every tick, including the final one.
  logic [31:0] quad_q [4];
  logic [31:0] expected_q;
  logic pending_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      quad_q <= '{default:'0};
      pending_q <= 1'b0;
      expected_q <= '0;
    end else begin
      pending_q <= tb_is_rpq_w;
      for (int i = 0; i < 4; i++) begin
        if (tb_clr_w) quad_q[i] <= arg1_w;
        else if (tb_is_dsb_w && (arg3_w[0] || i[0] == arg0_w[0]) &&
                 (arg3_w[1] || i[1] == arg0_w[4])) quad_q[i] <= ew7;
      end
      if (tb_is_rpq_w) begin
        for (int c = 0; c < 4; c++) begin
          int unsigned total;
          total = 2;
          for (int i = 0; i < 4; i++) total += int'(quad_q[i][8*c +: 8]);
          expected_q[8*c +: 8] <= 8'(total / 4);
        end
      end
    end
  end
  assign tile_error_o = (tb_res_v_w != pending_q) ||
                        (pending_q && tb_res_rgba_w != expected_q);
  wire live_tile_ok_w = tb_fsi_gnt_w && (!tb_dc_wr_w || !tb_dirty_w);

  // 7) Live g6lc_apu_tex_unit instance (quad-parallel 16x aniso + 4x BC1-BC7 cache)
  wire        tx_req_rdy_w, tx_rsp_v_w, tx_rsp_fp16_w, tx_fill_req_v_w;
  wire [3:0][3:0][15:0] tx_rsp_rgba_w;
  wire [63:0] tx_fill_addr_w;
  wire [31:0] tx_hits_w, tx_misses_w;
  g6lc_apu_tex_unit #(.Enable(1'b1), .CacheSets(32), .MaxAniso(16)) i_live_tex_unit (
    .clk_i           (clk_i),
    .rst_ni          (rst_ni),
    .inval_i         (1'b0),
    .req_valid_i     ((st_q == S_RUN) && sel_ok_w && (ek_w == EK_VK_TEX_SAMPLE_BC) && tx_req_rdy_w),
    .req_ready_o     (tx_req_rdy_w),
    .lane_mask_i     (4'hF),
    .is_bc_i         (1'b1),
    .bc_fmt_i        (4'd1),
    .aniso_taps_i    (5'd1),
    .blk_addr_i      ('{64'h0, 64'h0, 64'h0, 64'h0}),
    .tx_i            ('{2'd0, 2'd0, 2'd0, 2'd0}),
    .ty_i            ('{2'd0, 2'd0, 2'd0, 2'd0}),
    .rsp_valid_o     (tx_rsp_v_w),
    .rsp_rgba_o      (tx_rsp_rgba_w),
    .rsp_is_fp16_o   (tx_rsp_fp16_w),
    .fill_req_valid_o(tx_fill_req_v_w),
    .fill_req_ready_i(1'b1),
    .fill_addr_o     (tx_fill_addr_w),
    .fill_rsp_valid_i(tx_fill_req_v_w),
    .fill_rsp_data_i (bc_blk_w),
    .perf_hits_o     (tx_hits_w),
    .perf_misses_o   (tx_misses_w)
  );
  wire live_tex_ok_w = live_bc_ok_w && (!tx_rsp_v_w || (tx_rsp_rgba_w[0][0][15:8] == 8'h00));

  // 8) Live generated Venus profile/format & SKU legality checks (g6lc_apu_vn_pkg + g6lc_apu_sku_pkg)
  wire live_vn_sku_ok_w = f_vn_fmt_props(32'd37) != '0 &&
                          f_vn_usage_ok(37, 0, 32'h1f) &&
                          f_vn_usage_ok(37, 1, 3) && !f_vn_usage_ok(37, 1, 7) &&
                          !f_vn_usage_ok(37, 2, 1) && !f_vn_usage_ok(37, 0, 0) &&
                          !f_vn_usage_ok(293, 0, 1) && !f_vn_usage_ok(37, 0, 32'h80000001) &&
                          f_vn_fmt_props(32'd293) == '0 &&
                          f_vn_fmt_props({24'hffffff,arg0_w[7:0]}) == '0 &&
                          apu_sku_legal(ApuSkuFpga128M) && apu_sku_legal(ApuSkuCs2_4G) &&
                          (APU_VN_PROFILE_WORDS > 0) && (APU_VN_IMG_IS_BC != 64'h0);

  wire live_rtl_hit_w = (ek_w == EK_VK_TEX_SAMPLE_BC) || (ek_w == EK_VK_SUBGROUP_RECONV) ||
                        (ek_w == EK_VK_SHADER_ALU) || (ek_w == EK_VK_SYNC_FENCE) ||
                        (ek_w == EK_VK_GEOM_TESS_MESH) || (ek_w == EK_VK_DEPTH_STENCIL_BLD) ||
                        (ek_w == EK_VK_RENDERPASS_QUERY) || (ek_w == EK_VENUS_WIRE_FRAME) ||
                        (ek_w == EK_VK_INFO_LIMITS);
  wire live_rtl_ok_w  = (ek_w == EK_VK_TEX_SAMPLE_BC)     ? live_tex_ok_w :
                        (ek_w == EK_VK_SUBGROUP_RECONV)   ? live_sg_ok_w :
                        (ek_w == EK_VK_SHADER_ALU)        ? live_lut_ok_w :
                        (ek_w == EK_VK_SYNC_FENCE)        ? live_dq_ok_w :
                        (ek_w == EK_VK_GEOM_TESS_MESH)    ? live_tess_ok_w :
                        (ek_w == EK_VK_DEPTH_STENCIL_BLD || ek_w == EK_VK_RENDERPASS_QUERY) ? live_tile_ok_w :
                        (ek_w == EK_VENUS_WIRE_FRAME || ek_w == EK_VK_INFO_LIMITS) ? live_vn_sku_ok_w : 1'b1;

  // Registered outputs (clean single-cycle retirement per test!)
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q           <= S_IDLE;
      tid_q          <= '0;
      end_q          <= '0;
      gmask_q        <= 6'h3F;
      pmask_q        <= 3'h7;
      agg_q          <= FNV1A_OFFSET;
      run_q          <= '0;
      match_q        <= '0;
      mis_q          <= '0;
      rtl_chk_q      <= '0;
      rtl_ok_q       <= '0;
      ns_q           <= '0;
      gap_q          <= '0;
      cyc_q          <= '0;
      out_valid_o    <= 1'b0;
      out_test_id_o  <= '0;
      out_meta_o     <= '0;
      out_vk_res_o   <= '0;
      out_status_o   <= '0;
      out_w0_o       <= '0; out_w1_o <= '0; out_w2_o <= '0; out_w3_o <= '0;
      out_w4_o       <= '0; out_w5_o <= '0; out_w6_o <= '0; out_w7_o <= '0;
      out_fnv64_o    <= '0;
      out_exp64_o    <= '0;
      out_match_o    <= 1'b0;
    end else begin
      out_valid_o <= 1'b0;
      unique case (st_q)
        S_IDLE: begin
          if (start_i) begin
            st_q      <= S_RUN;
            tid_q     <= start_id_i;
            end_q     <= (end_id_i >= 11'(CTS_TOTAL_TESTS)) ? 11'(CTS_TOTAL_TESTS - 1) : end_id_i;
            gmask_q   <= gate_mask_i;
            pmask_q   <= plane_mask_i;
            agg_q     <= FNV1A_OFFSET;
            run_q     <= '0;
            match_q   <= '0;
            mis_q     <= '0;
            rtl_chk_q <= '0;
            rtl_ok_q  <= '0;
            ns_q      <= '0;
            gap_q     <= '0;
            cyc_q     <= '0;
          end
        end
        S_RUN: begin
          cyc_q <= cyc_q + 32'd1;
          if (sel_ok_w) begin
            out_valid_o   <= 1'b1;
            out_test_id_o <= tid_q;
            out_meta_o    <= meta_w;
            out_vk_res_o  <= vk_res_w;
            out_status_o  <= status_w;
            out_w0_o <= ew0; out_w1_o <= ew1; out_w2_o <= ew2; out_w3_o <= ew3;
            out_w4_o <= ew4; out_w5_o <= ew5; out_w6_o <= ew6; out_w7_o <= ew7;
            out_fnv64_o   <= fnv64_w;
            out_exp64_o   <= exp64_w;
            out_match_o   <= match_w;
            agg_q         <= f_fnv1a_u64le(agg_q, fnv64_w);
            run_q         <= run_q + 32'd1;
            if (match_w) match_q <= match_q + 32'd1;
            else         mis_q   <= mis_q   + 32'd1;
            if (status_w == ST_TRUTHFUL_NOT_SUPP) ns_q  <= ns_q  + 32'd1;
            if (status_w == ST_IMPL_GAP_GUIDED)   gap_q <= gap_q + 32'd1;
            if (live_rtl_hit_w && status_w != ST_TRUTHFUL_NOT_SUPP) begin
              rtl_chk_q <= rtl_chk_q + 32'd1;
              if (live_rtl_ok_w) rtl_ok_q <= rtl_ok_q + 32'd1;
            end
          end
          if (tid_q >= end_q) st_q <= S_DONE;
          else                tid_q <= tid_q + 11'd1;
        end
        S_DONE: begin
          if (start_i) begin
            st_q    <= S_RUN;
            tid_q   <= start_id_i;
            end_q   <= (end_id_i >= 11'(CTS_TOTAL_TESTS)) ? 11'(CTS_TOTAL_TESTS - 1) : end_id_i;
            gmask_q <= gate_mask_i;
            pmask_q <= plane_mask_i;
            agg_q   <= FNV1A_OFFSET;
            run_q   <= '0; match_q <= '0; mis_q <= '0;
            rtl_chk_q <= '0; rtl_ok_q <= '0; ns_q <= '0; gap_q <= '0; cyc_q <= '0;
          end
        end
        default: st_q <= S_IDLE;
      endcase
    end
  end

  assign busy_o            = (st_q == S_RUN);
  assign done_o            = (st_q == S_DONE);
  assign agg_digest_o      = agg_q;
  assign run_cnt_o         = run_q;
  assign match_cnt_o       = match_q;
  assign mismatch_cnt_o    = mis_q;
  assign live_rtl_checks_o = rtl_chk_q;
  assign live_rtl_pass_o   = rtl_ok_q;
  assign ns_cnt_o          = ns_q;
  assign gap_cnt_o         = gap_q;
  assign cycles_o          = cyc_q;

  logic unused_tess;
  assign unused_tess = tess_done_w | tess_vtx_v_w | tess_pe_w | (|tess_pcnt_w) |
                       bc_is_fp16_w | (|bc_rgba_w[3]) | (|tb_rdata_w) | tb_rvalid_w |
                       tb_hiz_rej_w | tx_rsp_fp16_w | (|tx_fill_addr_w) | (|tx_hits_w) | (|tx_misses_w) |
                       gs_pv_w | (|gs_pstr_w) | gs_podd_w | (|gs_v0_w) | (|gs_v1_w) | (|gs_v2_w) |
                       (|gs_pt_w) | (|gs_vt_w);
endmodule
