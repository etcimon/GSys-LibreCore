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
  localparam int unsigned IW = $clog2(Entries);
  localparam int unsigned TW = 64 - 3 - IW;

  logic [Entries-1:0] valid_q;
  logic [TW-1:0]      tag_q  [Entries];
  logic [63:0]        data_q [Entries];

  wire [IW-1:0] a_idx = rd_a_addr_i[3 +: IW];
  wire [TW-1:0] a_tag = rd_a_addr_i[63 -: TW];
  wire [IW-1:0] b_idx = rd_b_addr_i[3 +: IW];
  wire [TW-1:0] b_tag = rd_b_addr_i[63 -: TW];

  wire [IW-1:0] f_idx  = fill_addr_i[3 +: IW];
  wire [TW-1:0] f_tag  = fill_addr_i[63 -: TW];
  wire [IW-1:0] s0_idx = snoop0_addr_i[3 +: IW];
  wire [TW-1:0] s0_tag = snoop0_addr_i[63 -: TW];
  wire [IW-1:0] s1_idx = snoop1_addr_i[3 +: IW];
  wire [TW-1:0] s1_tag = snoop1_addr_i[63 -: TW];

  wire a_snoop_busy = (snoop0_pend_i && (snoop0_addr_i[63:3] == rd_a_addr_i[63:3])) ||
                      (snoop1_pend_i && (snoop1_addr_i[63:3] == rd_a_addr_i[63:3]));
  wire b_snoop_busy = (snoop0_pend_i && (snoop0_addr_i[63:3] == rd_b_addr_i[63:3])) ||
                      (snoop1_pend_i && (snoop1_addr_i[63:3] == rd_b_addr_i[63:3]));

  assign rd_a_hit_o  = valid_q[a_idx] && (tag_q[a_idx] == a_tag) &&
                       !flush_i && !a_snoop_busy;
  assign rd_a_data_o = data_q[a_idx];

  assign rd_b_hit_o  = valid_q[b_idx] && (tag_q[b_idx] == b_tag) &&
                       !flush_i && !b_snoop_busy;
  assign rd_b_data_o = data_q[b_idx];

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      valid_q <= '0;
      for (int i = 0; i < Entries; i++) begin
        tag_q[i]  <= '0;
        data_q[i] <= '0;
      end
    end else if (flush_i) begin
      valid_q <= '0;
    end else begin
      if (fill_valid_i) begin
        valid_q[f_idx] <= 1'b1;
        tag_q[f_idx]   <= f_tag;
        data_q[f_idx]  <= fill_data_i;
      end
      // Dual-snoop collision on the same index: conservatively invalidate
      // that slot rather than arbitrating byte precedence.
      if (snoop0_valid_i && snoop1_valid_i && (s0_idx == s1_idx)) begin
        valid_q[s0_idx] <= 1'b0;
      end else begin
        if (snoop0_valid_i) begin
          if (fill_valid_i && (s0_idx == f_idx)) begin
            if (s0_tag == f_tag) begin
              for (int b = 0; b < 8; b++)
                if (snoop0_strb_i[b])
                  data_q[s0_idx][8*b +: 8] <= snoop0_data_i[8*b +: 8];
            end else begin
              valid_q[s0_idx] <= 1'b0;
            end
          end else if (valid_q[s0_idx] && (tag_q[s0_idx] == s0_tag)) begin
            for (int b = 0; b < 8; b++)
              if (snoop0_strb_i[b])
                data_q[s0_idx][8*b +: 8] <= snoop0_data_i[8*b +: 8];
          end
        end
        if (snoop1_valid_i) begin
          if (fill_valid_i && (s1_idx == f_idx)) begin
            if (s1_tag == f_tag) begin
              for (int b = 0; b < 8; b++)
                if (snoop1_strb_i[b])
                  data_q[s1_idx][8*b +: 8] <= snoop1_data_i[8*b +: 8];
            end else begin
              valid_q[s1_idx] <= 1'b0;
            end
          end else if (valid_q[s1_idx] && (tag_q[s1_idx] == s1_tag)) begin
            for (int b = 0; b < 8; b++)
              if (snoop1_strb_i[b])
                data_q[s1_idx][8*b +: 8] <= snoop1_data_i[8*b +: 8];
          end
        end
      end
    end
  end
endmodule
