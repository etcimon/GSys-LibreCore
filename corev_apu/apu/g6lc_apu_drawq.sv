// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Wave-39 Cut-3: 1-deep elastic draw-descriptor queue on the
// g6lc_apu_vgtop cmdexec -> g6lc_apu_rast_cluster seam.  i_rast only
// raises work_ready_o while it sits in S_IDLE, so without this slot
// cmdexec stalls through every rasterised draw instead of decoding /
// indirect-prefetching Draw D+1 concurrently.  A draw that arrives
// while the raster is not ready is captured into the slot and replayed
// when the raster next accepts; an empty slot passes draws straight
// through with zero added latency.
//
// in_rdy_o (= ~occ) is the registered cmdexec-side accept for the draw
// class: it depends only on the occ flop, never combinationally on
// sink_rdy_i, so no new timing path is opened back into cmdexec.  The
// caller gates every non-draw engine on ~occ_o to keep strict in-order
// draw -> compute / draw -> transfer visibility while a descriptor is
// buffered.  Factored out of g6lc_apu_vgtop so the capture / drain /
// pass-through behaviour synthesises and lints on its own.
module g6lc_apu_drawq (
  input  logic              clk_i,
  input  logic              rst_ni,
  // upstream: cmdexec draw-class work stream, already qualified to
  // work_is_draw by the caller (ex_work_v && work_is_draw)
  input  logic              in_v_i,
  input  g6lc_apu_cmdexec_pkg::apu_cmdexec_work_t in_work_i,
  input  g6lc_apu_rast_pkg::apu_rast_draw_t       in_rd_i,
  input  g6lc_apu_sh_pkg::apu_sh_desc_t           in_desc_i,
  input  logic [6:0]        in_push_n_i,
  input  logic [2047:0]     in_push_i,
  // downstream ready (i_rast.work_ready_o)
  input  logic              sink_rdy_i,
  // cmdexec-side accept for the draw class (= slot free)
  output logic              in_rdy_o,
  // downstream descriptor presented to i_rast
  output logic              out_v_o,
  output g6lc_apu_cmdexec_pkg::apu_cmdexec_work_t out_work_o,
  output g6lc_apu_rast_pkg::apu_rast_draw_t       out_rd_o,
  output g6lc_apu_sh_pkg::apu_sh_desc_t           out_desc_o,
  output logic [6:0]        out_push_n_o,
  output logic [2047:0]     out_push_o,
  // slot occupied — the caller folds it into busy/drain and the
  // non-draw engine gates
  output logic              occ_o
);
  import g6lc_apu_cmdexec_pkg::*;
  import g6lc_apu_rast_pkg::*;
  import g6lc_apu_sh_pkg::*;

  logic              occ_q;
  apu_cmdexec_work_t work_q;
  apu_rast_draw_t    rd_q;
  apu_sh_desc_t      desc_q;
  logic [6:0]        push_n_q;
  logic [2047:0]     push_q;

  // Capture only when the slot is empty AND the raster cannot take the
  // draw this cycle; drain the slot the cycle the raster accepts the
  // buffered descriptor.  While occupied the upstream accept is low so
  // cmdexec cannot commit a second draw — the queue is exactly 1-deep.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      // Constant fills on multi-Kbit structs (desc_q ~9.4 Kbit) trip
      // WIDTHCONCAT's >8k replication heuristic; they are deliberate zeros.
      /*verilator lint_off WIDTHCONCAT*/
      occ_q    <= 1'b0;
      work_q   <= '0;
      rd_q     <= '0;
      desc_q   <= '0;
      push_n_q <= '0;
      push_q   <= '0;
      /*verilator lint_on WIDTHCONCAT*/
    end else begin
      if (occ_q) begin
        if (sink_rdy_i) occ_q <= 1'b0;
      end else if (in_v_i && !sink_rdy_i) begin
        occ_q    <= 1'b1;
        work_q   <= in_work_i;
        rd_q     <= in_rd_i;
        desc_q   <= in_desc_i;
        push_n_q <= in_push_n_i;
        push_q   <= in_push_i;
      end
    end
  end

  // Empty slot -> combinational pass-through of the live cmdexec
  // descriptor (zero added latency); occupied -> replay the buffered
  // copy.  in_rdy_o is registered: it never depends on sink_rdy_i.
  assign occ_o        = occ_q;
  assign in_rdy_o     = ~occ_q;
  assign out_v_o      = occ_q | in_v_i;
  assign out_work_o   = occ_q ? work_q   : in_work_i;
  assign out_rd_o     = occ_q ? rd_q     : in_rd_i;
  assign out_desc_o   = occ_q ? desc_q   : in_desc_i;
  assign out_push_n_o = occ_q ? push_n_q : in_push_n_i;
  assign out_push_o   = occ_q ? push_q   : in_push_i;
endmodule
