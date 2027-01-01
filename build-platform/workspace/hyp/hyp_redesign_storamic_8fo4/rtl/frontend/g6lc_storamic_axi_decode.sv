// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Narrow, timing-clean AXI4 request legality, extent, and byte-lane decode
// extracted from g6lc_storamic_axi_memory (hyp8 8-FO4 redesign).
// Replaces 65-bit loop-based lanes() (144 FO4) and 65-bit extent arithmetic
// with narrow offset/13-bit page-crossing math (exact for all legal AXI4
// INCR/WRAP/FIXED requests up to DataWidth=1024).

module g6lc_storamic_axi_lanes #(
  parameter int unsigned Bytes = 8
) (
  input  logic [((Bytes > 1) ? $clog2(Bytes) : 1)-1:0] off_i,
  input  logic [2:0]                                   size_i,
  output logic [Bytes-1:0]                             lanes_o
);
  localparam int unsigned OffW = (Bytes > 1) ? $clog2(Bytes) : 1;
  localparam int unsigned MaxSize = (Bytes > 1) ? $clog2(Bytes) : 0;

  // For a legal AXI beat (size <= Log2Bytes), the transfer spans bytes
  // [off_i .. (off_i | ((1 << size) - 1))] inside the DataWidth-aligned word.
  // Computed in OffW bits (~3 bits for 64-bit AXI) instead of 65-bit loops.
  logic [OffW-1:0] align_mask, last_off;
  for (genvar b = 0; b < OffW; b++) begin : gen_amask
    assign align_mask[b] = (3'(b) < size_i);
  end
  assign last_off = off_i | align_mask;

  for (genvar i = 0; i < Bytes; i++) begin : gen_lane
    wire above_start, below_end;
    if (OffW'(i) == '1) assign above_start = 1'b1;
    else assign above_start = OffW'(i) >= off_i;
    if (i == 0) assign below_end = 1'b1;
    else assign below_end = OffW'(i) <= last_off;
    assign lanes_o[i] = (size_i <= 3'(MaxSize)) && above_start && below_end;
  end
endmodule

module g6lc_storamic_axi_req_check #(
  parameter int unsigned Bytes       = 8,
  parameter bit          MapEn       = 1'b0,
  parameter logic [63:0] BaseAddr    = 64'h8000_0000,
  parameter logic [63:0] RegionBytes = 64'h0001_0000
) (
  input  logic [63:0] addr_i,
  input  logic [7:0]  len_i,
  input  logic [2:0]  size_i,
  input  logic [1:0]  burst_i,
  input  logic        lock_i,
  output logic        legal_o,
  output logic [64:0] first_byte_o,
  output logic [64:0] last_byte_o
);
  localparam int unsigned MaxSize = (Bytes > 1) ? $clog2(Bytes) : 0;
  localparam logic [64:0] RegionEnd = {1'b0, BaseAddr} + {1'b0, RegionBytes};

  // H-RL3: ((len+1) << size) - 1 == (len << size) | ((1 << size) - 1) identically
  // for all (len_i, size_i), eliminating the 16b +1 adder, barrel shifter, and
  // 16b -1 subtractor in favor of a flat 8-way constant bit-concat LUT.
  logic [11:0] unit_m1;
  logic [15:0] span_m1;
  logic [12:0] addr_lo12, aligned_lo12, first_lo12, last_lo12;
  logic [11:0] wrap_mask12;
  logic        size_ok, burst_ok, wrap_len_ok, wrap_align_ok, page_ok, win_ok;
  logic [63:0] first_addr, last_addr;
  logic        last_ovf;

  assign size_ok = !lock_i && (size_i <= 3'(MaxSize));
  always_comb begin : p_span_lut
    unique case (size_i)
      3'd0: begin unit_m1 = 12'h000; span_m1 = {8'h00, len_i};         end
      3'd1: begin unit_m1 = 12'h001; span_m1 = {7'h00, len_i, 1'b1};   end
      3'd2: begin unit_m1 = 12'h003; span_m1 = {6'h00, len_i, 2'h3};   end
      3'd3: begin unit_m1 = 12'h007; span_m1 = {5'h00, len_i, 3'h7};   end
      3'd4: begin unit_m1 = 12'h00f; span_m1 = {4'h0,  len_i, 4'hf};   end
      3'd5: begin unit_m1 = 12'h01f; span_m1 = {3'h0,  len_i, 5'h1f};  end
      3'd6: begin unit_m1 = 12'h03f; span_m1 = {2'h0,  len_i, 6'h3f};  end
      3'd7: begin unit_m1 = 12'h07f; span_m1 = {1'b0,  len_i, 7'h7f};  end
    endcase
  end
  assign addr_lo12 = {1'b0, addr_i[11:0]};
  assign aligned_lo12 = addr_lo12 & ~{1'b0, unit_m1};
  assign wrap_mask12  = span_m1[11:0];

  assign wrap_len_ok   = (len_i == 8'd1) || (len_i == 8'd3) ||
                         (len_i == 8'd7) || (len_i == 8'd15);
  assign wrap_align_ok = ((addr_i[11:0] & unit_m1) == 12'd0);

  // Parallel FIXED / INCR / WRAP candidate bounds (flat select, no adder on FIXED/WRAP).
  wire [12:0] incr_last_lo12 = aligned_lo12 + {1'b0, span_m1[11:0]};
  wire [12:0] fix_last_lo12  = {1'b0, addr_i[11:0] | unit_m1};
  always_comb begin
    burst_ok   = 1'b0;
    first_lo12 = addr_lo12;
    last_lo12  = fix_last_lo12;
    unique case (burst_i)
      2'b00: begin
        burst_ok = (len_i <= 8'd15);
      end
      2'b01: begin
        burst_ok  = 1'b1;
        last_lo12 = incr_last_lo12;
      end
      2'b10: begin
        // For legal WRAP bursts span is a power of two, so wrap_mask12 = 2^k-1:
        // (addr & ~mask) + mask == (addr | mask) with zero 13-bit adder!
        burst_ok   = wrap_len_ok && wrap_align_ok;
        first_lo12 = {1'b0, addr_i[11:0] & ~wrap_mask12};
        last_lo12  = {1'b0, addr_i[11:0] |  wrap_mask12};
      end
      default: burst_ok = 1'b0;
    endcase
  end

  // A legal burst never crosses a 4 KiB page boundary (span_m1[15:12] == 0 and
  // last_lo12[12] == 0). Upper 52 address bits stay constant within the page.
  assign page_ok = (burst_i == 2'b00)
      ? !last_lo12[12]
      : ((span_m1[15:12] == 4'd0) && !last_lo12[12]);
  assign first_addr = {addr_i[63:12], first_lo12[11:0]};
  assign last_addr  = {addr_i[63:12], last_lo12[11:0]};
  assign last_ovf   = !page_ok && (&addr_i[63:12]);
  assign first_byte_o = {1'b0, first_addr};
  assign last_byte_o  = {last_ovf, last_addr};

  // Tree 5 §Address arithmetic + H-PT3: when RegionBytes is a power of two and
  // BaseAddr is naturally aligned to RegionBytes, [first_addr..last_addr] lies in
  // [BaseAddr..BaseAddr+RegionBytes) iff the upper prefix bits match BaseAddr —
  // eliminating both 65-bit magnitude comparators. Retain exact fallback otherwise.
  localparam bit Pow2AlignedWin = (RegionBytes != 64'd0) &&
                                  ((RegionBytes & (RegionBytes - 64'd1)) == 64'd0) &&
                                  ((BaseAddr & (RegionBytes - 64'd1)) == 64'd0);
  localparam int unsigned WinShift = (RegionBytes > 64'd1) ? $clog2(RegionBytes) : 0;

  if (MapEn) begin : gen_mapped
    assign win_ok = 1'b1;
  end else if (Pow2AlignedWin && (WinShift >= 12) && (WinShift < 64)) begin : gen_pow2_page
    // Since page_ok guarantees first_addr[63:12] == last_addr[63:12] == addr_i[63:12],
    // only addr_i[63:WinShift] == BaseAddr[63:WinShift] needs checking!
    localparam int unsigned REM_W  = 64 - WinShift;
    localparam int unsigned N_CHK  = (REM_W + 15) / 16;
    wire [N_CHK-1:0] eq_chk;
    for (genvar gc = 0; gc < N_CHK; gc++) begin : gen_win_eq
      localparam int unsigned LO = WinShift + gc * 16;
      localparam int unsigned HI = ((LO + 15) < 64) ? (LO + 15) : 63;
      assign eq_chk[gc] = (addr_i[HI:LO] == BaseAddr[HI:LO]);
    end
    assign win_ok = &eq_chk;
  end else if (Pow2AlignedWin && (WinShift < 12)) begin : gen_pow2_subpage
    wire hi_eq = (addr_i[63:12] == BaseAddr[63:12]);
    wire lo_eq = ((first_lo12[11:WinShift] == BaseAddr[11:WinShift]) &&
                  (last_lo12[11:WinShift]  == BaseAddr[11:WinShift]));
    assign win_ok = hi_eq && lo_eq;
  end else begin : gen_flat
    assign win_ok = ({1'b0, first_addr} >= {1'b0, BaseAddr}) &&
                    ({1'b0, last_addr}  <  RegionEnd);
  end
  assign legal_o = size_ok && burst_ok && page_ok && !last_ovf && win_ok;
endmodule
