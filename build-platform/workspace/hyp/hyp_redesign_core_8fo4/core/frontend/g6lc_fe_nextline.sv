// hyp8 provenance: REWRITTEN for the 8-FO4 frontend (next-line kernel)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// g6lc_fe_nextline — the only single-cycle next-PC kernel.
//
//     npc_d = red_apply    ? (red_step ? next_block(red_pc) : red_pc)
//           : hold_i       ? hold_pc_i
//           : advance_i    ? (line_taken_q ? line_target_q : next_block(npc_q))
//           :                npc_q
//
// The response-side predictor no longer sits in this recurrence. Its place is
// taken by an untagged line table of FeNextlineEntries entries, each holding
// {taken, target-block} for one fetch block, written by the override stages
// and by resolve. The table is READ ONE CYCLE AHEAD: the index is npc_d's
// index field — computed by a narrow LIDX-bit select/increment, not the
// full-width npc_d path (see gen_line_table) — so the registered lookup
// product (line_taken_q/line_target_q) describes the block npc_q is
// fetching right now and steers only the *following* address.
// No flop is added to npc_d (svt-pipe contract: no-cut on npc_d/seq_base/
// fetch_address); the recurrence shortens to mux + table-read + next_block.
//
// Training (line_train): on a taken override or a taken resolve the entry for
// the *source block* records the target; a not-taken outcome clears the entry
// (train_taken_i=0), so a mispredicted line guess unlearns itself.
//
// HypCfg.FeNextlineUntagged=0 degenerates to the reference order:
// advance ? next_block(npc_q) : npc_q — the table is not instantiated and
// corrections arrive only through the override path (as before, via the
// prediction redirect).
//
// fetch_address_o is the block presented to the I$/FTQ this cycle: the
// applying redirect target, the held redirect re-presentation, else npc_q —
// identical to the reference fetch_address encoding.

