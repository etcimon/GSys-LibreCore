// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Versions of this file released before 2026-08-05 were additionally available
// under Apache-2.0 WITH SHL-2.1; that grant is irrevocable for those versions.
//
// U1: one TAGE tagged component — tag + 3-bit ctr + useful bit.
// Small tables use flops (FPGA-friendly and small); sizing is G6LCCfg-driven.
// Allocation / useful decay live in the update path only.
//
// Part III-3a: USE_SRAM moves the {tag,ctr} payload into banked tc_sram macros
// (one bank per lookup port, writes mirrored) once NR_ENTRIES is large enough
// that a flat flop array is area/prohibitive. valid/u stay as compact flop
// vectors so flush_i and decay_useful_i remain exact single-cycle clears. The
// update read-modify-write uses a dedicated shadow read port plus a write port
// on each bank, so a hit update lands on the same edge the flop array would —
// bit-identical timing to the USE_SRAM=0 path, no write-to-read bypass needed.

module g6lc_bp_tage_table
  import g6lc_core_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter int unsigned NR_ENTRIES = 64,
    parameter int unsigned TAG_BITS   = 8,
    parameter int unsigned IDX_BITS   = 6,
    parameter int unsigned NR_LOOKUPS = 1,
    // Server tables (NR_ENTRIES >= 512) map the {tag,ctr} payload to tc_sram.
    parameter bit          USE_SRAM   = (NR_ENTRIES >= 512)
) (
    input  logic                   clk_i,
    input  logic                   rst_ni,
    input  logic                   flush_i,
    // Lookup (one read port per fetch slot)
    input  logic [NR_LOOKUPS-1:0][IDX_BITS-1:0] index_i,
    input  logic [NR_LOOKUPS-1:0][TAG_BITS-1:0] tag_i,
    output logic [NR_LOOKUPS-1:0]               hit_o,
    output logic [NR_LOOKUPS-1:0]               taken_o,
    output logic [NR_LOOKUPS-1:0][2:0]          ctr_o,
    output logic [NR_LOOKUPS-1:0]               useful_o,
    // Update / allocate
    input  logic                   update_valid_i,
    input  logic [IDX_BITS-1:0]    update_index_i,
    input  logic [TAG_BITS-1:0]    update_tag_i,
    input  logic                   update_taken_i,
    input  logic                   update_alloc_i,   // allocate this entry
    input  logic                   update_weak_i,    // ctr was weak provider
    input  logic                   decay_useful_i    // periodic u-bit clear
);

  typedef struct packed {
    logic                valid;
    logic [TAG_BITS-1:0] tag;
    logic [2:0]          ctr;  // 0..7, taken if >= 4
    logic                u;    // useful
  } entry_t;

  if (USE_SRAM) begin : gen_sram
    // ------------------------------------------------------------------
    // SRAM-backed storage. Each bank holds {tag,ctr} for every entry; the
    // per-entry valid and useful bits stay in flop vectors so a flush or a
    // decay clears them in exactly one cycle. Port roles per bank:
    //   [0] lookup read   (index_i[l],  req=1,          we=0)
    //   [1] update read   (update_index, req=update_valid, we=0) -> RMW old
    //   [2] update write  (update_index, req/we=upd_we) -> mirrored
    // The update write data is computed once (bank 0's shadow read) and
    // broadcast to every bank so all NR_LOOKUPS arrays stay identical.
    // ------------------------------------------------------------------
    localparam int unsigned SW  = TAG_BITS + 3;                 // {tag,ctr}
    localparam int unsigned SB  = (SW + 7) / 8;                 // byte enables
    localparam int unsigned SAP = 3;                            // ports / bank
    localparam int unsigned SAW = (NR_ENTRIES > 1) ? $clog2(NR_ENTRIES) : 1;

    logic [NR_ENTRIES-1:0] valid_q, valid_d;
    logic [NR_ENTRIES-1:0] u_q,     u_d;

    logic [NR_LOOKUPS-1:0][SAP-1:0][SW-1:0] sram_rd;
    logic [NR_LOOKUPS-1:0][SAP-1:0]         sram_req, sram_we;
    logic [NR_LOOKUPS-1:0][SAP-1:0][SAW-1:0] sram_addr;
    logic [NR_LOOKUPS-1:0][SAP-1:0][SW-1:0] sram_wdata;
    logic [NR_LOOKUPS-1:0][SAP-1:0][SB-1:0] sram_be;

    // ---- update read-modify-write (computed once, broadcast) ----
    logic [SW-1:0]        upd_wdata;
    logic [2:0]           upd_ctr_next;
    logic                 upd_we;
    logic [TAG_BITS-1:0]  upd_tag_old;
    logic [2:0]           upd_ctr_old;
    logic                 upd_tag_match, upd_hit;

    assign upd_tag_old   = sram_rd[0][1][SW-1:3];
    assign upd_ctr_old   = sram_rd[0][1][2:0];
    assign upd_tag_match = (upd_tag_old == update_tag_i);
    assign upd_hit       = update_valid_i && !update_alloc_i &&
                           valid_q[SAW'(update_index_i)] && upd_tag_match;
    assign upd_we        = update_valid_i && !flush_i &&
                           (update_alloc_i || upd_hit);

    always_comb begin
      if (update_alloc_i) begin
        upd_ctr_next = update_taken_i ? 3'b100 : 3'b011;
      end else if (upd_hit) begin
        if (update_taken_i) begin
          upd_ctr_next = (upd_ctr_old == 3'b111) ? 3'b111 : upd_ctr_old + 3'b001;
        end else begin
          upd_ctr_next = (upd_ctr_old == 3'b000) ? 3'b000 : upd_ctr_old - 3'b001;
        end
      end else begin
        upd_ctr_next = '0;
      end
    end
    assign upd_wdata = {update_tag_i, upd_ctr_next};

    // ---- per-entry valid / useful next-state (row-local, flop vectors) ----
    always_comb begin
      valid_d = valid_q;
      u_d     = u_q;
      for (int unsigned row = 0; row < NR_ENTRIES; row++) begin
        if (update_valid_i && (update_index_i == IDX_BITS'(row))) begin
          if (update_alloc_i) begin
            valid_d[row] = 1'b1;
            u_d[row]     = 1'b0;
          end else if (valid_q[row] && upd_tag_match) begin
            if (update_weak_i) u_d[row] = 1'b1;
          end
        end
      end
      if (decay_useful_i) u_d = '0;
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        valid_q <= '0;
        u_q     <= '0;
      end else if (flush_i) begin
        valid_q <= '0;
        u_q     <= '0;
      end else begin
        valid_q <= valid_d;
        u_q     <= u_d;
      end
    end

    // ---- banked SRAM: one bank per lookup port, mirrored writes ----
    for (genvar b = 0; b < NR_LOOKUPS; b++) begin : gen_bank
      assign sram_req[b][0]   = 1'b1;                 // lookup read
      assign sram_req[b][1]   = update_valid_i;       // update shadow read
      assign sram_req[b][2]   = upd_we;               // update write
      assign sram_we[b][0]    = 1'b0;
      assign sram_we[b][1]    = 1'b0;
      assign sram_we[b][2]    = upd_we;
      assign sram_addr[b][0]  = SAW'(index_i[b]);
      assign sram_addr[b][1]  = SAW'(update_index_i);
      assign sram_addr[b][2]  = SAW'(update_index_i);
      assign sram_wdata[b][0] = '0;
      assign sram_wdata[b][1] = '0;
      assign sram_wdata[b][2] = upd_wdata;
      assign sram_be[b][0]    = '0;
      assign sram_be[b][1]    = '0;
      assign sram_be[b][2]    = {SB{1'b1}};

      tc_sram #(
        .NumWords  (NR_ENTRIES),
        .DataWidth (SW),
        .ByteWidth (8),
        .NumPorts  (SAP),
        .Latency   (0),
        .SimInit   ("zeros"),
        .PrintSimCfg(1'b0)
      ) i_sram (
        .clk_i,
        .rst_ni,
        .req_i   (sram_req[b]),
        .we_i    (sram_we[b]),
        .addr_i  (sram_addr[b]),
        .wdata_i (sram_wdata[b]),
        .be_i    (sram_be[b]),
        .rdata_o (sram_rd[b])
      );

      // Lookup b reads bank b port 0 -> {tag,ctr}; valid/u from flop vectors.
      assign hit_o[b]    = valid_q[SAW'(index_i[b])] &&
                           (sram_rd[b][0][SW-1:3] == tag_i[b]);
      assign taken_o[b]  = sram_rd[b][0][2];
      assign ctr_o[b]    = sram_rd[b][0][2:0];
      assign useful_o[b] = u_q[SAW'(index_i[b])];
    end
  end else begin : gen_flop
    // ------------------------------------------------------------------
    // Flop array (USE_SRAM=0): unchanged small-table implementation.
    // ------------------------------------------------------------------
    entry_t [NR_ENTRIES-1:0] mem_d, mem_q;

    // Flop array: each fetch slot gets an independent combinational read.
    for (genvar l = 0; l < NR_LOOKUPS; l++) begin : gen_lookup
      entry_t rd;


  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_bp_tage_table  region=3620  makespan=4.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: mem_q  ready_cycle=1  ready_fo4=4.500  OpenSTA: report_timing -from clk_i -to mem_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     mem_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node13211 c=3.50 slack=1.00 */
//     /* node13212 c=4.50 slack=0.00 */
//     /* node13213 c=4.50 slack=0.00 */
//     /* node13214 c=4.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// sv-timing: origin emit/core-8fo4/corrected\_prepared\0161\g6lc_bp_tage_table.sv:1:1 edit=0
  // prepared from <src>/core/frontend/g6lc_bp_tage_table.sv; see svt_pragma_preprocess.json
  // END sv-timing auto-correct (balance_mux rewrite)
assign rd         = mem_q[index_i[l]];
      assign hit_o[l]   = rd.valid && (rd.tag == tag_i[l]);
      assign taken_o[l] = rd.ctr[2];
      assign ctr_o[l]   = rd.ctr;
      assign useful_o[l] = rd.u;
    end

    always_comb begin
      mem_d = mem_q;
      // A147: row-local training (the A134/A135 pattern, applied by sv-timing's
      // initial-IR preprocessor before correction): each row computes its own
      // update from its registered entry and the row selected by
      // update_index_i takes it — no indexed read -> counter -> indexed
      // write-decode chain. Exact for any NR_ENTRIES <= 2**IDX_BITS (an
      // out-of-range index writes no row in either form).
      // svt-pipe: row-local-applied train rows=NR_ENTRIES index=update_index_i
      for (int unsigned __svt_row_train = 0; __svt_row_train < NR_ENTRIES; __svt_row_train++) begin
if (32'(update_index_i) == __svt_row_train) begin
if (update_valid_i) begin
        if (update_alloc_i) begin
          mem_d[__svt_row_train].valid = 1'b1;
          mem_d[__svt_row_train].tag   = update_tag_i;
          mem_d[__svt_row_train].ctr   = update_taken_i ? 3'b100 : 3'b011;
          mem_d[__svt_row_train].u     = 1'b0;
        end else if (mem_q[__svt_row_train].valid &&
                     mem_q[__svt_row_train].tag == update_tag_i) begin
          // Hit update: saturating 3-bit counter
          if (update_taken_i) begin
            if (mem_q[__svt_row_train].ctr != 3'b111)
              mem_d[__svt_row_train].ctr = mem_q[__svt_row_train].ctr + 3'b001;
          end else begin
            if (mem_q[__svt_row_train].ctr != 3'b000)
              mem_d[__svt_row_train].ctr = mem_q[__svt_row_train].ctr - 3'b001;
          end
          if (update_weak_i) mem_d[__svt_row_train].u = 1'b1;
        end
      end
end
end

      if (decay_useful_i) begin
        for (int unsigned i = 0; i < NR_ENTRIES; i++) mem_d[i].u = 1'b0;
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        for (int unsigned i = 0; i < NR_ENTRIES; i++) mem_q[i] <= '0;
      end else if (flush_i) begin
        for (int unsigned i = 0; i < NR_ENTRIES; i++) begin
          mem_q[i].valid <= 1'b0;
          mem_q[i].u     <= 1'b0;
        end
      end else begin
        mem_q <= mem_d;
      end
    end
  end

endmodule
