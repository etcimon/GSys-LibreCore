// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Ordered, one-batch FS-output reader. The parent holds the record bank
// and format until retirement. A grant owns the aperture through rsp.last.
// MRT: for each fragment index the pipe walks every set bit of ca_valid_i
// in ascending order, exposing the attachment cursor on att_o so the
// parent can select the matching colour-attachment format/offset.
//
// RopBlendEn: when blend_en_i is high for the current attachment the pipe
// performs a two-phase read-modify-write — after the FS-out colour record
// lands it issues a second single-beat read (dst_req_o) for the packed
// UNORM8 destination pixel, parks the beat on dst_data_o, and only then
// advances to Write so the parent can blend src over dst.  dst_hazard_i
// stalls the DstWait issue while a same-coordinate colour write is still
// in flight in the write-combiner (RAW).  blend_en_i==0 keeps the legacy
// Read->Write single-read behaviour bit- and cycle-identical.
module g6lc_apu_rop_pipe #(
  parameter int unsigned IndexWidth = 6
) (
  input  logic clk_i, rst_ni,
  input  logic start_i, retire_i,
  input  logic [IndexWidth:0] count_i,
  input  logic [7:0] ca_valid_i,
  output logic [IndexWidth-1:0] index_o,
  output logic [2:0] att_o,
  input  logic helper_i,
  // blend path: blend_en_i selects the dst RMW read for this attachment;
  // dst_hazard_i holds the DstWait issue while a same-pixel colour write
  // is still draining through the write-combiner; dst_hit_i bypasses the
  // mp dst read when g6lc_apu_tile_rcache already holds the 8B beat.
  input  logic blend_en_i, dst_hazard_i,
  input  logic dst_hit_i,
  input  logic [63:0] dst_hit_data_i,
  input  logic port_free_i, req_ready_i,
  output logic req_valid_o, reading_o, dst_req_o, dst_rsp_o, dst_hit_take_o,
  input  logic rsp_valid_i, rsp_last_i,
  input  logic [63:0] rsp_data_i,
  output logic [127:0] color_o,
  output logic [63:0] dst_data_o,
  output logic write_valid_o,
  input  logic write_ready_i,
  output logic busy_o, done_o
);
  typedef enum logic [3:0] {Idle, Select, Request, Read, DstWait,
                           DstRequest, DstRead, Write, Done} state_t;
  state_t state_q;
  logic [IndexWidth-1:0] index_q;
  logic [2:0] att_q;
  logic [127:0] color_q;
  logic [63:0]  dst_data_q;

  // lowest set bit of the mask -> attachment 0..7, or 8 when empty
  function automatic logic [3:0] f_first_att(input logic [7:0] m);
    if      (m[0]) f_first_att = 4'd0;
    else if (m[1]) f_first_att = 4'd1;
    else if (m[2]) f_first_att = 4'd2;
    else if (m[3]) f_first_att = 4'd3;
    else if (m[4]) f_first_att = 4'd4;
    else if (m[5]) f_first_att = 4'd5;
    else if (m[6]) f_first_att = 4'd6;
    else if (m[7]) f_first_att = 4'd7;
    else           f_first_att = 4'd8;
  endfunction
  // next set bit strictly above cur -> attachment 0..7, or 8 when none
  function automatic logic [3:0] f_next_att(input logic [7:0] m,
                                            input logic [2:0] cur);
    f_next_att = f_first_att(m & (8'hFF << (4'(cur) + 4'd1)));
  endfunction

  // DstWait presents the dst read only once the colour-write hazard has
  // cleared and the shared aperture is free; DstRequest holds it until the
  // parent grants req_ready_i.  dst_req_o qualifies the shared req_valid_o
  // as a destination read (vs the FS-out colour record read).
  // DstWait takes a coherent tile-rcache hit immediately (no DRAM read
  // issues, and the resulting write enters u_rop_wc strictly after all
  // prior writes); only a DRAM miss waits on dst_hazard_i + port_free_i.
  wire dst_issue = (state_q == DstWait) && !dst_hit_i && !dst_hazard_i && port_free_i;

  assign index_o    = index_q;
  assign att_o      = att_q;
  assign color_o    = color_q;
  assign dst_data_o = dst_data_q;
  assign req_valid_o = state_q == Request ||
                       (state_q == Select && !helper_i && port_free_i) ||
                       state_q == DstRequest || dst_issue;
  assign dst_req_o   = dst_issue || (state_q == DstRequest);
  assign dst_rsp_o   = (state_q == DstRead) && rsp_valid_i;
  assign dst_hit_take_o = (state_q == DstWait) && dst_hit_i;
  assign reading_o   = (state_q == Read) || (state_q == DstRead);
  assign write_valid_o = state_q == Write;
  assign done_o = state_q == Done;
  assign busy_o = state_q != Idle && state_q != Done;

  wire        sel_helper = (state_q == Select && helper_i);
  wire        wr_accept  = write_valid_o && write_ready_i;
  wire        frag_last  = ({1'b0, index_q} + 1'b1 == count_i);
  wire [3:0]  att_fst_w  = f_first_att(ca_valid_i);
  wire [3:0]  att_nxt_w  = f_next_att(ca_valid_i, att_q);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q    <= Idle;
      index_q    <= '0;
      att_q      <= '0;
      color_q    <= '0;
      dst_data_q <= '0;
    end else if (sel_helper) begin
      // helper lane: completes the derivative quad only — skip every
      // attachment of this fragment and advance the fragment cursor.
      att_q <= att_fst_w[2:0];
      if (frag_last)
        state_q <= Done;
      else begin
        index_q <= index_q + 1'b1;
        state_q <= Select;
      end
    end else if (wr_accept) begin
      // colour write accepted: step to the next valid attachment, or
      // (on the last one) to the next fragment / Done.
      if (att_nxt_w < 4'd8) begin
        att_q   <= att_nxt_w[2:0];
        state_q <= Select;
      end else begin
        att_q <= att_fst_w[2:0];
        if (frag_last)
          state_q <= Done;
        else begin
          index_q <= index_q + 1'b1;
          state_q <= Select;
        end
      end
    end else begin
      unique case (state_q)
        Idle: if (start_i) begin
          index_q <= '0;
          att_q   <= att_fst_w[2:0];
          state_q <= (count_i == '0 || ca_valid_i == 8'h0) ? Done : Select;
        end
        Select, Request: if (req_valid_o)
          state_q <= req_ready_i ? Read : Request;
        Read: if (rsp_valid_i) begin
          if (rsp_last_i) begin
            color_q[127:64] <= rsp_data_i;
            // blend attachment -> park for the dst read; opaque -> Write.
            state_q <= blend_en_i ? DstWait : Write;
          end else color_q[63:0] <= rsp_data_i;
        end
        // dst read issue: take a coherent 0-DRAM-read tile-rcache hit
        // immediately, else wait out the 8B-beat colour-write hazard and
        // request the packed UNORM8 beat on the shared aperture.
        DstWait: if (dst_hit_i) begin
          dst_data_q <= dst_hit_data_i;
          state_q    <= Write;
        end else if (!dst_hazard_i && port_free_i) begin
          state_q <= req_ready_i ? DstRead : DstRequest;
        end
        DstRequest: if (req_ready_i) state_q <= DstRead;
        DstRead: if (rsp_valid_i) begin
          dst_data_q <= rsp_data_i;
          state_q    <= Write;
        end
        Write: ; // advance only when the combiner accepts this pixel
        Done: if (retire_i) state_q <= Idle;
        default: state_q <= Idle;
      endcase
    end
  end

  // pragma translate_off
  assert property (@(posedge clk_i) disable iff (!rst_ni)
    req_valid_o && !req_ready_i |=> req_valid_o && $stable(index_q) &&
                                        $stable(att_q) &&
                                        $stable(dst_req_o));
  assert property (@(posedge clk_i) disable iff (!rst_ni)
    write_valid_o && !write_ready_i |=> write_valid_o && $stable(color_q) &&
                                         $stable(att_q) &&
                                         $stable(dst_data_q));
  // pragma translate_on
endmodule