module g6lc_fe_nextline
  import g6lc_core_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg = g6lc_hyp_pkg::Hyp8
) (
    input  logic                    clk_i,
    input  logic                    rst_ni,
    input  logic                    flush_i,
    // Architectural BP flush (fence.i / sfence.vma / debug): clears the
    // trained 256-entry line table; ordinary pipeline flush_i kills only the
    // in-flight guess line_taken_q so trained targets survive traps/replays.
    input  logic                    flush_bp_i,
    // Boot (out of reset the cursor is the boot address)
    input  logic [G6LCCfg.VLEN-1:0] boot_addr_i,
    // Applying redirect record (g6lc_fe_redirect, one-cycle pulse)
    input  logic                    red_valid_i,
    input  logic [G6LCCfg.VLEN-1:0] red_pc_i,
    input  logic                    red_step_i,
    // Redirect-completion hold: re-present the armed target until its block
    // has been registered (frontend redirect_pend machinery)
    input  logic                    hold_i,
    input  logic [G6LCCfg.VLEN-1:0] hold_pc_i,
    // Advance = the FTQ push / I$ accept condition (if_ready)
    input  logic                    advance_i,
    // Line-table training (override #1/#2 and resolve)
    input  logic                    train_valid_i,
    input  logic [G6LCCfg.VLEN-1:0] train_pc_i,     // source block address
    input  logic                    train_taken_i,  // 0 = unlearn the entry
    input  logic [G6LCCfg.VLEN-1:0] train_target_i, // taken target block
    // taken-write qualifier: an entry may only hold a guess the tagged
    // check (g6lc_fe_btb_check) can adjudicate — a JumpR guess via the
    // tagged BTB, a Return guess via the RAS. Direct Jump/Branch outcomes
    // arrive with train_tagdom_i=0: the block's stream guess stays untaken
    // and its CF is re-predicted at the verdict stage on every pass,
    // instead of being cached where no tagged predictor can endorse it.
    input  logic                    train_tagdom_i,
    input  logic                    train_uncond_i,

    output logic [G6LCCfg.VLEN-1:0] npc_o,          // npc_q (enqueue cursor)
    output logic [G6LCCfg.VLEN-1:0] npc_d_o,        // next cursor (kernel out)
    output logic [G6LCCfg.VLEN-1:0] fetch_address_o,// block presented now
    // The line prediction currently steering npc_d (for the FTQ push record
    // and the BTB check's "what the line guessed" comparison)
    output logic                    line_taken_o,
    output logic [G6LCCfg.VLEN-1:0] line_target_o
);

  localparam g6lc_fetch_pkg::fetch_geo_t Geo = g6lc_fetch_pkg::geo(G6LCCfg);
  localparam int unsigned BLOCK_W = G6LCCfg.FETCH_ALIGN_BITS;
  localparam int unsigned NENT =
      (HypCfg.FeNextlineUntagged && HypCfg.FeNextlineEntries > 0)
          ? HypCfg.FeNextlineEntries : 0;
  localparam int unsigned LIDX_W = (NENT > 1) ? $clog2(NENT) : 1;

  function automatic logic [G6LCCfg.VLEN-1:0] next_block(logic [G6LCCfg.VLEN-1:0] addr);
    logic [63:0] nb;
    nb = g6lc_fetch_pkg::next_block(G6LCCfg, 64'(addr));
    return nb[G6LCCfg.VLEN-1:0];
  endfunction

  logic [G6LCCfg.VLEN-1:0] npc_d, npc_q;
  logic npc_rst_load_q;
  // Declared ahead of gen_line_table so read-ahead indexing binds to the
  // full-width live cursor rather than an implicit 1-bit wire.
  logic [G6LCCfg.VLEN-1:0] cursor;
  logic [LIDX_W-1:0]       cursor_idx;
  assign cursor     = npc_rst_load_q ? boot_addr_i : npc_q;
  assign cursor_idx = cursor[BLOCK_W +: LIDX_W];

  // ------------------------------------------------------------------
  // svt-stage: begin NL
  // Untagged line table + read-ahead
  // ------------------------------------------------------------------
  logic                    line_taken_q;
  logic [G6LCCfg.VLEN-1:0] line_target_q;

  if (NENT > 0) begin : gen_line_table
    // {taken, target} per entry; index = block address bits above the block
    // offset. When HypCfg.FeNextlineTagged is set, each entry also carries a
    // LTAG_W-bit PC tag and SUB_W-bit CF start halfword offset verified at the
    // read-ahead register edge so intra-block forward jumps and mid-block
    // entries past an earlier CF fall through cleanly instead of self-looping.
    localparam int unsigned LTAG_W = 24;
    localparam int unsigned SUB_W  = (BLOCK_W > 1) ? (BLOCK_W - 1) : 1;
    logic [NENT-1:0]                   ltaken_q;
    logic [NENT-1:0][1:0]              lconf_q;
    logic [NENT-1:0][G6LCCfg.VLEN-1:0] ltarget_q;
    logic [NENT-1:0][LTAG_W-1:0]       ltag_q;
    logic [NENT-1:0][SUB_W-1:0]        lsub_q;
    logic [LIDX_W-1:0]                 rd_idx, wr_idx;
    logic [LTAG_W-1:0]                 rd_tag, wr_tag, red_tag, cursor_tag;
    logic [SUB_W-1:0]                  rd_sub, wr_sub;

    assign wr_idx     = train_pc_i[BLOCK_W +: LIDX_W];
    assign wr_tag     = train_pc_i[(BLOCK_W + LIDX_W) +: LTAG_W];
    assign wr_sub     = (BLOCK_W > 1) ? train_pc_i[BLOCK_W-1:1] : '0;
    assign red_tag    = red_pc_i[(BLOCK_W + LIDX_W) +: LTAG_W];
    assign cursor_tag = cursor[(BLOCK_W + LIDX_W) +: LTAG_W];

    always_comb begin
      if (red_valid_i) begin
        rd_idx = red_step_i ? red_pc_i[BLOCK_W +: LIDX_W] + LIDX_W'(1)
                            : red_pc_i[BLOCK_W +: LIDX_W];
        rd_tag = (red_step_i && (&red_pc_i[BLOCK_W +: LIDX_W]))
                 ? (red_tag + LTAG_W'(1)) : red_tag;
        rd_sub = (red_step_i || (BLOCK_W <= 1)) ? '0 : red_pc_i[BLOCK_W-1:1];
      end else if (hold_i) begin
        rd_idx = hold_pc_i[BLOCK_W +: LIDX_W];
        rd_tag = hold_pc_i[(BLOCK_W + LIDX_W) +: LTAG_W];
        rd_sub = (BLOCK_W <= 1) ? '0 : hold_pc_i[BLOCK_W-1:1];
      end else if (advance_i) begin
        rd_idx = line_taken_q ? line_target_q[BLOCK_W +: LIDX_W]
                              : cursor_idx + LIDX_W'(1);
        rd_tag = line_taken_q ? line_target_q[(BLOCK_W + LIDX_W) +: LTAG_W]
                              : ((&cursor_idx) ? (cursor_tag + LTAG_W'(1)) : cursor_tag);
        rd_sub = (line_taken_q && (BLOCK_W > 1)) ? line_target_q[BLOCK_W-1:1] : '0;
      end else begin
        rd_idx = cursor_idx;
        rd_tag = cursor_tag;
        rd_sub = (BLOCK_W <= 1) ? '0 : cursor[BLOCK_W-1:1];
      end
    end

    // Read one cycle ahead: the lookup of npc_d registers as the guess that
    // steers the address AFTER next — the index add/mux is off the kernel.
    localparam int unsigned GRP_SHIFT = (LIDX_W >= 4) ? 4 : LIDX_W;
    localparam int unsigned GRP_SIZE  = 1 << GRP_SHIFT;
    localparam int unsigned NR_GRPS   = (NENT + GRP_SIZE - 1) / GRP_SIZE;

    logic [NR_GRPS-1:0]                    rd_grp_taken;
    logic [NR_GRPS-1:0][LTAG_W-1:0]        rd_grp_tag;
    logic [NR_GRPS-1:0][SUB_W-1:0]         rd_grp_sub;
    logic [NR_GRPS-1:0][G6LCCfg.VLEN-1:0]  rd_grp_target;

    // Decode low 4 index bits once into 4 sub-copies (4 groups per copy = 16
    // loads instead of 256 loads on rd_idx[3:0]).
    localparam int unsigned NR_SUB = (NR_GRPS + 3) / 4;
    logic [NR_SUB-1:0][GRP_SIZE-1:0] lo_dec_sub;
    for (genvar sb = 0; sb < NR_SUB; sb++) begin : gen_lo_sub
      logic [GRP_SHIFT-1:0] lo_idx_sb;
      assign lo_idx_sb = rd_idx[GRP_SHIFT-1:0];
      for (genvar m = 0; m < GRP_SIZE; m++) begin : gen_lo_m
        assign lo_dec_sub[sb][m] = (lo_idx_sb == GRP_SHIFT'(m));
      end
    end

    for (genvar g = 0; g < NR_GRPS; g++) begin : gen_rd_grp
      logic [15:0]                   m_taken16;
      logic [15:0][LTAG_W-1:0]       m_tag16;
      logic [15:0][SUB_W-1:0]        m_sub16;
      logic [15:0][G6LCCfg.VLEN-1:0] m_tgt16;
      logic [3:0]                    t4;
      logic [3:0][LTAG_W-1:0]        g4;
      logic [3:0][SUB_W-1:0]         s4;
      logic [3:0][G6LCCfg.VLEN-1:0]  p4;
      for (genvar m = 0; m < 16; m++) begin : gen_m16
        if ((m < GRP_SIZE) && (g * GRP_SIZE + m < NENT)) begin : gen_live
          logic msel_tk, msel_tg, msel_ts, msel_tp;
          assign msel_tk      = lo_dec_sub[g / 4][m];
          assign msel_tg      = lo_dec_sub[g / 4][m];
          assign msel_ts      = lo_dec_sub[g / 4][m];
          assign msel_tp      = lo_dec_sub[g / 4][m];
          assign m_taken16[m] = msel_tk & (HypCfg.FeNextlineTagged ? lconf_q[g*GRP_SIZE+m][1]
                                                                   : ltaken_q[g*GRP_SIZE+m]);
          assign m_tag16[m]   = {LTAG_W{msel_tg}} & ltag_q[g*GRP_SIZE+m];
          assign m_sub16[m]   = {SUB_W{msel_ts}}  & lsub_q[g*GRP_SIZE+m];
          assign m_tgt16[m]   = {G6LCCfg.VLEN{msel_tp}} & ltarget_q[g*GRP_SIZE+m];
        end else begin : gen_pad
          assign m_taken16[m] = 1'b0;
          assign m_tag16[m]   = '0;
          assign m_sub16[m]   = '0;
          assign m_tgt16[m]   = '0;
        end
      end
      for (genvar q = 0; q < 4; q++) begin : gen_q
        assign t4[q] = (m_taken16[4*q] | m_taken16[4*q+1]) | (m_taken16[4*q+2] | m_taken16[4*q+3]);
        assign g4[q] = (m_tag16[4*q]   | m_tag16[4*q+1])   | (m_tag16[4*q+2]   | m_tag16[4*q+3]);
        assign s4[q] = (m_sub16[4*q]   | m_sub16[4*q+1])   | (m_sub16[4*q+2]   | m_sub16[4*q+3]);
        assign p4[q] = (m_tgt16[4*q]   | m_tgt16[4*q+1])   | (m_tgt16[4*q+2]   | m_tgt16[4*q+3]);
      end
      assign rd_grp_taken[g]  = (t4[0] | t4[1]) | (t4[2] | t4[3]);
      assign rd_grp_tag[g]    = (g4[0] | g4[1]) | (g4[2] | g4[3]);
      assign rd_grp_sub[g]    = (s4[0] | s4[1]) | (s4[2] | s4[3]);
      assign rd_grp_target[g] = (p4[0] | p4[1]) | (p4[2] | p4[3]);
    end

    logic                    rd_sel_taken;
    logic [LTAG_W-1:0]       rd_sel_tag;
    logic [SUB_W-1:0]        rd_sel_sub;
    logic [G6LCCfg.VLEN-1:0] rd_sel_target;
    if (NR_GRPS > 1) begin : gen_rd_hi
      localparam int unsigned HI_W   = LIDX_W - GRP_SHIFT;
      localparam int unsigned HI_PAD = 1 << HI_W;
      localparam int unsigned HTREE  = (HI_PAD <= 16) ? 16 : HI_PAD;
      logic [HI_W-1:0]                     hi_idx;
      logic [HTREE-1:0]                    h_taken;
      logic [HTREE-1:0][LTAG_W-1:0]        h_tag;
      logic [HTREE-1:0][SUB_W-1:0]         h_sub;
      logic [HTREE-1:0][G6LCCfg.VLEN-1:0]  h_tgt;
      assign hi_idx = rd_idx[LIDX_W-1:GRP_SHIFT];
      for (genvar g = 0; g < HTREE; g++) begin : gen_hg
        if (g < NR_GRPS) begin : gen_hlive
          logic hsel_tk, hsel_tg, hsel_ts, hsel_tp;
          assign hsel_tk    = (hi_idx == HI_W'(g));
          assign hsel_tg    = (hi_idx == HI_W'(g));
          assign hsel_ts    = (hi_idx == HI_W'(g));
          assign hsel_tp    = (hi_idx == HI_W'(g));
          assign h_taken[g] = hsel_tk & rd_grp_taken[g];
          assign h_tag[g]   = {LTAG_W{hsel_tg}} & rd_grp_tag[g];
          assign h_sub[g]   = {SUB_W{hsel_ts}}  & rd_grp_sub[g];
          assign h_tgt[g]   = {G6LCCfg.VLEN{hsel_tp}} & rd_grp_target[g];
        end else begin : gen_hpad
          assign h_taken[g] = 1'b0;
          assign h_tag[g]   = '0;
          assign h_sub[g]   = '0;
          assign h_tgt[g]   = '0;
        end
      end
      logic [3:0]                   ht4;
      logic [3:0][LTAG_W-1:0]       hg4;
      logic [3:0][SUB_W-1:0]        hs4;
      logic [3:0][G6LCCfg.VLEN-1:0] hp4;
      for (genvar q = 0; q < 4; q++) begin : gen_hq
        assign ht4[q] = (h_taken[4*q] | h_taken[4*q+1]) | (h_taken[4*q+2] | h_taken[4*q+3]);
        assign hg4[q] = (h_tag[4*q]   | h_tag[4*q+1])   | (h_tag[4*q+2]   | h_tag[4*q+3]);
        assign hs4[q] = (h_sub[4*q]   | h_sub[4*q+1])   | (h_sub[4*q+2]   | h_sub[4*q+3]);
        assign hp4[q] = (h_tgt[4*q]   | h_tgt[4*q+1])   | (h_tgt[4*q+2]   | h_tgt[4*q+3]);
      end
      assign rd_sel_taken  = (ht4[0] | ht4[1]) | (ht4[2] | ht4[3]);
      assign rd_sel_tag    = (hg4[0] | hg4[1]) | (hg4[2] | hg4[3]);
      assign rd_sel_sub    = (hs4[0] | hs4[1]) | (hs4[2] | hs4[3]);
      assign rd_sel_target = (hp4[0] | hp4[1]) | (hp4[2] | hp4[3]);
    end else begin : gen_rd_hi1
      assign rd_sel_taken  = rd_grp_taken[0];
      assign rd_sel_tag    = rd_grp_tag[0];
      assign rd_sel_sub    = rd_grp_sub[0];
      assign rd_sel_target = rd_grp_target[0];
    end

    logic rd_tag_eq, rd_sub_ok;
    assign rd_tag_eq = (rd_sel_tag[11:0]  == rd_tag[11:0]) &&
                       (rd_sel_tag[23:12] == rd_tag[23:12]);
    assign rd_sub_ok = (rd_sub <= rd_sel_sub);

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        line_taken_q  <= 1'b0;
        line_target_q <= '0;
      end else if (flush_i || red_valid_i) begin
        line_taken_q  <= 1'b0;
      end else begin
        line_taken_q  <= rd_sel_taken && (!HypCfg.FeNextlineTagged || (rd_tag_eq && rd_sub_ok));
        line_target_q <= rd_sel_target;
      end
    end

    logic clear_line_tbl;
`ifdef G6LC_MUT_FE_NL_FLUSH_WIPE
    assign clear_line_tbl = flush_i;
`else
    assign clear_line_tbl = flush_bp_i;
`endif

    logic train_qual_taken;
    assign train_qual_taken = train_taken_i & train_tagdom_i;

    for (genvar e = 0; e < NENT; e++) begin : gen_line_row
      logic        row_sel, tag_eq, tgt_eq;
      logic        ctrl_we, pay_we, sub_we;
      logic [1:0]  conf_inc, conf_dec, conf_nt, conf_next;
      logic        taken_next;

      assign row_sel = train_valid_i && (wr_idx == LIDX_W'(e));
      assign tag_eq  = (ltag_q[e][11:0]  == wr_tag[11:0]) &&
                       (ltag_q[e][23:12] == wr_tag[23:12]);
      if (G6LCCfg.VLEN == 64) begin : gen_tgt64
        assign tgt_eq = (ltarget_q[e][15:0]  == train_target_i[15:0])  &&
                        (ltarget_q[e][31:16] == train_target_i[31:16]) &&
                        (ltarget_q[e][47:32] == train_target_i[47:32]) &&
                        (ltarget_q[e][63:48] == train_target_i[63:48]);
      end else begin : gen_tgtn
        assign tgt_eq = (ltarget_q[e] == train_target_i);
      end

      assign conf_inc = {(lconf_q[e][1] | lconf_q[e][0]), (lconf_q[e][1] | ~lconf_q[e][0])};
      assign conf_dec = {(lconf_q[e][1] & lconf_q[e][0]), (~lconf_q[e][0])};
      assign conf_nt  = (train_uncond_i || (lconf_q[e] == 2'b00)) ? 2'b00 : conf_dec;

      if (!HypCfg.FeNextlineTagged) begin : gen_untagged_row
        assign ctrl_we    = row_sel;
        assign pay_we     = row_sel;
        assign sub_we     = row_sel;
        assign conf_next  = lconf_q[e];
        assign taken_next = train_qual_taken;
      end else begin : gen_tagged_row
        assign ctrl_we = row_sel && (train_qual_taken || tag_eq);
        assign pay_we  = row_sel && train_qual_taken &&
                         (train_uncond_i || (!(tag_eq && tgt_eq) && !lconf_q[e][1]));
        assign sub_we  = row_sel && train_qual_taken &&
                         (train_uncond_i || (tag_eq && tgt_eq) || !lconf_q[e][1]);
        assign conf_next = train_qual_taken
                         ? (train_uncond_i    ? 2'b11
                            : (tag_eq & tgt_eq) ? conf_inc
                            : !lconf_q[e][1]    ? 2'b01
                            :                     conf_dec)
                         : conf_nt;
        assign taken_next = conf_next[1];
      end

      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          ltaken_q[e] <= 1'b0;
          lconf_q[e]  <= 2'b00;
        end else if (clear_line_tbl) begin
          ltaken_q[e] <= 1'b0;
          lconf_q[e]  <= 2'b00;
        end else if (ctrl_we) begin
          ltaken_q[e] <= taken_next;
          lconf_q[e]  <= conf_next;
        end
      end

      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          ltarget_q[e] <= '0;
          ltag_q[e]    <= '0;
        end else if (pay_we) begin
          ltarget_q[e] <= train_target_i;
          ltag_q[e]    <= wr_tag;
        end
      end

      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          lsub_q[e] <= '1;
        end else if (sub_we) begin
          lsub_q[e] <= wr_sub;
        end
      end
    end
  end else begin : gen_no_line_table
    // FeNextlineUntagged=0: sequential-only kernel (reference order)
    assign line_taken_q  = 1'b0;
    assign line_target_q = '0;
  end

  // ------------------------------------------------------------------
  // The kernel
  // ------------------------------------------------------------------
  always_comb begin : npc_select
    if (red_valid_i)      npc_d = red_step_i ? next_block(red_pc_i) : red_pc_i;
    // re-present the redirect target until its block has been registered
    else if (hold_i)      npc_d = hold_pc_i;
    else if (advance_i)   npc_d = line_taken_q ? line_target_q
                                               : next_block(cursor);
    else                  npc_d = cursor;
  end

  // The block presented to the I$/FTQ this cycle.
  assign fetch_address_o = red_valid_i ? red_pc_i
                         : hold_i      ? hold_pc_i
                         :               cursor;

  assign npc_o        = cursor;
  assign npc_d_o      = npc_d;
  assign line_taken_o = line_taken_q;
  assign line_target_o = line_target_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      npc_q          <= '0;
      npc_rst_load_q <= 1'b1;
    end else begin
      npc_q          <= npc_d;
      npc_rst_load_q <= 1'b0;
    end
  end

  // svt-stage: end NL
  // svt-stage: class NL decision
  // svt-stage: absorb NL by=read-ahead cond="line table read one cycle ahead; redirect record applies next cycle"
endmodule
