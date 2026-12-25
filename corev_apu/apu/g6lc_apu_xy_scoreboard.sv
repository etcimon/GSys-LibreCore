// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// In-flight pixel-coordinate scoreboard.  A small power-of-two FIFO/CAM
// of the (x,y) fragment coordinates the deferred ROP drain currently has
// in flight: an entry is pushed when a drain read is accepted and popped
// (oldest first) when its combiner write is accepted.  probe_* reports
// whether a ready-to-use coordinate collides with any in-flight drain
// coordinate — the Task-3 hazard seam.  Duplicate coordinates are kept
// (one slot per in-flight access) so a multi-attachment fragment stays
// hazardous until its LAST attachment write retires.
module g6lc_apu_xy_scoreboard #(
  parameter int unsigned Entries = 4   // power of two
) (
  input  logic        clk_i, rst_ni,
  input  logic        push_i, pop_i, clear_i,
  input  logic [15:0] push_x_i, push_y_i,
  // Optional match tag (e.g. the colour-attachment index): entries only
  // hazard a probe carrying the same tag, so writes to one attachment
  // never false-trigger a same-coordinate read on another.  Constant-0
  // tags reproduce the plain coordinate-CAM behaviour.
  input  logic [2:0]  push_tag_i, probe_tag_i,
  input  logic [15:0] probe_x_i, probe_y_i,
  output logic        hazard_o, full_o, empty_o
);
  localparam int unsigned AW = (Entries <= 2) ? 1 : $clog2(Entries);
  localparam logic [AW:0] ENTR = Entries[AW:0];  // occupancy==Entries -> full

  logic [AW-1:0]       head_q, tail_q;   // circular read / write pointers
  logic [AW:0]         cnt_q;            // occupancy 0..Entries
  logic [Entries-1:0]  occ_q;            // per-slot valid bits
  logic [15:0]         xs_q [Entries];
  logic [15:0]         ys_q [Entries];
  logic [2:0]          tags_q [Entries];

  // simultaneous push+pop: a pop frees a slot the same-cycle push may
  // reuse, so occupancy is unchanged (cnt holds) and the queue stays
  // full.  Retire the oldest first, then write the newest — when full,
  // head==tail so the clear-then-set lands on that one slot cleanly.
  wire full  = (cnt_q == ENTR);
  wire empty = (cnt_q == '0);
  wire pop_en  = pop_i && !empty;
  wire push_en = push_i && (!full || pop_en);
  assign full_o  = full;
  assign empty_o = empty;

  // hazard: any occupied slot whose coordinate AND tag equal the probe
  logic [Entries-1:0] match;
  always_comb begin
    match = '0;
    for (int i = 0; i < Entries; i++)
      match[i] = occ_q[i] && (xs_q[i] == probe_x_i) &&
                 (ys_q[i] == probe_y_i) && (tags_q[i] == probe_tag_i);
  end
  assign hazard_o = |match;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      head_q <= '0; tail_q <= '0; cnt_q <= '0; occ_q <= '0;
      for (int i = 0; i < Entries; i++) begin
        xs_q[i] <= '0; ys_q[i] <= '0; tags_q[i] <= '0;
      end
    end else if (clear_i) begin
      head_q <= '0; tail_q <= '0; cnt_q <= '0; occ_q <= '0;
    end else begin
      if (pop_en) begin
        occ_q[head_q] <= 1'b0;
        head_q <= head_q + 1'b1;
      end
      if (push_en) begin
        xs_q[tail_q]   <= push_x_i;
        ys_q[tail_q]   <= push_y_i;
        tags_q[tail_q] <= push_tag_i;
        occ_q[tail_q]  <= 1'b1;
        tail_q <= tail_q + 1'b1;
      end
      unique case ({push_en, pop_en})
        2'b10:   cnt_q <= cnt_q + 1'b1;
        2'b01:   cnt_q <= cnt_q - 1'b1;
        default: ;
      endcase
    end
  end
endmodule
