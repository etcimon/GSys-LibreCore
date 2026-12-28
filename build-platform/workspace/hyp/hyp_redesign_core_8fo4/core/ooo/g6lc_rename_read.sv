// hyp8 provenance: REWRITTEN (rename stage R1 -- state read + reserve)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// g6lc_rename_read -- R1 of the staged rename (analysis/g6lc_rename.md).
// Everything here reads REGISTERED state only: the speculative and FP maps,
// the free/busy vectors, the per-hart checkpoint counters. Per lane it
// produces:
//   - the raw map reads (prs1/prs2/old, fprs1/fprs2/fprs3/fold),
//   - raw readiness (busy at read time; R2 may still override it against
//     in-flight producers),
//   - the destination pick. Port 0 takes the lowest free entry, port 1 the
//     highest from the same snapshot (sv-timing A106: neither waits for
//     the other's clear), ports >= 2 serial lowest -- the unbanked form.
//   - the checkpoint slot reservation for each branch lane.
// The pick and checkpoint reservations are committed to the state core at
// the R1 capture edge (res_* outputs); a killed group returns them exactly
// once through g6lc_rename's kill port.
//
// No intra-group chaining happens here: the unbanked design read the map
// through its own in-cycle writes (map_d); in the staged form that bypass
// lives in R2 (g6lc_rename_resolve) together with the previous-groups
// bypass, which is exactly the same dependency window seen one cycle
// later.

module g6lc_rename_read
  import g6lc_ooo_pkg::*;
