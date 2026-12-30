// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Correctness-first 64-bit Ethernet receive frame checker. Input is the
// aligned wire-octet stream produced by g6lc_net_mac_tx64: lane 0 is the
// first octet, preamble/SFD occupy the first full beat, and valid lanes are
// contiguous. Frames are store-and-forward complete before output. The
// checker strips preamble/SFD/FCS, verifies the Ethernet CRC residue, checks
// minimum/maximum frame length, and emits the padded frame payload in aligned
// beats with error status on the final beat. FCS-only trailing fifo beats are
// drained before the frame reservation is released.

module g6lc_net_mac_rx64 #(
    parameter integer DataDepthBeats = 256,
    parameter integer MetaDepth = 8,
    parameter integer MaxFrameBytes = 2048
) (
    input  logic        clk_i,
    input  logic        rst_ni,

    input  logic        s_valid_i,
    output logic        s_ready_o,
    input  logic [63:0] s_data_i,
    input  logic [3:0]  s_len_i,
    input  logic        s_sof_i,
    input  logic        s_eof_i,

    output logic        m_valid_o,
    input  logic        m_ready_i,
    output logic [63:0] m_data_o,
    output logic [3:0]  m_len_o,
    output logic        m_last_o,
    output logic        m_error_o,

    output logic        protocol_error_o
);

  localparam integer DataPtrW = $clog2(DataDepthBeats);
  localparam integer MetaPtrW = $clog2(MetaDepth);
  localparam logic [63:0] PreambleBeat = 64'hD555_5555_5555_5555;
  localparam logic [31:0] EthernetResidue = 32'hDEBB_20E3;

  typedef enum logic [1:0] {RX_SEARCH, RX_CAPTURE} rx_state_e;
  typedef enum logic [1:0] {OUT_IDLE, OUT_DATA, OUT_DRAIN} out_state_e;

  rx_state_e rx_state_q;
  out_state_e out_state_q;

  logic fifo_push_ready, fifo_pop_valid;
  logic [63:0] fifo_pop_data;
  logic [DataPtrW:0] fifo_level;

  logic [15:0] meta_len_mem [0:MetaDepth-1];
  logic meta_error_mem [0:MetaDepth-1];
  logic meta_extra_mem [0:MetaDepth-1];
  logic [MetaPtrW-1:0] meta_wptr_q, meta_rptr_q;
  logic [MetaPtrW:0] meta_count_q, frames_in_use_q;

  logic in_frame_q;
  logic [15:0] cap_len_q, cap_beats_q;
  logic frame_error_q;
  logic [15:0] out_pos_q;
  logic protocol_error_q;

  logic [31:0] crc_value, crc_next;
  logic meta_credit_ok;
  logic [15:0] cap_len_next, cap_beats_next, push_len, push_out_beats;
  logic push_error, push_extra;

  wire input_fire = s_valid_i && s_ready_o;
  wire preamble_fire = input_fire && (rx_state_q == RX_SEARCH) && s_sof_i &&
                       (s_len_i == 4'd8) && (s_data_i == PreambleBeat);
  wire capture_fire = input_fire && (rx_state_q == RX_CAPTURE);
  wire first_capture_fire = capture_fire && !in_frame_q;
  wire final_capture_fire = capture_fire && s_eof_i;

  assign meta_credit_ok = in_frame_q || (32'(frames_in_use_q) < MetaDepth);
  assign s_ready_o = (rx_state_q == RX_SEARCH) ? 1'b1 :
                     (fifo_push_ready && meta_credit_ok);
  assign protocol_error_o = protocol_error_q;

  // H-RL3 algebraic cancellation: collapse the 3 chained 16b adders
  // (cap_len_q + s_len_i -> -4 -> +7) into parallel single-stage adders.
  wire [15:0] cap_len_m4 = cap_len_q + {{12{s_len_i < 4'd4}}, (s_len_i - 4'd4)};
  wire [15:0] cap_len_p3 = cap_len_q + {11'h0, ({1'b0, s_len_i} + 5'd3)};
  wire        cap_gt4    = (|cap_len_q[15:3]) || (({2'b0, cap_len_q[2:0]} + {1'b0, s_len_i}) > 5'd4);
  assign cap_len_next    = cap_len_q + {12'h0, s_len_i};
  assign cap_beats_next  = cap_beats_q + 16'd1;
  assign push_len        = cap_gt4 ? cap_len_m4 : 16'd1;
  assign push_out_beats  = cap_gt4 ? {3'b0, cap_len_p3[15:3]} : 16'd1;
  assign push_extra      = cap_beats_next != push_out_beats;
  assign push_error      = frame_error_q || (crc_next != EthernetResidue) ||
                           (push_len < 16'd60) || (push_len > MaxFrameBytes[15:0]) ||
                           !cap_gt4;

  g6lc_net_crc32x8 i_crc (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .start_i(first_capture_fire), .valid_i(capture_fire),
    .data_i(s_data_i), .len_i(s_len_i),
    .crc_o(crc_value), .crc_next_o(crc_next), .fcs_o()
  );

  // Captured wire beats are frame-store-and-forward FIFO ordered. Keep the
  // data array behind the two-port SRAM macro boundary and use one-beat
  // readahead to hide synchronous read latency while streaming out.
  g6lc_net_sram_fifo #(
    .Depth(DataDepthBeats), .DataWidth(64), .PtrW(DataPtrW)
  ) i_data_fifo (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .push_valid_i(capture_fire), .push_ready_o(fifo_push_ready), .push_data_i(s_data_i),
    .pop_valid_o(fifo_pop_valid), .pop_ready_i(data_pop), .pop_data_o(fifo_pop_data),
    .level_o(fifo_level)
  );

  wire [15:0] cur_frame_len = meta_len_mem[meta_rptr_q];
  wire cur_frame_error = meta_error_mem[meta_rptr_q];
  wire cur_frame_extra = meta_extra_mem[meta_rptr_q];
  wire out_fire = m_valid_o && m_ready_i;
  wire out_last = ({1'b0, cur_frame_len} - {2'h0, out_pos_q}) <= 18'd8;
  wire out_data_pop = out_fire && (out_state_q == OUT_DATA);
  wire drain_pop = (out_state_q == OUT_DRAIN) && fifo_pop_valid;
  wire data_pop = out_data_pop || drain_pop;
  wire meta_pop = (out_fire && (out_state_q == OUT_DATA) && out_last && !cur_frame_extra) ||
                  drain_pop;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rx_state_q <= RX_SEARCH;
      out_state_q <= OUT_IDLE;
      meta_wptr_q <= '0;
      meta_rptr_q <= '0;
      meta_count_q <= '0;
      frames_in_use_q <= '0;
      in_frame_q <= 1'b0;
      cap_len_q <= 16'h0;
      cap_beats_q <= 16'h0;
      frame_error_q <= 1'b0;
      out_pos_q <= 16'h0;
      protocol_error_q <= 1'b0;
    end else begin
      if (preamble_fire) begin
        rx_state_q <= RX_CAPTURE;
        cap_len_q <= 16'h0;
        cap_beats_q <= 16'h0;
        frame_error_q <= 1'b0;
      end else if (capture_fire) begin
        cap_len_q <= cap_len_next;
        cap_beats_q <= cap_beats_next;
        in_frame_q <= !s_eof_i;
        if ((s_len_i == 4'd0) || (!s_eof_i && s_len_i != 4'd8) ||
            (cap_len_next > (MaxFrameBytes[15:0] + 16'd4))) begin
          frame_error_q <= 1'b1;
          protocol_error_q <= 1'b1;
        end
        if (s_eof_i) begin
          rx_state_q <= RX_SEARCH;
          meta_len_mem[meta_wptr_q] <= push_len;
          meta_error_mem[meta_wptr_q] <= push_error;
          meta_extra_mem[meta_wptr_q] <= push_extra;
          meta_wptr_q <= meta_wptr_q + {{(MetaPtrW-1){1'b0}}, 1'b1};
        end
      end else if (input_fire && rx_state_q == RX_SEARCH) begin
        // Idle or malformed bytes outside a frame are ignored by design.
      end

      if (meta_pop) meta_rptr_q <= meta_rptr_q + {{(MetaPtrW-1){1'b0}}, 1'b1};

      unique case ({final_capture_fire, meta_pop})
        2'b10: meta_count_q <= meta_count_q + {{MetaPtrW{1'b0}}, 1'b1};
        2'b01: meta_count_q <= meta_count_q - {{MetaPtrW{1'b0}}, 1'b1};
        default: ;
      endcase
      unique case ({first_capture_fire, meta_pop})
        2'b10: frames_in_use_q <= frames_in_use_q + {{MetaPtrW{1'b0}}, 1'b1};
        2'b01: frames_in_use_q <= frames_in_use_q - {{MetaPtrW{1'b0}}, 1'b1};
        default: ;
      endcase

      unique case (out_state_q)
        OUT_IDLE: begin
          if (meta_count_q != '0) begin
            out_state_q <= OUT_DATA;
            out_pos_q <= 16'h0;
          end
        end
        OUT_DATA: begin
          if (out_fire) begin
            if (out_last) begin
              out_pos_q <= 16'h0;
              out_state_q <= cur_frame_extra ? OUT_DRAIN : OUT_IDLE;
            end else begin
              out_pos_q <= out_pos_q + 16'd8;
            end
          end
        end
        OUT_DRAIN: begin
          if (fifo_pop_valid) out_state_q <= OUT_IDLE;
        end
        default: out_state_q <= OUT_IDLE;
      endcase
    end
  end

  always_comb begin
    m_valid_o = 1'b0;
    m_data_o = fifo_pop_data;
    if (({1'b0, cur_frame_len} - {2'h0, out_pos_q}) >= 18'd8) m_len_o = 4'd8;
    else m_len_o = 4'(cur_frame_len - {1'b0, out_pos_q});
    m_last_o = 1'b0;
    m_error_o = 1'b0;
    if (out_state_q == OUT_DATA) begin
      m_valid_o = fifo_pop_valid;
      m_last_o = out_last;
      m_error_o = out_last && cur_frame_error;
    end
  end

  logic unused;
  assign unused = ^crc_value;

endmodule
