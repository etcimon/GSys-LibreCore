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
// lands it needs the packed UNORM8 destination pixel on dst_data_o before
// advancing to Write so the parent can blend src over dst.  A coherent
// tile-rcache hit (dst_hit_i) is consumed with the final colour beat; only
// a miss issues the second single-beat read (dst_req_o) and parks that beat
// on dst_data_o.  dst_hazard_i stalls the DstWait issue while a
// same-coordinate colour write is still in flight in the write-combiner
// (RAW).  blend_en_i==0 keeps the legacy Read->Write single-read behaviour
// bit- and cycle-identical.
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
  output logic blend_s0_o, blend_s1_o,
  output logic write_valid_o,
  input  logic write_ready_i,
  output logic busy_o, done_o
);
  typedef enum logic [3:0] {Idle, Select, Request, Read, DstWait,
                           DstRequest, DstRead, Blend0, Blend1, Write, Done} state_t;
  state_t state_q;
  logic [IndexWidth-1:0] index_q;
  logic [2:0] att_q;
  logic [127:0] color_q;
  logic [63:0]  dst_data_q;

  // O(log2 8) binary-tree CTZ + constant-mask upper filter (eliminates
  // variable shift 8'hFF<<(cur+1) and 8-level priority cascade).
  function automatic logic [3:0] f_first_att(input logic [7:0] m);
    logic [3:0] lo, hi;
    lo = m[0] ? 4'd0 : m[1] ? 4'd1 : m[2] ? 4'd2 : 4'd3;
    hi = m[4] ? 4'd4 : m[5] ? 4'd5 : m[6] ? 4'd6 : 4'd7;
    return (|m[3:0]) ? lo : (|m[7:4]) ? hi : 4'd8;
  endfunction
  function automatic logic [3:0] f_next_att(input logic [7:0] m,
                                            input logic [2:0] cur);
    logic [7:0] hi_msk;
    unique case (cur)
      3'd0:    hi_msk = 8'b1111_1110;
      3'd1:    hi_msk = 8'b1111_1100;
      3'd2:    hi_msk = 8'b1111_1000;
      3'd3:    hi_msk = 8'b1111_0000;
      3'd4:    hi_msk = 8'b1110_0000;
      3'd5:    hi_msk = 8'b1100_0000;
      3'd6:    hi_msk = 8'b1000_0000;
      default: hi_msk = 8'b0000_0000;
    endcase
    f_next_att = f_first_att(m & hi_msk);
  endfunction

  // DstWait presents the dst read only once the colour-write hazard has
  // cleared and the shared aperture is free; DstRequest holds it until the
  // parent grants req_ready_i.  dst_req_o qualifies the shared req_valid_o
  // as a destination read (vs the FS-out colour record read).
  // DstWait takes a coherent tile-rcache hit immediately (no DRAM read
  // issues, and the resulting write enters u_rop_wc strictly after all
  // prior writes); only a DRAM miss waits on dst_hazard_i + port_free_i.
  wire dst_issue = (state_q == DstWait) & ~dst_hit_i & ~dst_hazard_i & port_free_i;

  assign index_o        = index_q;
  assign att_o          = att_q;
  assign color_o        = color_q;
  assign dst_data_o     = dst_data_q;
  assign req_valid_o    = (state_q == Request) |
                          ((state_q == Select) & ~helper_i & port_free_i) |
                          (state_q == DstRequest) | dst_issue;
  assign dst_req_o      = dst_issue | (state_q == DstRequest);
  assign dst_rsp_o      = (state_q == DstRead) & rsp_valid_i;
  // The destination address is stable through Read. Consume a coherent
  // hit with the final colour beat; misses still arbitrate in DstWait.
  assign dst_hit_take_o = dst_hit_i && ((state_q == DstWait) ||
                          (state_q == Read && rsp_valid_i && rsp_last_i && blend_en_i));
  assign reading_o      = (state_q == Read) | (state_q == DstRead);
  assign blend_s0_o     = (state_q == Blend0);
  assign blend_s1_o     = (state_q == Blend1);
  assign write_valid_o  = (state_q == Write);
  assign done_o         = (state_q == Done);
  assign busy_o         = (state_q != Idle) & (state_q != Done);

  wire        sel_helper = (state_q == Select) & helper_i;
  wire        wr_accept  = write_valid_o & write_ready_i;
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
      att_q <= att_fst_w[2:0];
      if (frag_last) state_q <= Done;
      else begin
        index_q <= index_q + 1'b1;
        state_q <= Select;
      end
    end else if (wr_accept) begin
      if (~att_nxt_w[3]) begin
        att_q   <= att_nxt_w[2:0];
        state_q <= Select;
      end else begin
        att_q <= att_fst_w[2:0];
        if (frag_last) state_q <= Done;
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
          state_q <= ((count_i == '0) | (ca_valid_i == 8'h0)) ? Done : Select;
        end
        Select, Request: if (req_valid_o)
          state_q <= req_ready_i ? Read : Request;
        Read: if (rsp_valid_i) begin
          if (rsp_last_i) begin
            color_q[127:64] <= rsp_data_i;
            if (dst_hit_take_o) begin
              dst_data_q <= dst_hit_data_i;
              state_q <= Blend0;
            end else state_q <= blend_en_i ? DstWait : Write;
          end else color_q[63:0] <= rsp_data_i;
        end
        DstWait: if (dst_hit_i) begin
          dst_data_q <= dst_hit_data_i;
          state_q    <= Blend0;
        end else if (~dst_hazard_i & port_free_i) begin
          state_q <= req_ready_i ? DstRead : DstRequest;
        end
        DstRequest: if (req_ready_i) state_q <= DstRead;
        DstRead: if (rsp_valid_i) begin
          dst_data_q <= rsp_data_i;
          state_q    <= Blend0;
        end
        Blend0: state_q <= Blend1;
        Blend1: state_q <= Write;
        Write: ;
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
  assert property (@(posedge clk_i) disable iff (!rst_ni)
    dst_hit_take_o |=> blend_s0_o && dst_data_o == $past(dst_hit_data_i));
  // pragma translate_on
endmodule
