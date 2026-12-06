// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// U6.2 snoop filter — tracks which core(s) may hold a line so write-invalidate
// only hits owners. Contention opt: avoid broadcast when SF is precise.
//
// NR_CORES: 1..G6LC_MAX_CORES. Presence is an NR_CORES-bit vector per entry.
// When Enable=0 or NR_CORES==1 the filter is identity (always "maybe all").
//
// Replacement: random/round-robin on conflict; over-approx on capacity miss
// (report present_all) so correctness is preserved (extra snoops only).

module g6lc_snoop_filter
  import g6lc_coherence_pkg::*;
  import config_pkg::*;
#(
    parameter bit          Enable      = 1'b1,
    parameter int unsigned NR_CORES    = 1,
    parameter int unsigned NR_ENTRIES  = COH_DEFAULT_SF_ENTRIES,
    parameter int unsigned LINE_BYTES  = COH_DEFAULT_LINE_BYTES,
    parameter int unsigned ADDR_WIDTH  = 64
) (
    input  logic clk_i,
    input  logic rst_ni,
    // Allocate / update: core fetched or wrote a line into its L1
    input  logic                       alloc_valid_i,
    input  logic [ADDR_WIDTH-1:0]      alloc_addr_i,
    input  logic [$clog2(NR_CORES > 1 ? NR_CORES : 2)-1:0] alloc_core_i,
    // Clear presence for a core (local eviction / full flush)
    input  logic                       clear_valid_i,
    input  logic [ADDR_WIDTH-1:0]      clear_addr_i,
    input  logic [$clog2(NR_CORES > 1 ? NR_CORES : 2)-1:0] clear_core_i,
    input  logic                       clear_all_i,  // full SF wipe (global fence)
    // Delivered invalidations (hub -> core c handshake). The entry for the
    // line loses core c; inv_clear_all_i[c] (an all_ways D$ invalidation)
    // removes core c from every entry. Sound: a core handed an invalidation
    // of a line no longer holds it once it applies it, and the hub holds the
    // delivery back while a fill of that line for that core is in flight
    // (inv_fill_hold), so the fill is invalidated after it lands.
    input  logic [NR_CORES-1:0]                 inv_clear_valid_i,
    input  logic [NR_CORES-1:0]                 inv_clear_all_i,
    input  logic [NR_CORES-1:0][ADDR_WIDTH-1:0] inv_clear_addr_i,
    // Lookup: which cores might hold this line?
    input  logic                       lookup_valid_i,
    input  logic [ADDR_WIDTH-1:0]      lookup_addr_i,
    output logic [NR_CORES-1:0]        present_o,     // bit i set ⇒ core i may hold
    output logic                       lookup_hit_o,  // SF entry found
    output logic                       overapprox_o   // capacity miss → present_all
);

  localparam int unsigned NC     = (NR_CORES < 1) ? 1 : NR_CORES;
  localparam int unsigned NE     = (NR_ENTRIES < 1) ? 1 : NR_ENTRIES;
  localparam int unsigned IDX_W  = (NE <= 1) ? 1 : $clog2(NE);
  localparam int unsigned OFF    = $clog2(LINE_BYTES);
  localparam int unsigned TAG_W  = (ADDR_WIDTH > OFF + IDX_W) ? (ADDR_WIDTH - OFF - IDX_W) : 1;
  localparam int unsigned CID_W  = (NC <= 1) ? 1 : $clog2(NC);

  typedef struct packed {
    logic            valid;
    logic [TAG_W-1:0] tag;
    logic [NC-1:0]   present;
  } sf_entry_t;

  if (!Enable || NC <= 1) begin : gen_identity
    

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_snoop_filter  region=6083  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: mem_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to mem_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     mem_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node21341 c=3.50 slack=0.00 */
//     /* node21342 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
assign present_o    = {NC{1'b1}};
    assign lookup_hit_o = 1'b0;
    assign overapprox_o = 1'b1;
  end else begin : gen_sf

    //  Direct-mapped: every access is mem_q[idx_of(addr)], so there is no way
    //  selection and therefore no replacement policy. A `rr_q` counter used to be
    //  incremented on every install and read by nothing -- dead state that also
    //  advertised a round-robin victim choice this structure does not have, which
    //  is misleading for anyone planning displacement handling: there is no victim
    //  to select, an install simply overwrites whatever shares the index.
    sf_entry_t [NE-1:0] mem_q;

    function automatic logic [IDX_W-1:0] idx_of(input logic [ADDR_WIDTH-1:0] a);
      return a[OFF +: IDX_W];
    endfunction
    function automatic logic [TAG_W-1:0] tag_of(input logic [ADDR_WIDTH-1:0] a);
      return a[ADDR_WIDTH-1 -: TAG_W];
    endfunction

    localparam int unsigned TAG_CHUNKS = (TAG_W + 15) / 16;

    logic [IDX_W-1:0] lu_idx, al_idx, cl_idx;
    logic [TAG_W-1:0] lu_tag, al_tag, cl_tag;

    assign lu_idx = lookup_addr_i[OFF +: IDX_W];
    assign lu_tag = lookup_addr_i[ADDR_WIDTH-1 -: TAG_W];
    assign al_idx = alloc_addr_i[OFF +: IDX_W];
    assign al_tag = alloc_addr_i[ADDR_WIDTH-1 -: TAG_W];
    assign cl_idx = clear_addr_i[OFF +: IDX_W];
    assign cl_tag = clear_addr_i[ADDR_WIDTH-1 -: TAG_W];

    // Parallel 16-bit chunk tag equality for lookup, alloc, clear, and inv_clear
    sf_entry_t lu_ent, al_ent, cl_ent;
    assign lu_ent = mem_q[lu_idx];
    assign al_ent = mem_q[al_idx];
    assign cl_ent = mem_q[cl_idx];

    logic [TAG_CHUNKS-1:0] lu_eq_c, al_eq_c, cl_eq_c, alcl_eq_c;
    for (genvar gc = 0; gc < TAG_CHUNKS; gc++) begin : gen_teq
      localparam int unsigned LO = gc * 16;
      localparam int unsigned HI = ((LO + 15) < TAG_W) ? (LO + 15) : (TAG_W - 1);
      assign lu_eq_c[gc]   = (lu_ent.tag[HI:LO] == lu_tag[HI:LO]);
      assign al_eq_c[gc]   = (al_ent.tag[HI:LO] == al_tag[HI:LO]);
      assign cl_eq_c[gc]   = (cl_ent.tag[HI:LO] == cl_tag[HI:LO]);
      assign alcl_eq_c[gc] = (al_tag[HI:LO]     == cl_tag[HI:LO]);
    end

    wire lu_hit     = lookup_valid_i && lu_ent.valid && (&lu_eq_c);
    wire al_hit     = al_ent.valid && (&al_eq_c);
    wire al_cl_same = alloc_valid_i && !al_hit && (cl_idx == al_idx);
    wire cl_match   = al_cl_same ? (&alcl_eq_c) : (cl_ent.valid && (&cl_eq_c));

    // Combinational lookup
    assign present_o    = lu_hit ? lu_ent.present : {NC{1'b1}};
    assign lookup_hit_o = lu_hit;
    assign overapprox_o = !lu_hit;

    // Pre-decode per-core inv_clear index & tag match in parallel
    logic [NC-1:0][IDX_W-1:0] inv_idx_v;
    logic [NC-1:0]            inv_hit_v;
    for (genvar c = 0; c < NC; c++) begin : gen_inv_dec
      logic [IDX_W-1:0] ci;
      logic [TAG_W-1:0] ct;
      logic [TAG_CHUNKS-1:0] ieq;
      assign ci = inv_clear_addr_i[c][OFF +: IDX_W];
      assign ct = inv_clear_addr_i[c][ADDR_WIDTH-1 -: TAG_W];
      for (genvar gc = 0; gc < TAG_CHUNKS; gc++) begin : gen_ieq
        localparam int unsigned LO = gc * 16;
        localparam int unsigned HI = ((LO + 15) < TAG_W) ? (LO + 15) : (TAG_W - 1);
        assign ieq[gc] = (mem_q[ci].tag[HI:LO] == ct[HI:LO]);
      end
      assign inv_idx_v[c] = ci;
      assign inv_hit_v[c] = inv_clear_valid_i[c] && !inv_clear_all_i[c] && mem_q[ci].valid && (&ieq);
    end

    wire [NC-1:0] alloc_core_oh = (NC'(1'b1) << alloc_core_i);
    wire [NC-1:0] clear_core_oh = (NC'(1'b1) << clear_core_i);

    // Row-local per-entry always_ff (A135: eliminates monolithic mem_d = mem_q
    // and nested for(c)/for(i) loops while preserving exact priority:
    // clear_all > inv_clear > alloc > clear).
    for (genvar gi = 0; gi < NE; gi++) begin : gen_sf_ent
      logic [NC-1:0] inv_clr_mask;
      for (genvar c = 0; c < NC; c++) begin : gen_icm
        assign inv_clr_mask[c] = inv_clear_valid_i[c] &&
            (inv_clear_all_i[c] || (inv_hit_v[c] && (inv_idx_v[c] == IDX_W'(gi))));
      end
      wire is_al_row = alloc_valid_i && (al_idx == IDX_W'(gi));
      wire is_cl_row = clear_valid_i && cl_match && (cl_idx == IDX_W'(gi));

      wire [NC-1:0] pres_after_inv = mem_q[gi].present & ~inv_clr_mask;
      wire [NC-1:0] pres_after_al  = is_al_row
          ? (al_hit ? (pres_after_inv | alloc_core_oh)
                    : ((al_ent.valid ? {NC{1'b1}} : '0) | alloc_core_oh))
          : pres_after_inv;
      wire [NC-1:0] pres_next      = is_cl_row ? (pres_after_al & ~clear_core_oh) : pres_after_al;

      always_ff @(posedge clk_i or negedge rst_ni) begin : p_sf_row
        if (!rst_ni) begin
          mem_q[gi] <= '0;
        end else if (clear_all_i) begin
          mem_q[gi].valid <= 1'b0;
        end else begin
          if (is_al_row && !al_hit) begin
            mem_q[gi].valid <= 1'b1;
            mem_q[gi].tag   <= al_tag;
          end
          mem_q[gi].present <= pres_next;
        end
      end
    end

  end

endmodule
