// Copyright 2018 ETH Zurich and University of Bologna.
// Copyright and related rights are licensed under the Solderpad Hardware
// License, Version 0.51 (the "License"); you may not use this file except in
// compliance with the License.  You may obtain a copy of the License at
// http://solderpad.org/licenses/SHL-0.51. Unless required by applicable law
// or agreed to in writing, software, hardware and materials distributed under
// this License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.
//
// Author: David Schaffenrath, TU Graz
// Author: Florian Zaruba, ETH Zurich
//
// Description: Pseudo Least Recently Used Tree (PLRU)
// See: https://en.wikipedia.org/wiki/Pseudo-LRU

module plru_tree #(
  parameter int unsigned ENTRIES = 16
) (
  input  logic               clk_i,
  input  logic               rst_ni,
  input  logic [ENTRIES-1:0] used_i, // element i was used (one hot)
  output logic [ENTRIES-1:0] plru_o  // element i is the least recently used (one hot)
);

    localparam int unsigned LogEntries = $clog2(ENTRIES);

    logic [2*(ENTRIES-1)-1:0] plru_tree_q, plru_tree_d;

    // Parallel per-node update and per-entry AND-tree (replaces O(ENTRIES*log2) procedural carry, 25.45 -> < 6 FO4).
    for (genvar lvl = 0; lvl < LogEntries; lvl++) begin : gen_upd_lvl
        localparam int unsigned LvlNodes = 1 << lvl;
        localparam int unsigned Span     = ENTRIES >> lvl;
        localparam int unsigned Half     = Span >> 1;
        localparam int unsigned BaseIdx  = (1 << lvl) - 1;
        for (genvar gn = 0; gn < LvlNodes; gn++) begin : gen_node
            wire used_lo = |used_i[gn * Span +: Half];
            wire used_hi = |used_i[gn * Span + Half +: Half];
            assign plru_tree_d[BaseIdx + gn] = used_hi ? 1'b0 : (used_lo ? 1'b1 : plru_tree_q[BaseIdx + gn]);
        end
    end

    for (genvar gi = 0; gi < ENTRIES; gi++) begin : gen_out
        logic [LogEntries-1:0] lvl_match;
        for (genvar lvl = 0; lvl < LogEntries; lvl++) begin : gen_m
            localparam int unsigned BaseIdx = (1 << lvl) - 1;
            localparam int unsigned Shift   = LogEntries - lvl;
            localparam int unsigned NodeIdx = BaseIdx + (gi >> Shift);
            localparam bit          WantBit = bit'((gi >> (Shift - 1)) & 1);
            assign lvl_match[lvl] = WantBit ? plru_tree_q[NodeIdx] : ~plru_tree_q[NodeIdx];
        end
        assign plru_o[gi] = &lvl_match;
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            plru_tree_q <= '0;
        end else begin
            plru_tree_q <= plru_tree_d;
        end
    end

// pragma translate_off
`ifndef VERILATOR
    initial begin
        assert (ENTRIES == 2**LogEntries) else $error("Entries must be a power of two");
    end
`endif
// pragma translate_on

endmodule
