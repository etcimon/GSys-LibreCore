// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Coherent per-pipe 64-bit beat read cache for tile-local depth and
// blend-destination accesses (TileRcacheEn).  Each pixel pipe owns a
// strictly disjoint set of screen tiles during a draw, so no cross-pipe
// invalidation traffic exists inside a draw; flush_i clears all valid
// bits at draw/clear/fault boundaries.
//
// Two combinational read ports serve Early-Z depth (port A) and the
// RopBlendEn destination colour read (port B) without contention.  Two
// write-snoop ports (snoop0: single-beat mp_req_o writes such as late-Z
// S_ROP_LWR or legacy wq; snoop1: u_rop_wc accepted pixel writes) keep
// cached beats byte-accurate across intra-quad horizontal neighbours and
// overlapping primitives.  Any cycle where a snoop targets the same 8B
// beat suppresses the combinational hit on that beat so a reader never
// observes pre-write bytes on the snoop clock edge.
module g6lc_apu_tile_rcache #(
  parameter int unsigned Entries = 16  // power of two >= 2
) (
  input  logic        clk_i,
  input  logic        rst_ni,
  input  logic        flush_i,
  // Combinational lookup port A (Early-Z depth)
  input  logic [63:0] rd_a_addr_i,
  output logic        rd_a_hit_o,
  output logic [63:0] rd_a_data_o,
  // Combinational lookup port B (ROP blend dst colour)
  input  logic [63:0] rd_b_addr_i,
  output logic        rd_b_hit_o,
  output logic [63:0] rd_b_data_o,
  // Single-beat read response fill
  input  logic        fill_valid_i,
  input  logic [63:0] fill_addr_i,
  input  logic [63:0] fill_data_i,
  // Write-snoop port 0 (mp_req_o single-beat write): pend_i is purely
  // registered (suppresses same-beat read hits without combinational ready
  // feedback); valid_i commits the byte update inside always_ff.
  input  logic        snoop0_pend_i,
  input  logic        snoop0_valid_i,
  input  logic [63:0] snoop0_addr_i,
  input  logic [63:0] snoop0_data_i,
  input  logic [7:0]  snoop0_strb_i,
  // Write-snoop port 1 (u_rop_wc pixel write)
  input  logic        snoop1_pend_i,
  input  logic        snoop1_valid_i,
  input  logic [63:0] snoop1_addr_i,
  input  logic [63:0] snoop1_data_i,
  input  logic [7:0]  snoop1_strb_i
);
  // Aperture-bounded 25-bit tag (framebuffer/depth addresses reside inside
  // the 32-bit aperture window; |addr[63:32]==0 guards upper bits) plus
  // row-local per-entry generate registers (0 dynamic LHS array-index fanout).
  localparam int unsigned IW = $clog2(Entries);
  localparam int unsigned TW = 32 - 3 - IW;

  logic [Entries-1:0] valid_q;
  logic [TW-1:0]      tag_q  [Entries];
  logic [63:0]        data_q [Entries];

  wire [IW-1:0] a_idx  = rd_a_addr_i[3 +: IW];
  wire [TW-1:0] a_tag  = rd_a_addr_i[31 -: TW];
  wire          a_hiok = ~(|rd_a_addr_i[63:32]);
  wire [IW-1:0] b_idx  = rd_b_addr_i[3 +: IW];
  wire [TW-1:0] b_tag  = rd_b_addr_i[31 -: TW];
  wire          b_hiok = ~(|rd_b_addr_i[63:32]);

  wire [IW-1:0] f_idx   = fill_addr_i[3 +: IW];
  wire [TW-1:0] f_tag   = fill_addr_i[31 -: TW];
  wire          f_hiok  = ~(|fill_addr_i[63:32]);
  wire [IW-1:0] s0_idx  = snoop0_addr_i[3 +: IW];
  wire [TW-1:0] s0_tag  = snoop0_addr_i[31 -: TW];
  wire          s0_hiok = ~(|snoop0_addr_i[63:32]);
  wire [IW-1:0] s1_idx  = snoop1_addr_i[3 +: IW];
  wire [TW-1:0] s1_tag  = snoop1_addr_i[31 -: TW];
  wire          s1_hiok = ~(|snoop1_addr_i[63:32]);

  // Parameterized full-width tag equality — TW tracks Entries so the
  // compare is never truncated to a fixed 25-bit slice.
  function automatic logic f_tag_eq(input logic [TW-1:0] a, input logic [TW-1:0] b);
    return a == b;
  endfunction

  // A pending write blocks only its own 8-byte beat. An unrelated
  // fragment record may share an index without touching cached data.
  wire a_snoop_busy = (snoop0_pend_i && s0_hiok && s0_idx == a_idx && f_tag_eq(s0_tag, a_tag)) ||
                      (snoop1_pend_i && s1_hiok && s1_idx == a_idx && f_tag_eq(s1_tag, a_tag));
  wire b_snoop_busy = (snoop0_pend_i && s0_hiok && s0_idx == b_idx && f_tag_eq(s0_tag, b_tag)) ||
                      (snoop1_pend_i && s1_hiok && s1_idx == b_idx && f_tag_eq(s1_tag, b_tag));

  assign rd_a_hit_o  = valid_q[a_idx] & f_tag_eq(tag_q[a_idx], a_tag) &
                       a_hiok & ~flush_i & ~a_snoop_busy;
  assign rd_a_data_o = data_q[a_idx];

  assign rd_b_hit_o  = valid_q[b_idx] & f_tag_eq(tag_q[b_idx], b_tag) &
                       b_hiok & ~flush_i & ~b_snoop_busy;
  assign rd_b_data_o = data_q[b_idx];

  for (genvar e = 0; e < Entries; e++) begin : g_entry
    wire f_hit_idx  = fill_valid_i & f_hiok & (f_idx == IW'(e));
    wire s0_hit_idx = snoop0_valid_i & (s0_idx == IW'(e));
    wire s1_hit_idx = snoop1_valid_i & (s1_idx == IW'(e));
    wire s0_match   = s0_hiok & (f_hit_idx ? f_tag_eq(s0_tag, f_tag)
                                           : (valid_q[e] & f_tag_eq(tag_q[e], s0_tag)));
    wire s1_match   = s1_hiok & (f_hit_idx ? f_tag_eq(s1_tag, f_tag)
                                           : (valid_q[e] & f_tag_eq(tag_q[e], s1_tag)));
    // Byte enables already exclude nonmatching snoops. Only two writes
    // to the same resident (or incoming) beat lack an ordering rule.
    wire inv_s_w = flush_i | (s0_hit_idx & s0_match & s1_hit_idx & s1_match);
    wire set_v_w    = ~inv_s_w & f_hit_idx;

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        valid_q[e] <= 1'b0;
        tag_q[e]   <= '0;
      end else begin
        if (inv_s_w)      valid_q[e] <= 1'b0;
        else if (set_v_w) valid_q[e] <= 1'b1;
        if (set_v_w)      tag_q[e]   <= f_tag;
      end
    end

    for (genvar gb = 0; gb < 8; gb++) begin : g_byte
      wire w_s0 = ~inv_s_w & s0_hit_idx & s0_match & snoop0_strb_i[gb];
      wire w_s1 = ~inv_s_w & ~w_s0 & s1_hit_idx & s1_match & snoop1_strb_i[gb];
      wire w_fl = ~inv_s_w & ~(w_s0 | w_s1) & f_hit_idx;
      wire [7:0] wd_b = ({8{w_s0}} & snoop0_data_i[8*gb +: 8]) |
                        ({8{w_s1}} & snoop1_data_i[8*gb +: 8]) |
                        ({8{w_fl}} & fill_data_i[8*gb +: 8]);
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni)                data_q[e][8*gb +: 8] <= '0;
        else if (w_s0 | w_s1 | w_fl) data_q[e][8*gb +: 8] <= wd_b;
      end
    end
  end
endmodule
