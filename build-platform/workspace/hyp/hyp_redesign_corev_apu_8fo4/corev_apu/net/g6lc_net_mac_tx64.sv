// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Correctness-first 64-bit Ethernet transmit framer. Input is an aligned
// frame stream from destination MAC through payload: lane 0 is the first
// octet, all non-final beats must have eight valid bytes, and invalid lanes
// on the final beat are ignored. Output is an aligned wire-octet stream in
// 64-bit beats including preamble/SFD/FCS. Frames are store-and-forward
// complete before transmission so a legal input stream can be backpressured
// at any beat without corrupting the wire. Input of following frames remains
// pipelined through the data/metadata fifos. The 64-bit-only correctness
// interface inserts two idle beats (16 wire-octet times), which exceeds the
// 12-octet minimum IFG; lane-sharing IFG/preamble packing is a performance
// refinement for the production XGMII adaptation.

module g6lc_net_mac_tx64 #(
    parameter integer DataDepthBeats = 256,
    parameter integer MetaDepth = 8,
    parameter integer IfgBeats = 2,
    parameter integer MaxFrameBytes = 2048
) (
    input  logic        clk_i,
    input  logic        rst_ni,

    input  logic        s_valid_i,
    output logic        s_ready_o,
    input  logic [63:0] s_data_i,
    input  logic [3:0]  s_len_i,
    input  logic        s_last_i,

    output logic        m_valid_o,
    input  logic        m_ready_i,
    output logic [63:0] m_data_o,
    output logic [3:0]  m_len_o,
    output logic        m_sof_o,
    output logic        m_eof_o,

    output logic        protocol_error_o
);

  localparam integer DataPtrW = $clog2(DataDepthBeats);
  localparam integer MetaPtrW = $clog2(MetaDepth);

  typedef enum logic [1:0] {ST_IDLE, ST_PREAMBLE, ST_DATA, ST_IFG} state_e;
  state_e state_q;

  logic [63:0] data_mem [0:DataDepthBeats-1];
  logic [DataPtrW-1:0] data_wptr_q, data_rptr_q;
  logic [DataPtrW:0] data_count_q;

  logic [31:0] meta_fcs_mem [0:MetaDepth-1];
  logic [15:0] meta_len_mem [0:MetaDepth-1];
  logic [MetaPtrW-1:0] meta_wptr_q, meta_rptr_q;
  logic [MetaPtrW:0] meta_count_q, frames_in_use_q;

  logic in_frame_q;
  logic [15:0] in_len_q;
  logic pad_active_q;
  logic [15:0] pad_left_q;
  logic [15:0] frame_len_q;
  logic [15:0] out_pos_q;
  logic [7:0] ifg_cnt_q;
  logic protocol_error_q;

  logic [31:0] crc_value, crc_next;
  logic crc_start, crc_valid;
  logic [63:0] crc_data;
  logic [3:0] crc_len;

  logic meta_credit_ok;

  wire in_fire = s_valid_i && s_ready_o;
  wire first_fire = in_fire && !in_frame_q;
  wire final_fire = in_fire && s_last_i;
  wire [15:0] in_len_next = in_len_q + {12'h0, s_len_i};

  assign meta_credit_ok = in_frame_q || (frames_in_use_q < MetaDepth);
  assign s_ready_o = (data_count_q < DataDepthBeats) && meta_credit_ok &&
                     (!pad_active_q || in_frame_q);
  wire [3:0] pad_chunk = (pad_left_q >= 16'd8) ? 4'd8 : pad_left_q[3:0];
  assign crc_start = first_fire;
  assign crc_valid = in_fire || pad_active_q;
  assign crc_data  = pad_active_q ? 64'h0 : s_data_i;
  assign crc_len   = pad_active_q ? pad_chunk : s_len_i;
  assign protocol_error_o = protocol_error_q;

  wire pad_final = pad_active_q && (pad_left_q <= 16'd8);
  wire final_needs_pad = final_fire && (in_len_next < 16'd60);
  wire final_no_pad = final_fire && !final_needs_pad;
  wire meta_push = final_no_pad || pad_final;
  wire [15:0] meta_push_len = pad_final ? frame_len_q : in_len_next;

  g6lc_net_crc32x8 i_crc (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .start_i(crc_start), .valid_i(crc_valid), .data_i(crc_data), .len_i(crc_len),
    .crc_o(crc_value), .crc_next_o(crc_next), .fcs_o()
  );

  wire [15:0] cur_frame_len = meta_len_mem[meta_rptr_q];
  wire [31:0] cur_fcs = meta_fcs_mem[meta_rptr_q];
  wire [15:0] cur_pad_len = (cur_frame_len < 16'd60) ? 16'd60 : cur_frame_len;
  wire [16:0] cur_total_len = {1'b0, cur_pad_len} + 17'd4;
  wire out_fire = m_valid_o && m_ready_i;
  wire data_pop = out_fire && (state_q == ST_DATA) && (out_pos_q < cur_frame_len);
  wire meta_pop = out_fire && (state_q == ST_DATA) && m_eof_o;

  function automatic logic [7:0] lane_mux(input integer lane);
    integer pos;
    integer fcs_pos;
    begin
      pos = out_pos_q + lane;
      if (pos < cur_frame_len) begin
        lane_mux = data_mem[data_rptr_q][lane*8 +: 8];
      end else if (pos < cur_pad_len) begin
        lane_mux = 8'h00;
      end else begin
        fcs_pos = pos - cur_pad_len;
        unique case (fcs_pos)
          0: lane_mux = cur_fcs[7:0];
          1: lane_mux = cur_fcs[15:8];
          2: lane_mux = cur_fcs[23:16];
          default: lane_mux = cur_fcs[31:24];
        endcase
      end
    end
  endfunction

  integer ol;
  always_comb begin
    m_valid_o = 1'b0;
    m_data_o = 64'h0;
    m_len_o = 4'd8;
    m_sof_o = 1'b0;
    m_eof_o = 1'b0;
    unique case (state_q)
      ST_PREAMBLE: begin
        m_valid_o = 1'b1;
        m_data_o = 64'hD555_5555_5555_5555;
        m_len_o = 4'd8;
        m_sof_o = 1'b1;
      end
      ST_DATA: begin
        m_valid_o = 1'b1;
        for (ol = 0; ol < 8; ol++) m_data_o[ol*8 +: 8] = lane_mux(ol);
        if (({1'b0, cur_total_len} - {2'h0, out_pos_q}) >= 18'd8) m_len_o = 4'd8;
        else m_len_o = 4'(cur_total_len - {1'b0, out_pos_q});
        m_eof_o = ({1'b0, cur_total_len} - {2'h0, out_pos_q}) <= 18'd8;
      end
      default: ;
    endcase
  end

  integer il;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= ST_IDLE;
      data_wptr_q <= '0;
      data_rptr_q <= '0;
      data_count_q <= '0;
      meta_wptr_q <= '0;
      meta_rptr_q <= '0;
      meta_count_q <= '0;
      frames_in_use_q <= '0;
      in_frame_q <= 1'b0;
      in_len_q <= 16'h0;
      pad_active_q <= 1'b0;
      pad_left_q <= 16'h0;
      frame_len_q <= 16'h0;
      out_pos_q <= 16'h0;
      ifg_cnt_q <= 8'h0;
      protocol_error_q <= 1'b0;
    end else begin
      if (in_fire) begin
        for (il = 0; il < 8; il++) begin
          if (il < s_len_i) data_mem[data_wptr_q][il*8 +: 8] <= s_data_i[il*8 +: 8];
          else data_mem[data_wptr_q][il*8 +: 8] <= 8'h00;
        end
        data_wptr_q <= data_wptr_q + {{(DataPtrW-1){1'b0}}, 1'b1};
        if (!in_frame_q) in_len_q <= {12'h0, s_len_i};
        else in_len_q <= in_len_next;
        in_frame_q <= !s_last_i;
        if ((s_len_i == 4'd0) || (!s_last_i && s_len_i != 4'd8) ||
            (in_len_next > MaxFrameBytes[15:0])) begin
          protocol_error_q <= 1'b1;
        end
      end

      if (final_needs_pad) begin
        pad_active_q <= 1'b1;
        pad_left_q <= 16'd60 - in_len_next;
        frame_len_q <= in_len_next;
      end else if (pad_active_q) begin
        if (pad_final) pad_active_q <= 1'b0;
        pad_left_q <= pad_left_q - {12'h0, pad_chunk};
      end

      if (meta_push) begin
        meta_fcs_mem[meta_wptr_q] <= ~crc_next;
        meta_len_mem[meta_wptr_q] <= meta_push_len;
        meta_wptr_q <= meta_wptr_q + {{(MetaPtrW-1){1'b0}}, 1'b1};
      end
      if (data_pop) data_rptr_q <= data_rptr_q + {{(DataPtrW-1){1'b0}}, 1'b1};
      if (meta_pop) meta_rptr_q <= meta_rptr_q + {{(MetaPtrW-1){1'b0}}, 1'b1};

      unique case ({in_fire, data_pop})
        2'b10: data_count_q <= data_count_q + {{DataPtrW{1'b0}}, 1'b1};
        2'b01: data_count_q <= data_count_q - {{DataPtrW{1'b0}}, 1'b1};
        default: ;
      endcase
      unique case ({meta_push, meta_pop})
        2'b10: meta_count_q <= meta_count_q + {{MetaPtrW{1'b0}}, 1'b1};
        2'b01: meta_count_q <= meta_count_q - {{MetaPtrW{1'b0}}, 1'b1};
        default: ;
      endcase
      unique case ({first_fire, meta_pop})
        2'b10: frames_in_use_q <= frames_in_use_q + {{MetaPtrW{1'b0}}, 1'b1};
        2'b01: frames_in_use_q <= frames_in_use_q - {{MetaPtrW{1'b0}}, 1'b1};
        default: ;
      endcase

      unique case (state_q)
        ST_IDLE: begin
          if (meta_count_q != '0) state_q <= ST_PREAMBLE;
        end
        ST_PREAMBLE: begin
          if (out_fire) begin
            state_q <= ST_DATA;
            out_pos_q <= 16'h0;
          end
        end
        ST_DATA: begin
          if (out_fire) begin
            if (m_eof_o) begin
              state_q <= ST_IFG;
              ifg_cnt_q <= 8'h0;
              out_pos_q <= 16'h0;
            end else begin
              out_pos_q <= out_pos_q + 16'd8;
            end
          end
        end
        ST_IFG: begin
          if (ifg_cnt_q == 8'(IfgBeats-1)) state_q <= ST_IDLE;
          else ifg_cnt_q <= ifg_cnt_q + 8'd1;
        end
        default: state_q <= ST_IDLE;
      endcase
    end
  end

  logic unused;
  assign unused = ^crc_value;

endmodule
