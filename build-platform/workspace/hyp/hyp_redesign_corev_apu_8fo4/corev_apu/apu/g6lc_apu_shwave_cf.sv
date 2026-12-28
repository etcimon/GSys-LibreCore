// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Pipelined SPIR-V Structured Control-Flow & Reconvergence Engine (g6lc_apu_shwave_cf).
// Extracted from g6lc_apu_shwave via H-PT1/H-RL4: splits the monolithic 260-FO4
// branch/switch + loop-parking + divergence-push + stack-unwind cone into
// calibrated 1-cycle pipeline stages (CF_IDLE -> CF_PARK -> CF_BREX -> CF_UNW -> CF_DONE)
// with registered outputs (0-FO4 blk_id_o handoff to g6lc_apu_shmod).

module g6lc_apu_shwave_cf #(
  parameter int unsigned LAN = 8,
  parameter int unsigned CFD = 8
) (
  input  logic             clk_i,
  input  logic             rst_ni,
  input  logic             start_i,
  input  logic [15:0]      opc_i,
  input  logic [15:0]      wc_i,
  input  logic [31:0]      ops_i   [32],
  input  logic [31:0]      va0_i   [LAN],
  input  logic [LAN-1:0]   act_i,
  input  logic [9:0]       ctgt_i  [LAN],
  input  logic [3:0]       cf_n_i,
  input  logic [1:0]       cf_k_i  [CFD],
  input  logic [9:0]       cf_m_i  [CFD],
  input  logic [9:0]       cf_c_i  [CFD],
  input  logic [LAN-1:0]   cf_r_i  [CFD],
  input  logic [LAN-1:0]   cf_p_i  [CFD],
  input  logic [LAN-1:0]   cf_x_i  [CFD],
  input  logic             wsel_i,
  input  logic [9:0]       wselm_i,
  input  logic             csp_nz_i,
  input  logic [3:0]       cf_floor_i,
  output logic             done_o,
  output logic [9:0]       ctg_o   [LAN],
  output logic [LAN-1:0]   nact_o,
  output logic [3:0]       nn_o,
  output logic [1:0]       nk_o    [CFD],
  output logic [9:0]       nm_o    [CFD],
  output logic [9:0]       nc_o    [CFD],
  output logic [LAN-1:0]   nr_o    [CFD],
  output logic [LAN-1:0]   np_o    [CFD],
  output logic [LAN-1:0]   nx_o    [CFD],
  output logic [9:0]       jmp_o,
  output logic             jok_o,
  output logic             adv_o,
  output logic             fin_o,
  output logic             flt_o,
  output logic             ret_o
);
  typedef enum logic [2:0] {
    CF_IDLE,
    CF_DEC,
    CF_PARK,
    CF_BREX,
    CF_UNW,
    CF_DONE
  } cf_st_e;

  cf_st_e         st_q;
  logic [15:0]    opc_q, wc_q;
  logic [9:0]     ops0_q, ops1_q;
  logic [9:0]     ctg_q   [LAN];
  logic [9:0]     br_ctg_q [LAN];
  logic [LAN-1:0] nact_q, stay_q;
  logic           same_q, stay_nz_q, lm_hit_q;
  logic           dec_is_lm_q, dec_is_lbl_q, dec_is_kill_q;
  logic [CFD-1:0] lm_oh_q, lm_p0_oh_q, lm_p1_oh_q, brex_p0_oh_q, brex_p1_oh_q;
  logic [9:0]     tg0_q;
  logic [3:0]     nn_q, floor_q;
  logic [1:0]     nk_q    [CFD];
  logic [9:0]     nm_q    [CFD];
  logic [9:0]     nc_q    [CFD];
  logic [LAN-1:0] nr_q    [CFD];
  logic [LAN-1:0] np_q    [CFD];
  logic [LAN-1:0] nx_q    [CFD];
  logic           wsel_q, csp_nz_q;
  logic [9:0]     wselm_q;
  logic [9:0]     jmp_q;
  logic           jok_q, adv_q, fin_q, flt_q, ret_q;

  assign done_o = (st_q == CF_DONE);
  assign ctg_o  = ctg_q;
  assign nact_o = nact_q;
  assign nn_o   = nn_q;
  assign nk_o   = nk_q;
  assign nm_o   = nm_q;
  assign nc_o   = nc_q;
  assign nr_o   = nr_q;
  assign np_o   = np_q;
  assign nx_o   = nx_q;
  assign jmp_o  = jmp_q;
  assign jok_o  = jok_q;
  assign adv_o  = adv_q;
  assign fin_o  = fin_q;
  assign flt_o  = flt_q;
  assign ret_o  = ret_q;

  // ---- Stage 0 comb: Parallel 14-way switch decode via binary-tree f_msb64 (0 serial loop!) ----
  wire [15:0] sw_pairs_w = (wc_i > 16'd3) ? ((wc_i - 16'd3) >> 1) : 16'd0;
  logic [9:0] br_ctg_w [LAN];
  for (genvar l = 0; l < LAN; l++) begin : g_br_ctg
    wire [13:0] sw_hit;
    for (genvar k = 0; k < 14; k++) begin : g_sw
      assign sw_hit[k] = (16'(k) < sw_pairs_w) && (va0_i[l] == ops_i[2 + 2*k]);
    end
    wire [5:0] sw_hi = g6lc_apu_bitops_pkg::f_msb64({50'h0, sw_hit});
    wire [9:0] sw_tg = (|sw_hit) ? ops_i[3 + {sw_hi[3:0], 1'b0}][9:0] : ops_i[1][9:0];
    assign br_ctg_w[l] = (opc_i == 16'd249) ? ops_i[0][9:0]
                       : (opc_i == 16'd250) ? ((|va0_i[l]) ? ops_i[1][9:0] : ops_i[2][9:0])
                       : sw_tg;
  end

  // Pre-evaluate OpLoopMerge match in CF_IDLE on cf_*_i so CF_DEC reads 1b lm_hit_q (<13 FO4!)
  wire [CFD-1:0] lm_in_hv, lm_in_oh_w;
  for (genvar e = 0; e < CFD; e++) begin : g_lm_in
    assign lm_in_hv[e] = (4'(e) < cf_n_i) && (cf_k_i[e] == 2'd1) &&
                         (cf_m_i[e] == ops_i[0][9:0]) && (cf_c_i[e] == ops_i[1][9:0]);
    if (e == CFD - 1) assign lm_in_oh_w[e] = lm_in_hv[e];
    else              assign lm_in_oh_w[e] = lm_in_hv[e] & ~(|lm_in_hv[CFD-1:e+1]);
  end
  wire lm_in_hit_w = |lm_in_hv;
  wire [CFD-1:0] lm_in_push_oh_w;
  for (genvar e = 0; e < CFD; e++) begin : g_lm_poh
    assign lm_in_push_oh_w[e] = !lm_in_hit_w && (cf_n_i < 4'(CFD)) && (cf_n_i[2:0] == 3'(e));
  end

  // ---- Stage 0b comb (CF_DEC): Parallel genvar OpLabel on registered state! ----
  wire [CFD-1:0] lbl_hv, lbl_oh_w;
  for (genvar e = 0; e < CFD; e++) begin : g_lbl_hit
    wire live_e = (4'(e) < nn_q);
    assign lbl_hv[e] = live_e &&
        ((nk_q[e] == 2'd0 && nm_q[e] == ops0_q) ||
         (nk_q[e] == 2'd1 && (nm_q[e] == ops0_q || nc_q[e] == ops0_q)));
    if (e == CFD - 1) begin : g_top
      assign lbl_oh_w[e] = lbl_hv[e];
    end else begin : g_mid
      assign lbl_oh_w[e] = lbl_hv[e] & ~(|lbl_hv[CFD-1:e+1]);
    end
  end
  wire            lbl_hit_w = |lbl_hv;
  wire            lm_hit_w  = lm_hit_q;
  wire [CFD-1:0]  lm_oh_w   = lm_oh_q;

  // Compact 3-level 8-bit CTZ & MSB (H-PT6: <= 4 FO4, avoids 64-bit tree overhead!)
  function automatic logic [2:0] f_ctz8(input logic [7:0] m);
    logic [3:0] n4;
    logic [1:0] n2;
    logic [2:0] r;
    r[2] = ~(|m[3:0]);
    n4   = r[2] ? m[7:4] : m[3:0];
    r[1] = ~(|n4[1:0]);
    n2   = r[1] ? n4[3:2] : n4[1:0];
    r[0] = ~n2[0];
    return r;
  endfunction

  function automatic logic [2:0] f_msb8(input logic [7:0] m);
    logic [3:0] n4;
    logic [1:0] n2;
    logic [2:0] r;
    r[2] = |m[7:4];
    n4   = r[2] ? m[7:4] : m[3:0];
    r[1] = |n4[3:2];
    n2   = r[1] ? n4[3:2] : n4[1:0];
    r[0] = n2[1];
    return r;
  endfunction

  // Parallel binary-tree group pick (0 serial loop!)
  function automatic void f_pick_group(
      input  logic [LAN-1:0] mask,
      input  logic [9:0]     tg [LAN],
      output logic [LAN-1:0] grp,
      output logic [9:0]     t0);
    logic [2:0] lo;
    lo  = f_ctz8(8'(mask));
    t0  = (|mask) ? tg[lo] : 10'h0;
    grp = '0;
    for (int l = 0; l < LAN; l++)
      if (mask[l] && tg[l] == t0) grp[l] = 1'b1;
  endfunction

  // Stage 0 pick: per-entry group pick in parallel, gathered via balanced 3-level OR tree (A98)
  logic [LAN-1:0] lbl_grp_e [CFD];
  logic [9:0]     lbl_t0_e  [CFD];
  wire  [LAN-1:0] lbl_gm [8], lbl_pm [8], lbl_xm [8];
  wire  [9:0]     lbl_tm [8], lbl_cm [8];
  wire  [1:0]     lbl_km [8];
  for (genvar e = 0; e < 8; e++) begin : g_lbl_pk
    if (e < CFD) begin : g_on
      always_comb f_pick_group(np_q[e], ctg_q, lbl_grp_e[e], lbl_t0_e[e]);
      assign lbl_gm[e] = {LAN{lbl_oh_w[e]}} & lbl_grp_e[e];
      assign lbl_tm[e] = {10{lbl_oh_w[e]}}  & lbl_t0_e[e];
      assign lbl_pm[e] = {LAN{lbl_oh_w[e]}} & np_q[e];
      assign lbl_xm[e] = {LAN{lbl_oh_w[e]}} & nx_q[e];
      assign lbl_cm[e] = {10{lbl_oh_w[e]}}  & nc_q[e];
      assign lbl_km[e] = {2{lbl_oh_w[e]}}   & nk_q[e];
    end else begin : g_zero
      assign lbl_gm[e] = '0; assign lbl_tm[e] = '0; assign lbl_pm[e] = '0;
      assign lbl_xm[e] = '0; assign lbl_cm[e] = '0; assign lbl_km[e] = '0;
    end
  end
  wire [LAN-1:0] lbl_pk_grp_w = ((lbl_gm[0] | lbl_gm[1]) | (lbl_gm[2] | lbl_gm[3])) | ((lbl_gm[4] | lbl_gm[5]) | (lbl_gm[6] | lbl_gm[7]));
  wire [9:0]     lbl_pk_t0_w  = ((lbl_tm[0] | lbl_tm[1]) | (lbl_tm[2] | lbl_tm[3])) | ((lbl_tm[4] | lbl_tm[5]) | (lbl_tm[6] | lbl_tm[7]));
  wire [LAN-1:0] lbl_p_sel_w  = ((lbl_pm[0] | lbl_pm[1]) | (lbl_pm[2] | lbl_pm[3])) | ((lbl_pm[4] | lbl_pm[5]) | (lbl_pm[6] | lbl_pm[7]));
  wire [LAN-1:0] lbl_x_sel_w  = ((lbl_xm[0] | lbl_xm[1]) | (lbl_xm[2] | lbl_xm[3])) | ((lbl_xm[4] | lbl_xm[5]) | (lbl_xm[6] | lbl_xm[7]));
  wire [9:0]     lbl_c_sel_w  = ((lbl_cm[0] | lbl_cm[1]) | (lbl_cm[2] | lbl_cm[3])) | ((lbl_cm[4] | lbl_cm[5]) | (lbl_cm[6] | lbl_cm[7]));
  wire [1:0]     lbl_k_sel_w  = ((lbl_km[0] | lbl_km[1]) | (lbl_km[2] | lbl_km[3])) | ((lbl_km[4] | lbl_km[5]) | (lbl_km[6] | lbl_km[7]));

  // ---- Stage 1 comb (CF_PARK): H-PT2 parallel genvar hit matrix (0 serial nested loop!) ----
  wire [CFD-1:0] pk_hit_le  [LAN];
  wire [CFD-1:0] pk_cont_le [LAN];
  wire [CFD-1:0] pk_top_le  [LAN];
  wire [LAN-1:0] pk_lhit_w;
  wire [LAN-1:0] pk_stay_w;
  wire [LAN-1:0] pk_add_cx_w [CFD];
  wire [LAN-1:0] pk_clr_rp_w [CFD];
  for (genvar l = 0; l < LAN; l++) begin : g_pk_lan
    for (genvar e = 0; e < CFD; e++) begin : g_pk_ent
      assign pk_cont_le[l][e] = (ctg_q[l] == nc_q[e]);
      assign pk_hit_le[l][e]  = nact_q[l] && (4'(e) < nn_q) && (nk_q[e] == 2'd1) &&
                                ((ctg_q[l] == nm_q[e]) || pk_cont_le[l][e]);
      if (e == CFD - 1) begin : g_ptop
        assign pk_top_le[l][e] = pk_hit_le[l][e];
      end else begin : g_pmid
        assign pk_top_le[l][e] = pk_hit_le[l][e] & ~(|pk_hit_le[l][CFD-1:e+1]);
      end
      assign pk_add_cx_w[e][l] = pk_top_le[l][e] & pk_cont_le[l][e];
      if (e == 0) begin : g_clr0
        assign pk_clr_rp_w[e][l] = 1'b0;
      end else begin : g_clrn
        assign pk_clr_rp_w[e][l] = |pk_top_le[l][e-1:0];
      end
    end
    assign pk_lhit_w[l] = |pk_hit_le[l];
  end
  assign pk_stay_w = nact_q & ~pk_lhit_w;
  wire [2:0]       pk_lo_w   = f_ctz8(8'(pk_stay_w));
  wire [9:0]       pk_tg0_w  = (|pk_stay_w) ? ctg_q[pk_lo_w] : 10'h0;
  wire [LAN-1:0]   pk_neq_w;
  for (genvar l = 0; l < LAN; l++) begin : g_pk_eq
    assign pk_neq_w[l] = pk_stay_w[l] && (ctg_q[l] != pk_tg0_w);
  end
  wire             pk_same_w = ~(|pk_neq_w);

  // ---- Stage 2 comb (CF_BREX): divergent first-group pick ----
  logic [LAN-1:0] br_pk_grp_w;
  logic [9:0]     br_pk_t0_w;
  always_comb f_pick_group(stay_q, ctg_q, br_pk_grp_w, br_pk_t0_w);

  // ---- Stage 3 comb (CF_UNW): A120/H-PT2 parallel per-entry group pick + one-hot gather ----
  wire [CFD-1:0]  unw_el_v, unw_oh_w;
  logic [1:0]     unw_mode_e [CFD];
  logic [LAN-1:0] unw_grp_e  [CFD];
  logic [9:0]     unw_t0_e   [CFD];
  for (genvar e = 0; e < CFD; e++) begin : g_unw_ent
    wire np_nz = |np_q[e];
    wire nx_nz = |nx_q[e];
    wire nr_nz = |nr_q[e];
    assign unw_el_v[e]   = (4'(e) < nn_q) && (4'(e) >= floor_q) && (np_nz || nx_nz || nr_nz);
    assign unw_mode_e[e] = np_nz ? 2'd0 : (nx_nz ? 2'd1 : 2'd2);
    if (e == CFD - 1) begin : g_utop
      assign unw_oh_w[e] = unw_el_v[e];
    end else begin : g_umid
      assign unw_oh_w[e] = unw_el_v[e] & ~(|unw_el_v[CFD-1:e+1]);
    end
    always_comb f_pick_group(np_q[e], ctg_q, unw_grp_e[e], unw_t0_e[e]);
  end
  wire            unw_found_w = |unw_el_v;
  wire [LAN-1:0]  unw_act_m [8];
  wire [9:0]      unw_jmp_m [8];
  wire [3:0]      unw_nn_m  [8];
  for (genvar e = 0; e < 8; e++) begin : g_unw_or
    if (e < CFD) begin : g_on
      wire [LAN-1:0] act_e = (unw_mode_e[e] == 2'd0) ? unw_grp_e[e]
                           : (unw_mode_e[e] == 2'd1) ? nx_q[e] : nr_q[e];
      wire [9:0]     jmp_e = (unw_mode_e[e] == 2'd0) ? unw_t0_e[e]
                           : (unw_mode_e[e] == 2'd1) ? nc_q[e] : nm_q[e];
      wire [3:0]     nn_e  = (unw_mode_e[e] == 2'd2) ? 4'(e) : (4'(e) + 4'd1);
      assign unw_act_m[e] = {LAN{unw_oh_w[e]}} & act_e;
      assign unw_jmp_m[e] = {10{unw_oh_w[e]}}  & jmp_e;
      assign unw_nn_m[e]  = {4{unw_oh_w[e]}}   & nn_e;
    end else begin : g_zero
      assign unw_act_m[e] = '0; assign unw_jmp_m[e] = '0; assign unw_nn_m[e] = '0;
    end
  end
  wire [LAN-1:0] unw_nact_d = ((unw_act_m[0] | unw_act_m[1]) | (unw_act_m[2] | unw_act_m[3])) |
                              ((unw_act_m[4] | unw_act_m[5]) | (unw_act_m[6] | unw_act_m[7]));
  wire [9:0]     unw_jmp_d  = ((unw_jmp_m[0] | unw_jmp_m[1]) | (unw_jmp_m[2] | unw_jmp_m[3])) |
                              ((unw_jmp_m[4] | unw_jmp_m[5]) | (unw_jmp_m[6] | unw_jmp_m[7]));
  wire [3:0]     unw_nn_d   = ((unw_nn_m[0]  | unw_nn_m[1])  | (unw_nn_m[2]  | unw_nn_m[3]))  |
                              ((unw_nn_m[4]  | unw_nn_m[5])  | (unw_nn_m[6]  | unw_nn_m[7]));

  // ---- H-PT1 + H-PT2 + A22: Registered CF_IDLE capture + CF_DEC decode ----
  wire dec_lbl_p_w    = (opc_q == 16'd248) && lbl_hit_w && (lbl_k_sel_w == 2'd0) && (|lbl_p_sel_w);
  wire dec_lbl_x_w    = (opc_q == 16'd248) && lbl_hit_w && (lbl_k_sel_w != 2'd0) && (lbl_c_sel_w == ops0_q);
  wire dec_lm_hit_w   = (opc_q == 16'd246) && lm_hit_w;
  wire dec_lm_push_w  = (opc_q == 16'd246) && !lm_hit_w && (nn_q < 4'(CFD));
  wire dec_kill_w     = (opc_q == 16'd253 || opc_q == 16'd254 || opc_q == 16'd56 || opc_q == 16'd252 || opc_q == 16'd4416);
  wire dec_kill_all_w = (opc_q == 16'd252 || opc_q == 16'd4416);
  wire brex_push_ok_w = (stay_q != '0) && !same_q && wsel_q && (nn_q < 4'(CFD));

  wire [CFD-1:0] brex_in_push_oh_w;
  for (genvar e = 0; e < CFD; e++) begin : g_brex_poh
    assign brex_in_push_oh_w[e] = (|pk_stay_w) && !pk_same_w && wsel_q &&
                                  !nn_q[3] && (nn_q[2:0] == 3'(e));
  end

  for (genvar ge = 0; ge < CFD; ge++) begin : g_cf_row
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        nk_q[ge] <= '0; nm_q[ge] <= '0; nc_q[ge] <= '0;
        nr_q[ge] <= '0; np_q[ge] <= '0; nx_q[ge] <= '0;
      end else begin
        unique case (st_q)
          CF_IDLE: if (start_i) begin
            nk_q[ge] <= cf_k_i[ge];
            nm_q[ge] <= cf_m_i[ge];
            nc_q[ge] <= cf_c_i[ge];
            nr_q[ge] <= cf_r_i[ge];
            np_q[ge] <= cf_p_i[ge];
            nx_q[ge] <= cf_x_i[ge];
          end
          CF_DEC: begin
            if (lm_p0_oh_q[ge]) begin
              nk_q[ge] <= 2'd1;
              nm_q[ge] <= ops0_q;
              nc_q[ge] <= ops1_q;
            end
            unique case ({lm_p1_oh_q[ge], lm_oh_w[ge], dec_is_lbl_q, dec_is_kill_q})
              4'b1000: begin
                nr_q[ge] <= nact_q;
                np_q[ge] <= '0;
                nx_q[ge] <= '0;
              end
              4'b0100: begin
                nr_q[ge] <= nr_q[ge] | nact_q;
              end
              4'b0010: begin
                if (dec_lbl_p_w && lbl_oh_w[ge]) np_q[ge] <= np_q[ge] & ~lbl_grp_e[ge];
                if (dec_lbl_x_w && lbl_oh_w[ge]) nx_q[ge] <= '0;
              end
              4'b0001: begin
                if (4'(ge) >= floor_q || dec_kill_all_w) begin
                  nr_q[ge] <= nr_q[ge] & ~nact_q;
                  np_q[ge] <= np_q[ge] & ~nact_q;
                  nx_q[ge] <= nx_q[ge] & ~nact_q;
                end
              end
              default: ;
            endcase
          end
          CF_PARK: begin
            nx_q[ge] <= nx_q[ge] | pk_add_cx_w[ge];
            nr_q[ge] <= nr_q[ge] & ~pk_clr_rp_w[ge];
            np_q[ge] <= np_q[ge] & ~pk_clr_rp_w[ge];
          end
          CF_BREX: begin
            if (brex_p0_oh_q[ge]) begin
              nk_q[ge] <= 2'd0;
              nm_q[ge] <= wselm_q;
              nc_q[ge] <= '0;
            end
            if (brex_p1_oh_q[ge]) begin
              nr_q[ge] <= stay_q;
              np_q[ge] <= stay_q & ~br_pk_grp_w;
              nx_q[ge] <= '0;
            end
          end
          CF_UNW: if (unw_found_w && unw_oh_w[ge]) begin
            if (unw_mode_e[ge] == 2'd0)      np_q[ge] <= np_q[ge] & ~unw_grp_e[ge];
            else if (unw_mode_e[ge] == 2'd1) nx_q[ge] <= '0;
          end
          default: ;
        endcase
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q     <= CF_IDLE;
      opc_q    <= '0; wc_q <= '0; ops0_q <= '0; ops1_q <= '0;
      nact_q   <= '0; stay_q <= '0; same_q <= 1'b0; stay_nz_q <= 1'b0;
      lm_hit_q <= 1'b0; lm_oh_q <= '0; lm_p0_oh_q <= '0; lm_p1_oh_q <= '0;
      brex_p0_oh_q <= '0; brex_p1_oh_q <= '0;
      dec_is_lm_q <= 1'b0; dec_is_lbl_q <= 1'b0; dec_is_kill_q <= 1'b0;
      tg0_q <= '0;
      nn_q     <= '0; floor_q <= '0;
      wsel_q   <= 1'b0; wselm_q <= '0; csp_nz_q <= 1'b0;
      jmp_q    <= '0; jok_q <= 1'b0; adv_q <= 1'b0;
      fin_q    <= 1'b0; flt_q <= 1'b0; ret_q <= 1'b0;
      for (int l = 0; l < LAN; l++) begin ctg_q[l] <= '0; br_ctg_q[l] <= '0; end
    end else begin
      unique case (st_q)
        CF_IDLE: if (start_i) begin
          opc_q    <= opc_i;
          wc_q     <= wc_i;
          ops0_q   <= ops_i[0][9:0];
          ops1_q   <= ops_i[1][9:0];
          nact_q   <= act_i;
          nn_q     <= cf_n_i;
          floor_q  <= cf_floor_i;
          wsel_q   <= wsel_i;
          wselm_q  <= wselm_i;
          csp_nz_q <= csp_nz_i;
          lm_hit_q      <= lm_in_hit_w;
          lm_oh_q       <= (opc_i == 16'd246) ? lm_in_oh_w      : '0;
          lm_p0_oh_q    <= (opc_i == 16'd246) ? lm_in_push_oh_w : '0;
          lm_p1_oh_q    <= (opc_i == 16'd246) ? lm_in_push_oh_w : '0;
          dec_is_lm_q   <= (opc_i == 16'd246);
          dec_is_lbl_q  <= (opc_i == 16'd248);
          dec_is_kill_q <= (opc_i == 16'd253 || opc_i == 16'd254 ||
                            opc_i == 16'd56  || opc_i == 16'd252 || opc_i == 16'd4416);
          jmp_q    <= '0; jok_q <= 1'b0; adv_q <= 1'b0;
          fin_q    <= 1'b0; flt_q <= 1'b0; ret_q <= 1'b0;
          for (int l = 0; l < LAN; l++) begin
            ctg_q[l]    <= ctgt_i[l];
            br_ctg_q[l] <= br_ctg_w[l];
          end
          st_q <= CF_DEC;
        end

        CF_DEC: begin
          unique case (opc_q)
            16'd249, 16'd250, 16'd251: begin
              for (int l = 0; l < LAN; l++) ctg_q[l] <= br_ctg_q[l];
              st_q <= CF_PARK;
            end
            16'd248: begin
              if (!lbl_hit_w) begin
                adv_q <= 1'b1; st_q <= CF_DONE;
              end else if (lbl_k_sel_w == 2'd0) begin
                if (|lbl_p_sel_w) begin
                  nact_q <= lbl_pk_grp_w; jmp_q <= lbl_pk_t0_w; jok_q <= 1'b1;
                  st_q <= CF_DONE;
                end else begin
                  nact_q <= '0; st_q <= CF_UNW;
                end
              end else if (lbl_c_sel_w == ops0_q) begin
                nact_q <= nact_q | lbl_x_sel_w;
                adv_q <= 1'b1; st_q <= CF_DONE;
              end else begin
                nact_q <= '0; st_q <= CF_UNW;
              end
            end
            16'd246: begin
              if (lm_hit_w) begin
                adv_q <= 1'b1;
              end else if (nn_q >= 4'(CFD)) begin
                flt_q <= 1'b1;
              end else begin
                nn_q  <= nn_q + 4'd1;
                adv_q <= 1'b1;
              end
              st_q <= CF_DONE;
            end
            16'd247, 16'd224, 16'd225: begin
              adv_q <= 1'b1;
              st_q  <= CF_DONE;
            end
            16'd253, 16'd254, 16'd56, 16'd252, 16'd4416: begin
              nact_q <= '0;
              st_q   <= CF_UNW;
            end
            default: begin
              flt_q <= 1'b1;
              st_q  <= CF_DONE;
            end
          endcase
        end

        CF_PARK: begin
          stay_q       <= pk_stay_w;
          stay_nz_q    <= |pk_stay_w;
          brex_p0_oh_q <= brex_in_push_oh_w;
          brex_p1_oh_q <= brex_in_push_oh_w;
          nact_q       <= pk_stay_w;
          same_q         <= pk_same_w;
          tg0_q          <= pk_tg0_w;
          st_q           <= CF_BREX;
        end

        CF_BREX: begin
          if (!stay_nz_q) begin
            st_q <= CF_UNW;
          end else if (same_q) begin
            jmp_q <= tg0_q; jok_q <= 1'b1;
            st_q  <= CF_DONE;
          end else if (!wsel_q || nn_q >= 4'(CFD)) begin
            flt_q <= 1'b1;
            st_q  <= CF_DONE;
          end else begin
            nn_q   <= nn_q + 4'd1;
            nact_q <= br_pk_grp_w;
            jmp_q  <= br_pk_t0_w;
            jok_q  <= 1'b1;
            st_q   <= CF_DONE;
          end
        end

        CF_UNW: begin
          if (unw_found_w) begin
            nact_q <= unw_nact_d;
            jmp_q  <= unw_jmp_d;
            jok_q  <= 1'b1;
            nn_q   <= unw_nn_d;
          end else begin
            nn_q <= (floor_q < nn_q) ? floor_q : nn_q;
            if (csp_nz_q) ret_q <= 1'b1;
            else          fin_q <= 1'b1;
          end
          st_q <= CF_DONE;
        end

        CF_DONE: begin
          st_q <= CF_IDLE;
        end

        default: st_q <= CF_IDLE;
      endcase
    end
  end
endmodule