#(
    parameter int unsigned PRF_ENTRIES  = 72,
    parameter int unsigned PRF_W        = 7,
    parameter int unsigned NR_PORTS     = 2,
    parameter int unsigned NR_HARTS     = 1,
    parameter int unsigned CKPT_DEPTH   = 8,
    parameter int unsigned FPRF_ENTRIES = 0,
    parameter int unsigned FPRF_W       = 1,
    // hyp8 r4: freelist bank count (HypCfg.FreelistBanks); lane p picks
    // only from bank p % FL_BANKS (entry index == bank mod FL_BANKS).
    parameter int unsigned FL_BANKS     = 1
) (
    // Live dispatch group (ungated intent -- the capacity test must not
    // depend on whether the group may proceed, exactly as the unbanked
    // stall_c).
    input  logic [NR_PORTS-1:0]       valid_i,
    input  logic [NR_PORTS-1:0][(NR_HARTS<=1?1:$clog2(NR_HARTS))-1:0] hart_i,
    input  logic [NR_PORTS-1:0][4:0]  rs1_i,
    input  logic [NR_PORTS-1:0][4:0]  rs2_i,
    input  logic [NR_PORTS-1:0][4:0]  rs3_i,
    input  logic [NR_PORTS-1:0][4:0]  rd_i,
    input  logic [NR_PORTS-1:0]       need_rd_i,
    input  logic [NR_PORTS-1:0]       is_branch_i,
    input  logic [NR_PORTS-1:0]       is_fpr_rd_i,
    input  logic [NR_PORTS-1:0]       is_fpr_rs1_i,
    input  logic [NR_PORTS-1:0]       is_fpr_rs2_i,
    input  logic [NR_PORTS-1:0]       is_fpr_rs3_i,
    // Registered state (from g6lc_rename_recover).
    input  logic [(NR_HARTS<1?1:NR_HARTS)-1:0][31:0][PRF_W-1:0]  map_q_i,
    input  logic [(NR_HARTS<1?1:NR_HARTS)-1:0][31:0][FPRF_W-1:0] fmap_q_i,
    input  logic [PRF_ENTRIES-1:0]    free_q_i,
    input  logic [(FPRF_ENTRIES<1?1:FPRF_ENTRIES)-1:0] ffree_q_i,
    input  logic [PRF_ENTRIES-1:0]    busy_q_i,
    input  logic [(FPRF_ENTRIES<1?1:FPRF_ENTRIES)-1:0] fbusy_q_i,
    input  logic [(NR_HARTS<1?1:NR_HARTS)-1:0][$clog2(CKPT_DEPTH+1)-1:0] ckpt_cnt_q_i,
    input  logic [(NR_HARTS<1?1:NR_HARTS)-1:0][$clog2(CKPT_DEPTH+1)-1:0] ckpt_head_q_i,
    // Capacity for the presented group (combinational, ungated intent).
    output logic                      stall_o,
    // R1 lane records.
    output ooo_ren_lane_t [NR_PORTS-1:0] lane_o,
    // Reservation writes committed at the capture edge.
    output logic [PRF_ENTRIES-1:0]    res_pick_mask_o,
    output logic [(FPRF_ENTRIES<1?1:FPRF_ENTRIES)-1:0] res_fpick_mask_o,
    output logic [(NR_HARTS<1?1:NR_HARTS)-1:0][$clog2(CKPT_DEPTH+1)-1:0] res_br_inc_o
);

  localparam int unsigned NH    = (NR_HARTS < 1) ? 1 : NR_HARTS;
  localparam int unsigned FPN   = (FPRF_ENTRIES < 1) ? 1 : FPRF_ENTRIES;
  localparam bit          FP_EN = (FPRF_ENTRIES >= 32);
  localparam int unsigned LVL_W = $clog2(CKPT_DEPTH+1);
  localparam int unsigned CKPT_PER_HART = (CKPT_DEPTH / NH < 1) ? 1 : CKPT_DEPTH / NH;
  localparam int unsigned CPH_W = (CKPT_PER_HART <= 1) ? 1 : $clog2(CKPT_PER_HART);
  localparam bit          CPH_POW2 = (CKPT_PER_HART & (CKPT_PER_HART - 1)) == 0;
  localparam int unsigned SUM_W = LVL_W + 2;
  localparam int unsigned SB_CNT_W = (NR_PORTS <= 1) ? 1 : $clog2(NR_PORTS + 1);

  // Ring index within hart h's slice. head < CKPT_PER_HART,
  // count <= CKPT_PER_HART and sb_cnt <= NR_PORTS, so with
  // NR_PORTS <= CKPT_PER_HART the sum is under 3*CKPT_PER_HART —
  // write the depth you mean (A140), not 32-bit int arithmetic.
  function automatic logic [LVL_W-1:0] ckpt_slot_n(input int unsigned h,
                                                 input logic [SUM_W-1:0] v);
    logic [SUM_W-1:0] t;
    if (CPH_POW2) begin
      // Modulo is a bit slice; h * CKPT_PER_HART is a constant shift.
      return LVL_W'((h << CPH_W) | int'(v[CPH_W-1:0]));
    end
    t = v;
    for (int unsigned i = 0; i < 3; i++) if (t >= SUM_W'(CKPT_PER_HART)) t -= SUM_W'(CKPT_PER_HART);
    return LVL_W'(h * CKPT_PER_HART + int'(t));
  endfunction

//pragma translate_off
  // Ring index within hart h's slice (three conditional subtractions cover
  // head + count + NR_PORTS, as the unbanked ckpt_slot) — reference for
  // the ckpt_slot_n equivalence check below.
  function automatic logic [LVL_W-1:0] ckpt_slot(input int unsigned h,
                                               input int unsigned v);
    int unsigned t;
    t = v;
    for (int unsigned i = 0; i < 3; i++) if (t >= CKPT_PER_HART) t -= CKPT_PER_HART;
    return LVL_W'(h * CKPT_PER_HART + t);
  endfunction
