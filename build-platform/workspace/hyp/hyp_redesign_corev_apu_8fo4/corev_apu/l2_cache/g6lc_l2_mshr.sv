// hyp8 provenance: FO4-optimized (Rank-0, ALGORITHMS-EXPERTS A120/A135/A136/A140)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// U6.0/U6.2 L2 MSHR — multi-entry outstanding miss table with *line-merge*
// and *multi-waiter* support for multi-core MLP storms.
//
// FO4 redesign (0 added latency cycles, 100% cycle-exact):
//   - Replaces all 4 procedural loops (id_match, lookup CAM, alloc/free scan,
//     entry update) with parallel genvar per-entry blocks and 16-bit chunk
//     equality trees.
//   - Eliminates the A120 OneHotEncodeDecode round-trip: per-entry updates
//     consume merge_oh[i] and free_oh[i] directly instead of re-decoding
//     binary merge_idx/free_idx.

module g6lc_l2_mshr #(
    parameter int unsigned DEPTH       = 8,
    parameter int unsigned ADDR_WIDTH  = 64,
    parameter int unsigned ID_WIDTH    = 4,
    parameter int unsigned MAX_WAITERS = 4,  // multi-core same-line attach depth
    parameter int unsigned META_WIDTH  = 1
) (
    input  logic                         clk_i,
    input  logic                         rst_ni,
    input  logic                         flush_i,
    // Allocate
    input  logic                         alloc_i,
    input  logic [ADDR_WIDTH-1:0]        alloc_line_addr_i,
    input  logic [ID_WIDTH-1:0]          alloc_id_i,
    input  logic [META_WIDTH-1:0]        alloc_meta_i,
    input  logic                         alloc_is_write_i,
    input  logic [DEPTH-1:0]             merge_block_i,
    output logic                         alloc_ready_o,
    output logic                         alloc_merged_o,
    output logic [$clog2(DEPTH)-1:0]     alloc_idx_o,
    // Lookup (merge probe)
    input  logic [ADDR_WIDTH-1:0]        lookup_line_addr_i,
    output logic                         lookup_hit_o,
    output logic [$clog2(DEPTH)-1:0]     lookup_idx_o,
    output logic [DEPTH-1:0]             id_match_o,
    // Complete primary
    input  logic                         complete_i,
    input  logic [$clog2(DEPTH)-1:0]     complete_idx_i,
    output logic [ID_WIDTH-1:0]          complete_id_o,
    // Extra waiters after fill (pop one per cycle)
    output logic                         waiter_valid_o,
    output logic [ID_WIDTH-1:0]          waiter_id_o,
    output logic [META_WIDTH-1:0]        waiter_meta_o,
    input  logic                         waiter_pop_i,
    // Status
    output logic                         empty_o,
    output logic                         full_o,
    output logic                         merge_full_o,  // line hit but waiter slots full
    output logic [$clog2(DEPTH+1)-1:0]   count_o
);

  localparam int unsigned IDX_W = (DEPTH <= 1) ? 1 : $clog2(DEPTH);
  localparam int unsigned NW    = (MAX_WAITERS < 1) ? 1 : MAX_WAITERS;
  localparam int unsigned NW_W  = (NW <= 1) ? 1 : $clog2(NW + 1);
  localparam int unsigned ADDR_CHUNKS = (ADDR_WIDTH + 15) / 16;

  typedef struct packed {
    logic                          valid;
    logic [ADDR_WIDTH-1:0]         line_addr;
    logic [ID_WIDTH-1:0]           id;          // primary requester
    logic                          is_write;
    logic [NW-1:0][ID_WIDTH-1:0]   waiters;     // secondary multi-core waiters
    logic [NW-1:0][META_WIDTH-1:0] wmeta;       // payload paired 1:1 with waiters
    logic [NW_W-1:0]               nwait;       // 0..NW
  } entry_t;

  entry_t [DEPTH-1:0] mem_q;
  logic [IDX_W:0] count_q;

  // ---- Parallel genvar per-entry CAM & ID matching ----
  logic [DEPTH-1:0] lookup_cand, alloc_cand, free_cand, can_attach_v;
  logic [DEPTH-1:0] lookup_oh, merge_oh, free_oh;
  logic [DEPTH-1:0] comp_oh;

  for (genvar gi = 0; gi < DEPTH; gi++) begin : gen_entry_cam
    // Parallel 16-bit chunk equality for lookup and alloc line addresses
    logic [ADDR_CHUNKS-1:0] lkp_eq_v, alc_eq_v;
    for (genvar gc = 0; gc < ADDR_CHUNKS; gc++) begin : gen_aeq
      localparam int unsigned LO = gc * 16;
      localparam int unsigned HI = ((LO + 15) < ADDR_WIDTH) ? (LO + 15) : (ADDR_WIDTH - 1);
      assign lkp_eq_v[gc] = (mem_q[gi].line_addr[HI:LO] == lookup_line_addr_i[HI:LO]);
      assign alc_eq_v[gc] = (mem_q[gi].line_addr[HI:LO] == alloc_line_addr_i[HI:LO]);
    end

    assign comp_oh[gi]     = (IDX_W'(gi) == complete_idx_i);
    assign lookup_cand[gi] = mem_q[gi].valid && !merge_block_i[gi] && (&lkp_eq_v);
    assign alloc_cand[gi]  = mem_q[gi].valid && !merge_block_i[gi] && (&alc_eq_v);
    assign free_cand[gi]   = !mem_q[gi].valid;
    assign can_attach_v[gi] = (mem_q[gi].nwait < NW[NW_W-1:0]) ||
                              (waiter_pop_i && comp_oh[gi] && (mem_q[gi].nwait != '0));

    // Parallel per-waiter ID match
    logic [NW-1:0] w_id_hit;
    for (genvar gw = 0; gw < NW; gw++) begin : gen_wid
      assign w_id_hit[gw] = (NW_W'(gw) < mem_q[gi].nwait) && (mem_q[gi].waiters[gw] == alloc_id_i);
    end
    assign id_match_o[gi] = mem_q[gi].valid && ((mem_q[gi].id == alloc_id_i) || (|w_id_hit));

    // One-hot priority masks:
    //   free_oh:   lowest-index free slot (matches `if (!free_found)`)
    //   lookup_oh: highest-index match (matches last-iteration win)
    //   merge_oh:  highest-index match (matches last-iteration win)
    if (gi == 0) begin : gen_f0
      assign free_oh[0] = free_cand[0];
    end else begin : gen_fn
      assign free_oh[gi] = free_cand[gi] & ~(|free_cand[gi-1:0]);
    end
    if (gi == DEPTH - 1) begin : gen_mh_top
      assign lookup_oh[gi] = lookup_cand[gi];
      assign merge_oh[gi]  = alloc_cand[gi];
    end else begin : gen_mh_mid
      assign lookup_oh[gi] = lookup_cand[gi] & ~(|lookup_cand[DEPTH-1:gi+1]);
      assign merge_oh[gi]  = alloc_cand[gi]  & ~(|alloc_cand[DEPTH-1:gi+1]);
    end
  end

  logic free_found, merge_found, merge_can_attach;
  logic [IDX_W-1:0] free_idx, merge_idx;
  assign lookup_hit_o     = |lookup_cand;
  assign free_found       = |free_cand;
  assign merge_found      = |alloc_cand;
  assign merge_can_attach = |(merge_oh & can_attach_v);

  // Constant-indexed OR encoders (log-depth, zero procedural loops)
  for (genvar gb = 0; gb < IDX_W; gb++) begin : gen_idx_enc
    logic [DEPTH-1:0] lm, mm, fm;
    for (genvar gi = 0; gi < DEPTH; gi++) begin : gen_bit
      assign lm[gi] = ((gi >> gb) & 1) ? lookup_oh[gi] : 1'b0;
      assign mm[gi] = ((gi >> gb) & 1) ? merge_oh[gi]  : 1'b0;
      assign fm[gi] = ((gi >> gb) & 1) ? free_oh[gi]   : 1'b0;
    end
    assign lookup_idx_o[gb] = |lm;
    assign merge_idx[gb]    = |mm;
    assign free_idx[gb]     = |fm;
  end

  assign alloc_ready_o  = merge_found ? merge_can_attach : free_found;
  assign alloc_merged_o = alloc_i && merge_found && merge_can_attach;
  assign alloc_idx_o    = merge_found ? merge_idx : free_idx;
  assign merge_full_o   = merge_found && !merge_can_attach;
  assign empty_o        = (count_q == '0);
  assign full_o         = (count_q == DEPTH[IDX_W:0]);
  assign count_o        = count_q;
  assign complete_id_o  = mem_q[complete_idx_i].id;

  assign waiter_valid_o = mem_q[complete_idx_i].valid && (mem_q[complete_idx_i].nwait != '0);
  assign waiter_id_o    = mem_q[complete_idx_i].waiters[0];
  assign waiter_meta_o  = mem_q[complete_idx_i].wmeta[0];

  wire alloc_merge_fire = alloc_i && merge_found && merge_can_attach;
  wire alloc_new_fire   = alloc_i && free_found && !merge_found;
  wire [NW_W-1:0] comp_nwait_after = (waiter_pop_i && mem_q[complete_idx_i].valid &&
                                      (mem_q[complete_idx_i].nwait != '0))
      ? (mem_q[complete_idx_i].nwait - 1'b1)
      : mem_q[complete_idx_i].nwait;
  wire comp_will_free = complete_i && mem_q[complete_idx_i].valid &&
                        (comp_nwait_after == '0) &&
                        !(alloc_merge_fire && (|(merge_oh & comp_oh)));

  // ---- Parallel row-local per-entry updates (A120/A135: direct one-hot masks) ----
  for (genvar gi = 0; gi < DEPTH; gi++) begin : gen_entry_ff
    wire is_comp = comp_oh[gi];
    wire is_mrg  = alloc_merge_fire && merge_oh[gi];
    wire is_free = alloc_new_fire   && free_oh[gi];
    wire do_pop  = is_comp && waiter_pop_i && mem_q[gi].valid && (mem_q[gi].nwait != '0);
    wire [NW_W-1:0] nw_after_pop = do_pop ? (mem_q[gi].nwait - 1'b1) : mem_q[gi].nwait;

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_entry
      if (!rst_ni) begin
        mem_q[gi] <= '0;
      end else if (flush_i) begin
        mem_q[gi].valid <= 1'b0;
        mem_q[gi].nwait <= '0;
      end else begin
        if (do_pop) begin
          for (int unsigned w = 0; w < NW - 1; w++) begin
            mem_q[gi].waiters[w] <= mem_q[gi].waiters[w+1];
            mem_q[gi].wmeta[w]   <= mem_q[gi].wmeta[w+1];
          end
          mem_q[gi].nwait <= nw_after_pop;
        end
        if (is_mrg) begin
          mem_q[gi].waiters[nw_after_pop] <= alloc_id_i;
          mem_q[gi].wmeta[nw_after_pop]   <= alloc_meta_i;
          mem_q[gi].nwait                 <= nw_after_pop + 1'b1;
        end else if (is_free) begin
          mem_q[gi].valid     <= 1'b1;
          mem_q[gi].line_addr <= alloc_line_addr_i;
          mem_q[gi].id        <= alloc_id_i;
          mem_q[gi].is_write  <= alloc_is_write_i;
          mem_q[gi].nwait     <= '0;
        end
        if (is_comp && comp_will_free) begin
          mem_q[gi].valid <= 1'b0;
        end
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_count
    if (!rst_ni) begin
      count_q <= '0;
    end else if (flush_i) begin
      count_q <= '0;
    end else begin
      unique case ({alloc_new_fire, comp_will_free})
        2'b10:   count_q <= count_q + 1'b1;
        2'b01:   count_q <= count_q - 1'b1;
        default: count_q <= count_q;
      endcase
    end
  end

endmodule
