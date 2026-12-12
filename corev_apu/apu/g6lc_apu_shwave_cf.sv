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
    CF_PARK,
    CF_BREX,
    CF_UNW,
    CF_DONE
  } cf_st_e;

  cf_st_e         st_q;
  logic [9:0]     ctg_q   [LAN];
  logic [LAN-1:0] nact_q, stay_q;
  logic           same_q;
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

  // ---- Stage 0 comb: Parallel genvar OpLabel & OpLoopMerge innermost hit ----
  wire [CFD-1:0] lbl_hv, lm_hv;
  for (genvar e = 0; e < CFD; e++) begin : g_lbl_hit
    wire live_e = (4'(e) < cf_n_i);
    assign lbl_hv[e] = live_e &&
        ((cf_k_i[e] == 2'd0 && cf_m_i[e] == ops_i[0][9:0]) ||
         (cf_k_i[e] == 2'd1 && (cf_m_i[e] == ops_i[0][9:0] || cf_c_i[e] == ops_i[0][9:0])));
    assign lm_hv[e]  = live_e && (cf_k_i[e] == 2'd1) &&
                       (cf_m_i[e] == ops_i[0][9:0]) && (cf_c_i[e] == ops_i[1][9:0]);
  end
  wire [5:0] lbl_msb_w = g6lc_apu_bitops_pkg::f_msb64(64'(lbl_hv));
  wire [5:0] lm_msb_w  = g6lc_apu_bitops_pkg::f_msb64(64'(lm_hv));
  wire       lbl_hit_w = |lbl_hv;
  wire       lm_hit_w  = |lm_hv;
  wire [2:0] lbl_he_w  = lbl_msb_w[2:0];
  wire [2:0] lm_he_w   = lm_msb_w[2:0];

  // Compact 3-level 8-bit CTZ (<= 4 FO4, avoids 64-bit tree overhead on 8-lane masks!)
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

  // Parallel binary-tree group pick (0 serial loop!)
  function automatic void f_pick_group(
      input  logic [LAN-1:0] mask,
      input  logic [9:0]     tg [LAN],
      output logic [LAN-1:0] grp,
      output logic [9:0]     t0);
    logic [2:0] lo;
    lo  = f_ctz8(mask);
    t0  = (|mask) ? tg[lo] : 10'h0;
    grp = '0;
    for (int l = 0; l < LAN; l++)
      if (mask[l] && tg[l] == t0) grp[l] = 1'b1;
  endfunction

  // Stage 0 pick (OpLabel SEL merge pending group)
  logic [LAN-1:0] lbl_pk_grp_w;
  logic [9:0]     lbl_pk_t0_w;
  always_comb f_pick_group(cf_p_i[lbl_he_w], ctgt_i, lbl_pk_grp_w, lbl_pk_t0_w);

  // ---- Stage 1 comb (CF_PARK): per-lane loop parking + parallel uniformity check ----
  logic [LAN-1:0] pk_stay_w;
  logic [LAN-1:0] pk_add_cx_w [CFD];
  logic [LAN-1:0] pk_clr_rp_w [CFD];
  always_comb begin
    logic [LAN-1:0] lhit, lcont;
    logic [3:0]     le [LAN];
    lhit = '0; lcont = '0;
    for (int l = 0; l < LAN; l++) begin
      le[l] = 4'(CFD);
      for (int e = 0; e < CFD; e++) begin
        if (nact_q[l] && 4'(e) < nn_q && nk_q[e] == 2'd1 &&
            (ctg_q[l] == nm_q[e] || ctg_q[l] == nc_q[e])) begin
          lhit[l]  = 1'b1;
          lcont[l] = (ctg_q[l] == nc_q[e]);
          le[l]    = 4'(e);
        end
      end
    end
    for (int e = 0; e < CFD; e++) begin
      pk_add_cx_w[e] = '0;
      pk_clr_rp_w[e] = '0;
      for (int l = 0; l < LAN; l++) begin
        if (lhit[l] && lcont[l] && le[l] == 4'(e)) pk_add_cx_w[e][l] = 1'b1;
        if (lhit[l] && 4'(e) > le[l])              pk_clr_rp_w[e][l] = 1'b1;
      end
    end
    pk_stay_w = nact_q & ~lhit;
  end
  wire [2:0]       pk_lo_w   = f_ctz8(pk_stay_w);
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

  // ---- Stage 3 comb (CF_UNW): topmost non-empty entry >= floor_q ----
  logic           unw_found_w;
  logic [2:0]     unw_e_w;
  logic [1:0]     unw_mode_w;  // 0=np, 1=nx, 2=nr
  logic [LAN-1:0] unw_pk_grp_w;
  logic [9:0]     unw_pk_t0_w;
  always_comb begin
    unw_found_w = 1'b0;
    unw_e_w     = 3'd0;
    unw_mode_w  = 2'd0;
    for (int e = 0; e < CFD; e++) begin
      if (4'(e) < nn_q && 4'(e) >= floor_q) begin
        if (np_q[e] != '0)      begin unw_found_w = 1'b1; unw_e_w = 3'(e); unw_mode_w = 2'd0; end
        else if (nx_q[e] != '0) begin unw_found_w = 1'b1; unw_e_w = 3'(e); unw_mode_w = 2'd1; end
        else if (nr_q[e] != '0) begin unw_found_w = 1'b1; unw_e_w = 3'(e); unw_mode_w = 2'd2; end
      end
    end
    f_pick_group(np_q[unw_e_w], ctg_q, unw_pk_grp_w, unw_pk_t0_w);
  end

  // ---- Sequential pipeline ----
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q     <= CF_IDLE;
      nact_q   <= '0; stay_q <= '0; same_q <= 1'b0; tg0_q <= '0;
      nn_q     <= '0; floor_q <= '0;
      wsel_q   <= 1'b0; wselm_q <= '0; csp_nz_q <= 1'b0;
      jmp_q    <= '0; jok_q <= 1'b0; adv_q <= 1'b0;
      fin_q    <= 1'b0; flt_q <= 1'b0; ret_q <= 1'b0;
      for (int l = 0; l < LAN; l++) ctg_q[l] <= '0;
      for (int e = 0; e < CFD; e++) begin
        nk_q[e] <= '0; nm_q[e] <= '0; nc_q[e] <= '0;
        nr_q[e] <= '0; np_q[e] <= '0; nx_q[e] <= '0;
      end
    end else begin
      unique case (st_q)
        CF_IDLE: if (start_i) begin
          nact_q   <= act_i;
          nn_q     <= cf_n_i;
          floor_q  <= cf_floor_i;
          wsel_q   <= wsel_i;
          wselm_q  <= wselm_i;
          csp_nz_q <= csp_nz_i;
          jmp_q    <= '0; jok_q <= 1'b0; adv_q <= 1'b0;
          fin_q    <= 1'b0; flt_q <= 1'b0; ret_q <= 1'b0;
          for (int e = 0; e < CFD; e++) begin
            nk_q[e] <= cf_k_i[e]; nm_q[e] <= cf_m_i[e]; nc_q[e] <= cf_c_i[e];
            nr_q[e] <= cf_r_i[e]; np_q[e] <= cf_p_i[e]; nx_q[e] <= cf_x_i[e];
          end
          unique case (opc_i)
            16'd249, 16'd250, 16'd251: begin
              for (int l = 0; l < LAN; l++) ctg_q[l] <= br_ctg_w[l];
              st_q <= CF_PARK;
            end
            16'd248: begin
              for (int l = 0; l < LAN; l++) ctg_q[l] <= ctgt_i[l];
              if (!lbl_hit_w) begin
                adv_q <= 1'b1; st_q <= CF_DONE;
              end else if (cf_k_i[lbl_he_w] == 2'd0) begin
                if (cf_p_i[lbl_he_w] != '0) begin
                  np_q[lbl_he_w] <= cf_p_i[lbl_he_w] & ~lbl_pk_grp_w;
                  nact_q <= lbl_pk_grp_w; jmp_q <= lbl_pk_t0_w; jok_q <= 1'b1;
                  st_q <= CF_DONE;
                end else begin
                  nact_q <= '0; st_q <= CF_UNW;
                end
              end else if (cf_c_i[lbl_he_w] == ops_i[0][9:0]) begin
                nact_q <= act_i | cf_x_i[lbl_he_w];
                nx_q[lbl_he_w] <= '0;
                adv_q <= 1'b1; st_q <= CF_DONE;
              end else begin
                nact_q <= '0; st_q <= CF_UNW;
              end
            end
            16'd246: begin
              for (int l = 0; l < LAN; l++) ctg_q[l] <= ctgt_i[l];
              if (lm_hit_w) begin
                nr_q[lm_he_w] <= cf_r_i[lm_he_w] | act_i;
                adv_q <= 1'b1;
              end else if (cf_n_i >= 4'(CFD)) begin
                flt_q <= 1'b1;
              end else begin
                nk_q[cf_n_i[2:0]] <= 2'd1;
                nm_q[cf_n_i[2:0]] <= ops_i[0][9:0];
                nc_q[cf_n_i[2:0]] <= ops_i[1][9:0];
                nr_q[cf_n_i[2:0]] <= act_i;
                np_q[cf_n_i[2:0]] <= '0;
                nx_q[cf_n_i[2:0]] <= '0;
                nn_q <= cf_n_i + 4'd1;
                adv_q <= 1'b1;
              end
              st_q <= CF_DONE;
            end
            16'd247, 16'd224, 16'd225: begin
              for (int l = 0; l < LAN; l++) ctg_q[l] <= ctgt_i[l];
              adv_q <= 1'b1;
              st_q  <= CF_DONE;
            end
            16'd253, 16'd254, 16'd56, 16'd252, 16'd4416: begin
              for (int l = 0; l < LAN; l++) ctg_q[l] <= ctgt_i[l];
              for (int e = 0; e < CFD; e++) begin
                if (4'(e) >= cf_floor_i || opc_i == 16'd252 || opc_i == 16'd4416) begin
                  nr_q[e] <= cf_r_i[e] & ~act_i;
                  np_q[e] <= cf_p_i[e] & ~act_i;
                  nx_q[e] <= cf_x_i[e] & ~act_i;
                end
              end
              nact_q <= '0;
              st_q   <= CF_UNW;
            end
            default: begin
              for (int l = 0; l < LAN; l++) ctg_q[l] <= ctgt_i[l];
              flt_q <= 1'b1;
              st_q  <= CF_DONE;
            end
          endcase
        end

        CF_PARK: begin
          for (int e = 0; e < CFD; e++) begin
            nx_q[e] <= nx_q[e] | pk_add_cx_w[e];
            nr_q[e] <= nr_q[e] & ~pk_clr_rp_w[e];
            np_q[e] <= np_q[e] & ~pk_clr_rp_w[e];
          end
          stay_q <= pk_stay_w;
          nact_q <= pk_stay_w;
          same_q <= pk_same_w;
          tg0_q  <= pk_tg0_w;
          st_q   <= CF_BREX;
        end

        CF_BREX: begin
          if (stay_q == '0) begin
            st_q <= CF_UNW;
          end else if (same_q) begin
            jmp_q <= tg0_q; jok_q <= 1'b1;
            st_q  <= CF_DONE;
          end else if (!wsel_q || nn_q >= 4'(CFD)) begin
            flt_q <= 1'b1;
            st_q  <= CF_DONE;
          end else begin
            nk_q[nn_q[2:0]] <= 2'd0;
            nm_q[nn_q[2:0]] <= wselm_q;
            nc_q[nn_q[2:0]] <= '0;
            nr_q[nn_q[2:0]] <= stay_q;
            np_q[nn_q[2:0]] <= stay_q & ~br_pk_grp_w;
            nx_q[nn_q[2:0]] <= '0;
            nn_q   <= nn_q + 4'd1;
            nact_q <= br_pk_grp_w;
            jmp_q  <= br_pk_t0_w;
            jok_q  <= 1'b1;
            st_q   <= CF_DONE;
          end
        end

        CF_UNW: begin
          if (unw_found_w) begin
            if (unw_mode_w == 2'd0) begin
              np_q[unw_e_w] <= np_q[unw_e_w] & ~unw_pk_grp_w;
              nact_q <= unw_pk_grp_w; jmp_q <= unw_pk_t0_w; jok_q <= 1'b1;
              nn_q   <= {1'b0, unw_e_w} + 4'd1;
            end else if (unw_mode_w == 2'd1) begin
              nact_q <= nx_q[unw_e_w]; nx_q[unw_e_w] <= '0;
              jmp_q  <= nc_q[unw_e_w]; jok_q <= 1'b1;
              nn_q   <= {1'b0, unw_e_w} + 4'd1;
            end else begin
              nact_q <= nr_q[unw_e_w];
              jmp_q  <= nm_q[unw_e_w]; jok_q <= 1'b1;
              nn_q   <= {1'b0, unw_e_w};
            end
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