//pragma translate_on

  // Lowest set bit as a log-depth prefix OR (A136/A143: the mapped carry
  // chain of `fr & (~fr + 1)` measured +31% on the live board).
  function automatic logic [PRF_ENTRIES-1:0] lowest_set(input logic [PRF_ENTRIES-1:0] x);
    logic [PRF_ENTRIES-1:0] below;
    below = x << 1;
    for (int unsigned l = 1; l < PRF_ENTRIES; l = l << 1) below = below | (below << l);
    return x & ~below;
  endfunction
  function automatic logic [FPN-1:0] flowest_set(input logic [FPN-1:0] x);
    logic [FPN-1:0] below;
    below = x << 1;
    for (int unsigned l = 1; l < FPN; l = l << 1) below = below | (below << l);
    return x & ~below;
  endfunction

  // One-hot pick from a snapshot: port 0 lowest, port 1 highest (the
  // bit-reversed isolate), ports >= 2 serial lowest.
  function automatic logic [PRF_ENTRIES-1:0] pick_free_mask(
      input logic [PRF_ENTRIES-1:0] fr, input logic high);
    logic [PRF_ENTRIES-1:0] cand, ordered, lowest, reversed, reversed_lowest;
    cand = fr & ~PRF_ENTRIES'(1);
    reversed = {<<{cand}};
    ordered = high ? reversed : cand;
    lowest = lowest_set(ordered);
    reversed_lowest = {<<{lowest}};
    return high ? reversed_lowest : lowest;
  endfunction
  function automatic logic [FPN-1:0] pick_ffree_mask(
      input logic [FPN-1:0] fr, input logic high);
    logic [FPN-1:0] ordered, lowest, reversed, reversed_lowest;
    reversed = {<<{fr}};
    ordered = high ? reversed : fr;
    lowest = flowest_set(ordered);
    reversed_lowest = {<<{lowest}};
    return high ? reversed_lowest : lowest;
  endfunction

  function automatic logic [PRF_W-1:0] mask_to_tag(input logic [PRF_ENTRIES-1:0] m);
    mask_to_tag = '0;
    for (int unsigned i = 0; i < PRF_ENTRIES; i++)
      if (m[i]) mask_to_tag = mask_to_tag | PRF_W'(i);
  endfunction
  function automatic logic [FPRF_W-1:0] mask_to_ftag(input logic [FPN-1:0] m);
    mask_to_ftag = '0;
    for (int unsigned i = 0; i < FPN; i++)
      if (m[i]) mask_to_ftag = mask_to_ftag | FPRF_W'(i);
  endfunction

  // hyp8 r4: bank membership mask -- lane b sees only entries whose index
  // is congruent to b mod FL_BANKS (the interleaved banked free list, the
  // same mapping g6lc_freelist uses).
  function automatic logic [PRF_ENTRIES-1:0] bank_mask(input int unsigned b);
    bank_mask = '0;
    for (int unsigned i = 0; i < PRF_ENTRIES; i++)
      if ((i % FL_BANKS) == (b % FL_BANKS)) bank_mask[i] = 1'b1;
  endfunction
  function automatic logic [FPN-1:0] fbank_mask(input int unsigned b);
    fbank_mask = '0;
    for (int unsigned i = 0; i < FPN; i++)
      if ((i % FL_BANKS) == (b % FL_BANKS)) fbank_mask[i] = 1'b1;
  endfunction

  // ----------------------------------------------------------------------
  // Picks + capacity, from the registered free lists only. The sequential
  // claim of earlier lanes uses a running `taken` mask -- equivalent to the
  // unbanked free_d chain but with no map writes in between.
  // ----------------------------------------------------------------------
  // ----------------------------------------------------------------------
  // hyp8 r3: the composed per-port writer billed as one dense cone.
  // Split into the pick chain (NR_PORTS serial links of a one-hot pick —
  // each pool excludes the earlier lanes' actual takes, as before), one
  // always_comb per lane for the copies/map reads/ckpt reservation, and
  // the stall/reduction terms as independent cones.
  // ----------------------------------------------------------------------
  // ----------------------------------------------------------------------
  // hyp8 r4 (banked picks): lane gp picks only from bank gp % FL_BANKS
  // (entry index == bank mod FL_BANKS).  Cross-lane exclusion is required
  // only between lanes sharing a bank, so taken_lt[gp] is a static masked
  // OR of the earlier same-bank takes instead of a serial chain -- for
  // FL_BANKS >= NR_PORTS every lane is independent.  A lane stalls when
  // its own bank is empty (accepted bank-starvation trade-off).
  // ----------------------------------------------------------------------
  logic [PRF_ENTRIES-1:0] lone_p   [NR_PORTS];
  logic [FPN-1:0]         flone_p  [NR_PORTS];
  logic [PRF_ENTRIES-1:0] taken_lt [NR_PORTS];
  logic [FPN-1:0]         ftaken_lt[NR_PORTS];
  logic [NR_PORTS-1:0]    alloc_ok, falloc_ok, alloc_do, falloc_do;
  logic [NR_PORTS-1:0]    lane_stall;
  logic [NR_PORTS-1:0]    lane_ckpt;
  logic [NR_PORTS-1:0]    need_int, need_fp;
  // r127: entry index of each lane's pick (group-hierarchy encode).
  localparam int unsigned PICK_GS = 8;
  localparam int unsigned PICK_LW = 3;
  logic [PRF_W-1:0]       pidx  [NR_PORTS];
  logic [FPRF_W-1:0]      fpidx [NR_PORTS];

  for (genvar gp = 0; gp < NR_PORTS; gp++) begin : gen_picks
    assign need_int[gp] = valid_i[gp] && need_rd_i[gp] &&
                          !(FP_EN && is_fpr_rd_i[gp]);
    assign need_fp[gp]  = FP_EN && valid_i[gp] && need_rd_i[gp] &&
                          is_fpr_rd_i[gp];
    // A140: flat per-bit OR for earlier takes by lanes sharing this lane's bank
    // (replaces procedural loop-carried |= on taken_lt/ftaken_lt).
    for (genvar b = 0; b < PRF_ENTRIES; b++) begin : gen_tk_int
      logic [NR_PORTS-1:0] tk_b;
      for (genvar ge = 0; ge < NR_PORTS; ge++) begin : gen_ge
        if ((ge < gp) && ((ge % FL_BANKS) == (gp % FL_BANKS))) begin : gen_same_bank
          assign tk_b[ge] = alloc_do[ge] & lone_p[ge][b];
        end else begin : gen_other_bank
          assign tk_b[ge] = 1'b0;
        end
      end
      assign taken_lt[gp][b] = |tk_b;
    end
    for (genvar b = 0; b < FPN; b++) begin : gen_tk_fp
      logic [NR_PORTS-1:0] ftk_b;
      for (genvar ge = 0; ge < NR_PORTS; ge++) begin : gen_ge
        if ((ge < gp) && ((ge % FL_BANKS) == (gp % FL_BANKS))) begin : gen_same_bank
          assign ftk_b[ge] = falloc_do[ge] & flone_p[ge][b];
        end else begin : gen_other_bank
          assign ftk_b[ge] = 1'b0;
        end
      end
      assign ftaken_lt[gp][b] = |ftk_b;
    end
    // r127: one-hot pick as a two-level group hierarchy (groups of PICK_GS
    // entries): per-group isolate and group-any in parallel, one isolate
    // over the group-any bits, and the tag formed by OR encodes of the two
    // one-hots ({group, in-group} is the entry index because PICK_GS is a
    // power of two). Lane 1 takes the highest candidate, every other lane
    // the lowest, as pick_free_mask did; the direction is a generate
    // constant, so no bit reversal or direction select is built. Same
    // one-hot and same tag as pick_free_mask + mask_to_tag (checked every
    // cycle from g6lc_rename against the function forms).
    for (genvar pool = 0; pool < 2; pool++) begin : gen_pool
      localparam int unsigned PN  = (pool == 0) ? PRF_ENTRIES : FPN;
      localparam int unsigned PNG = (PN + PICK_GS - 1) / PICK_GS;
      localparam int unsigned PGW = (PNG > 1) ? $clog2(PNG) : 1;
      logic [PNG*PICK_GS-1:0]      cand;
      logic [PNG-1:0]              gany, gpick;
      logic [PNG-1:0][PICK_GS-1:0] lsel;
      logic [PNG-1:0][PICK_LW-1:0] lidx;
      logic [PN-1:0]               oh;
      logic [PGW-1:0]              gidx;
      logic [PICK_LW-1:0]          lix;
      if (pool == 0) begin : gen_src_int
        localparam logic [PRF_ENTRIES-1:0] BMASK_INT = bank_mask(gp) & ~PRF_ENTRIES'(1);
        logic [PRF_ENTRIES-1:0] base_free;
        assign base_free = free_q_i & BMASK_INT;
        assign cand = (PNG*PICK_GS)'(base_free & ~taken_lt[gp]);
      end else begin : gen_src_fp
        localparam logic [FPN-1:0] BMASK_FP = fbank_mask(gp);
        logic [FPN-1:0] base_ffree;
        assign base_ffree = ffree_q_i & BMASK_FP;
        assign cand = (PNG*PICK_GS)'(base_ffree & ~ftaken_lt[gp]);
      end
      for (genvar g = 0; g < PNG; g++) begin : gen_g
        logic [PICK_GS-1:0] x;
        assign x       = cand[g*PICK_GS +: PICK_GS];
        assign gany[g] = |x;
        for (genvar i = 0; i < PICK_GS; i++) begin : gen_i
          if (gp == 1) begin : gen_hi
            if (i == PICK_GS - 1) begin : gen_e
              assign lsel[g][i] = x[i];
            end else begin : gen_n
              assign lsel[g][i] = x[i] & ~(|x[PICK_GS-1:i+1]);
            end
          end else begin : gen_lo
            if (i == 0) begin : gen_e
              assign lsel[g][i] = x[i];
            end else begin : gen_n
              assign lsel[g][i] = x[i] & ~(|x[i-1:0]);
            end
          end
        end
        for (genvar j = 0; j < PICK_LW; j++) begin : gen_lj
          logic [PICK_GS-1:0] m;
          for (genvar i = 0; i < PICK_GS; i++) begin : gen_m
            if (((i >> j) & 1) != 0) begin : gen_s
              assign m[i] = lsel[g][i];
            end else begin : gen_c
              assign m[i] = 1'b0;
            end
          end
          assign lidx[g][j] = |m;
        end
        if (gp == 1) begin : gen_ghi
          if (g == PNG - 1) begin : gen_e
            assign gpick[g] = gany[g];
          end else begin : gen_n
            assign gpick[g] = gany[g] & ~(|gany[PNG-1:g+1]);
          end
        end else begin : gen_glo
          if (g == 0) begin : gen_e
            assign gpick[g] = gany[g];
          end else begin : gen_n
            assign gpick[g] = gany[g] & ~(|gany[g-1:0]);
          end
        end
      end
      for (genvar k = 0; k < PN; k++) begin : gen_oh
        assign oh[k] = gpick[k / PICK_GS] & lsel[k / PICK_GS][k % PICK_GS];
      end
      for (genvar j = 0; j < PGW; j++) begin : gen_gj
        logic [PNG-1:0] m;
        for (genvar g = 0; g < PNG; g++) begin : gen_m
          if (((g >> j) & 1) != 0) begin : gen_s
            assign m[g] = gpick[g];
          end else begin : gen_c
            assign m[g] = 1'b0;
          end
        end
        assign gidx[j] = |m;
      end
      always_comb begin : p_lix
        lix = '0;
        for (int unsigned g = 0; g < PNG; g++) lix |= {PICK_LW{gpick[g]}} & lidx[g];
      end
      if (pool == 0) begin : gen_out_int
        assign lone_p[gp] = oh;
        assign pidx[gp]   = PRF_W'({gidx, lix});
      end else begin : gen_out_fp
        assign flone_p[gp] = oh;
        assign fpidx[gp]   = FPRF_W'({gidx, lix});
      end
    end
    wire aok_gp  = |lone_p[gp];
    wire faok_gp = |flone_p[gp];
    assign alloc_ok[gp]   = aok_gp;
    assign falloc_ok[gp]  = faok_gp;
    assign alloc_do[gp]   = need_int[gp] & aok_gp;
    assign falloc_do[gp]  = need_fp[gp]  & faok_gp;
    assign lane_stall[gp] = valid_i[gp] && need_rd_i[gp] &&
                            (is_fpr_rd_i[gp] ? !faok_gp : !aok_gp);
  end
  //pragma translate_off
  logic [PRF_ENTRIES-1:0] r127_ref_lone  [NR_PORTS];
  logic [FPN-1:0]         r127_ref_flone [NR_PORTS];
  logic                   r127_pick_ok;
  for (genvar gp = 0; gp < NR_PORTS; gp++) begin : gen_r127_ref
    assign r127_ref_lone[gp]  = pick_free_mask (free_q_i  & bank_mask(gp) &
                                                ~taken_lt[gp],  (gp == 1));
    assign r127_ref_flone[gp] = pick_ffree_mask(ffree_q_i & fbank_mask(gp) &
                                                ~ftaken_lt[gp], (gp == 1));
  end
  always_comb begin : p_r127_pick_ok
    r127_pick_ok = 1'b1;
    for (int unsigned p = 0; p < NR_PORTS; p++) begin
      if (lone_p[p] !== r127_ref_lone[p] || flone_p[p] !== r127_ref_flone[p] ||
          pidx[p] !== mask_to_tag(r127_ref_lone[p]) ||
          fpidx[p] !== mask_to_ftag(r127_ref_flone[p]))
        r127_pick_ok = 1'b0;
    end
  end
  //pragma translate_on

  // A146 group-buffered per-bit column OR replaces NR_PORTS procedural loop on 192b/128b masks!
  for (genvar pg = 0; pg < (PRF_ENTRIES + 15) / 16; pg++) begin : gen_res_int_grp
    logic [NR_PORTS-1:0] ado_g;
    assign ado_g = alloc_do;
    for (genvar pl = 0; pl < 16; pl++) begin : gen_pl
      localparam int unsigned b = pg * 16 + pl;
      if (b < PRF_ENTRIES) begin : gen_in
        wire [NR_PORTS-1:0] col;
        for (genvar g = 0; g < NR_PORTS; g++) begin : gen_g
          assign col[g] = ado_g[g] & lone_p[g][b];
        end
        assign res_pick_mask_o[b] = |col;
      end
    end
  end
  for (genvar fg = 0; fg < (FPN + 15) / 16; fg++) begin : gen_res_fp_grp
    logic [NR_PORTS-1:0] fdo_g;
    assign fdo_g = falloc_do;
    for (genvar fl = 0; fl < 16; fl++) begin : gen_fl
      localparam int unsigned b = fg * 16 + fl;
      if (b < FPN) begin : gen_in
        wire [NR_PORTS-1:0] col;
        for (genvar g = 0; g < NR_PORTS; g++) begin : gen_g
          assign col[g] = fdo_g[g] & flone_p[g][b];
        end
        assign res_fpick_mask_o[b] = |col;
      end
    end
  end

  for (genvar gp = 0; gp < NR_PORTS; gp++) begin : gen_lane
    always_comb begin : p_lane
      lane_o[gp].v         = valid_i[gp];
      lane_o[gp].hart      = 2'(hart_i[gp]);
      lane_o[gp].rs1       = rs1_i[gp];
      lane_o[gp].rs2       = rs2_i[gp];
      lane_o[gp].rs3       = rs3_i[gp];
      lane_o[gp].rd        = rd_i[gp];
      lane_o[gp].need_rd   = need_rd_i[gp];
      lane_o[gp].is_branch = is_branch_i[gp];
      lane_o[gp].f_rd      = is_fpr_rd_i[gp];
      lane_o[gp].f_rs1     = is_fpr_rs1_i[gp];
      lane_o[gp].f_rs2     = is_fpr_rs2_i[gp];
      lane_o[gp].f_rs3     = is_fpr_rs3_i[gp];

      // -- raw map reads (x0 fixed at physical 0; FP f0 is ordinary) ------
      lane_o[gp].prs1 = (rs1_i[gp] == 5'd0) ? 8'd0 : 8'(map_q_i[hart_i[gp]][rs1_i[gp]]);
      lane_o[gp].prs2 = (rs2_i[gp] == 5'd0) ? 8'd0 : 8'(map_q_i[hart_i[gp]][rs2_i[gp]]);
      lane_o[gp].old  = (rd_i[gp]  == 5'd0) ? 8'd0 : 8'(map_q_i[hart_i[gp]][rd_i[gp]]);
      lane_o[gp].rs1_rdy = (rs1_i[gp] == 5'd0) ||
                           !busy_q_i[PRF_W'(lane_o[gp].prs1[PRF_W-1:0])];
      lane_o[gp].rs2_rdy = (rs2_i[gp] == 5'd0) ||
                           !busy_q_i[PRF_W'(lane_o[gp].prs2[PRF_W-1:0])];
      lane_o[gp].rs3_rdy = 1'b1;
      lane_o[gp].fprs1 = '0;
      lane_o[gp].fprs2 = '0;
      lane_o[gp].fprs3 = '0;
      lane_o[gp].fold  = '0;
      if (FP_EN) begin
        lane_o[gp].fprs1 = 8'(fmap_q_i[hart_i[gp]][rs1_i[gp]]);
        lane_o[gp].fprs2 = 8'(fmap_q_i[hart_i[gp]][rs2_i[gp]]);
        lane_o[gp].fprs3 = 8'(fmap_q_i[hart_i[gp]][rs3_i[gp]]);
        lane_o[gp].fold  = 8'(fmap_q_i[hart_i[gp]][rd_i[gp]]);
        if (is_fpr_rs1_i[gp])
          lane_o[gp].rs1_rdy = !fbusy_q_i[FPRF_W'(lane_o[gp].fprs1[FPRF_W-1:0])];
        if (is_fpr_rs2_i[gp])
          lane_o[gp].rs2_rdy = !fbusy_q_i[FPRF_W'(lane_o[gp].fprs2[FPRF_W-1:0])];
        if (is_fpr_rs3_i[gp])
          lane_o[gp].rs3_rdy = !fbusy_q_i[FPRF_W'(lane_o[gp].fprs3[FPRF_W-1:0])];
      end

      // -- destination pick ------------------------------------------------
      lane_o[gp].do_alloc  = alloc_do[gp];
      lane_o[gp].prd       = alloc_do[gp]  ? 8'(pidx[gp])  : '0;
      lane_o[gp].do_falloc = falloc_do[gp];
      lane_o[gp].fprd      = falloc_do[gp] ? 8'(fpidx[gp]) : '0;
    end
  end

  // -- checkpoint reservation ---------------------------------------------
  // Same capacity accounting as the unbanked design, per hart slice:
  // earlier same-group branches of the same hart consume earlier slots.
  // same_before is a $countones over the earlier-lane mask; res_br_inc is
  // a per-hart count of ckpt lanes (the original dynamic += commute).
  logic [NR_PORTS-1:0] sbm [NR_PORTS];
  logic [SB_CNT_W-1:0] sb_cnt [NR_PORTS];
  for (genvar gp = 0; gp < NR_PORTS; gp++) begin : gen_ckpt
    for (genvar ge = 0; ge < NR_PORTS; ge++) begin : gen_sbm
      if (ge < gp) begin : gen_e
        assign sbm[gp][ge] = valid_i[ge] && is_branch_i[ge] &&
                             (2'(hart_i[ge]) == 2'(hart_i[gp]));
      end else begin : gen_z
        assign sbm[gp][ge] = 1'b0;
      end
    end
    assign sb_cnt[gp] = SB_CNT_W'($countones(sbm[gp]));
    logic [SUM_W-1:0] ck_sum;
    logic [LVL_W-1:0] ck_slot_val;
    logic             ck_ok;
    assign ck_sum = SUM_W'(ckpt_head_q_i[hart_i[gp]]) +
                    SUM_W'(ckpt_cnt_q_i[hart_i[gp]]) + SUM_W'(sb_cnt[gp]);
    // A140: CKPT_PER_HART is power-of-two across all hyp8/mc configs (asserted
    // below), so modulo is a bit-slice and hart*CKPT_PER_HART is a constant
    // shift — removes the 20-FO4 unpruned non-pow2 fallback function body.
    if (NH <= 1) begin : gen_ck_h1
      assign ck_slot_val = LVL_W'(ck_sum[CPH_W-1:0]);
    end else begin : gen_ck_hn
      assign ck_slot_val = (LVL_W'(hart_i[gp]) << CPH_W) | LVL_W'(ck_sum[CPH_W-1:0]);
    end
    assign ck_ok = valid_i[gp] && is_branch_i[gp] &&
                   ((SUM_W'(ckpt_cnt_q_i[hart_i[gp]]) + SUM_W'(sb_cnt[gp])) < SUM_W'(CKPT_PER_HART));
    always_comb begin : p_ckpt
      lane_o[gp].do_ckpt   = ck_ok;
      lane_o[gp].ckpt_slot = ck_ok ? 8'(ck_slot_val) : 8'd0;
    end
//pragma translate_off
    initial begin
      if (!CPH_POW2) $fatal(1, "g6lc_rename_read: CKPT_PER_HART=%0d must be power of 2", CKPT_PER_HART);
    end
//pragma translate_on
//pragma translate_off
    always_comb begin : p_ckpt_eq
      if (lane_o[gp].do_ckpt &&
          (lane_o[gp].ckpt_slot !==
           8'(ckpt_slot(int'(hart_i[gp]),
              int'(32'(ckpt_head_q_i[hart_i[gp]]) +
              32'(ckpt_cnt_q_i[hart_i[gp]]) + 32'(sb_cnt[gp])))))) begin
        $error("ckpt_slot_n != ckpt_slot gp=%0d", gp);
      end
    end
//pragma translate_on
    assign lane_ckpt[gp] = lane_o[gp].do_ckpt;
  end
  for (genvar gh = 0; gh < NH; gh++) begin : gen_brinc
    logic [NR_PORTS-1:0] hmatch;
    for (genvar gp = 0; gp < NR_PORTS; gp++) begin : gen_hm
      assign hmatch[gp] = lane_ckpt[gp] && (int'(hart_i[gp]) == gh);
    end
    logic [31:0] hmc;
    assign hmc = 32'($countones(hmatch));
    assign res_br_inc_o[gh] = LVL_W'(hmc);
  end

  // -- stall: capacity misses, per-lane pick miss, per-hart ckpt overflow --
  logic [NH-1:0] br_over;
  for (genvar gh = 0; gh < NH; gh++) begin : gen_brover
    logic [NR_PORTS-1:0] hbr;
    for (genvar gp = 0; gp < NR_PORTS; gp++) begin : gen_hbr
      assign hbr[gp] = valid_i[gp] && is_branch_i[gp] &&
                       (int'(hart_i[gp]) == gh);
    end
    always_comb begin : p_brover
      automatic logic [SUM_W-1:0] nbr_cnt;
      nbr_cnt = SUM_W'($countones(hbr));
      br_over[gh] = (SUM_W'(ckpt_cnt_q_i[gh]) + nbr_cnt
                     > SUM_W'(CKPT_PER_HART));
    end
  end
  // hyp8 r4: capacity is bank-aware -- the group stalls iff any demanded
  // pick misses its own bank pool (lane_stall, all lanes), or a checkpoint
  // ring overflows.  With FL_BANKS=1 this is the unbanked per-lane form.
  assign stall_o = (|lane_stall) || (|br_over);

endmodule
