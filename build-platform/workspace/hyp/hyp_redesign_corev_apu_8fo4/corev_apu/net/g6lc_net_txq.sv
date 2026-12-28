// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Correctness-first virtio-net TX queue engine for one split virtqueue.
// It walks one descriptor chain at a time, copies the Ethernet payload into
// a bounded store-and-forward buffer using pipelined exact-length read chunks,
// and emits that payload as a contiguous frame
// stream, then publishes the used-ring element. Packet data is stored in a
// two-port SRAM-backed packet RAM; a four-entry readahead pipeline hides the
// synchronous macro read latency during emission.

module g6lc_net_txq #(
    parameter integer MaxPacketBytes = 2048,
    parameter integer MaxChainDesc = 8,
    parameter integer PayloadReadDepth = 8,
    parameter bit WideOutput = 1'b0,
    parameter bit ChecksumEn = 1'b1
) (
    input  logic        clk_i,
    input  logic        rst_ni,

    input  logic        enable_i,
    input  logic        checksum_en_i,
    input  logic        notify_i,
    output logic        notify_clear_o,
    input  logic [63:0] desc_base_i,
    input  logic [63:0] avail_base_i,
    input  logic [63:0] used_base_i,
    input  logic [15:0] queue_num_i,

    output logic        mem_req_valid_o,
    input  logic        mem_req_ready_i,
    output logic        mem_req_write_o,
    output logic [63:0] mem_addr_o,
    output logic [2:0]  mem_len_o,
    output logic [63:0] mem_wdata_o,
    output logic [7:0]  mem_wstrb_o,
    input  logic        mem_rsp_valid_i,
    input  logic [63:0] mem_rdata_i,

    output logic        frame_valid_o,
    input  logic        frame_ready_i,
    output logic [7:0]  frame_data_o,
    output logic [63:0] frame8_data_o,
    output logic [3:0]  frame8_len_o,
    output logic        frame_last_o,

    output logic        used_event_o,
    output logic [15:0] last_avail_o,
    output logic        busy_o,
    output logic        fault_o
);

  typedef enum logic [4:0] {
    S_IDLE, S_AVIDX_REQ, S_AVIDX_WAIT, S_AVAIL_REQ, S_AVAIL_WAIT,
    S_DADDR_REQ, S_DADDR_WAIT, S_DMETA_REQ, S_DMETA_WAIT,
    S_HDR0_REQ, S_HDR0_WAIT, S_HDR1_REQ, S_HDR1_WAIT,
    S_PAYLOAD_RUN, S_CHAIN,
    S_EMIT, S_PUB_ID, S_PUB_LEN, S_PUB_IDX, S_PUB_WAIT, S_DONE
  } state_e;

  state_e state_q;
  logic [15:0] last_avail_q, ring_pos_q, used_idx_q, used_pos_q;
  logic [63:0] used_elem_q;
  logic [15:0] avail_idx_q, head_q, desc_idx_q, first_head_q;
  logic [63:0] desc_addr_q, payload_addr_q;
  logic [31:0] desc_len_q, payload_left_q;
  logic [15:0] desc_flags_q, desc_next_q;
  logic desc_first_captured_q;
  logic avail_first_captured_q, avail_has_new_q;
  logic [3:0] chain_count_q;
  logic [15:0] pkt_len_q, emit_pos_q;
  logic fault_q, drop_q;
  logic [7:0]  virtio_flags_q, virtio_gso_q;
  logic [15:0] csum_start_q, csum_offset_q;
  logic [16:0] csum_ins_pos_q, csum_ins_pos1_q;
  logic        csum_started_q;

  // Four-entry emission readahead for the synchronous packet SRAM. Entries are
  // whole aligned 64-bit packet words. Byte mode consumes one word over up to
  // eight output beats; wide mode normally consumes one word per beat. Four
  // entries give the one-cycle macro read latency enough slack to sustain one
  // wide beat per cycle even when a response, a pop, and a new prefetch occur
  // in the same cycle.
  logic [63:0] emit_buf_q [0:3];
  logic [2:0] emit_buf_count_q;
  logic [1:0] emit_buf_rptr_q, emit_buf_wptr_q;
  logic emit_read_outstanding_q;
  logic [8:0] emit_read_ptr_q;
  logic pram_write_valid, pram_read_req, pram_read_valid;
  logic [63:0] pram_write_data, pram_read_data;
  logic [3:0] pram_write_len;

  localparam integer PlPtrW = (PayloadReadDepth > 1) ? $clog2(PayloadReadDepth) : 1;
  localparam logic [PlPtrW:0] PayloadDepthCount = (PlPtrW+1)'(PayloadReadDepth);
  logic [2:0] pl_len_q [PayloadReadDepth];
  logic [PlPtrW-1:0] pl_wptr_q, pl_rptr_q;
  logic [PlPtrW:0] pl_count_q;
  logic pl_full, payload_read_fire, payload_read_rsp;
  logic [2:0] wr_outstanding_q;

  wire desc_fire = mem_req_valid_o && mem_req_ready_i && !mem_req_write_o;
  wire wr_fire   = mem_req_valid_o && mem_req_ready_i && mem_req_write_o;
  wire wr_rsp    = mem_rsp_valid_i && (wr_outstanding_q != 3'd0);
  wire [15:0] used_idx_next = used_idx_q + 16'd1;

  assign pl_full = pl_count_q == PayloadDepthCount;
  assign payload_read_fire = desc_fire && (state_q == S_PAYLOAD_RUN);
  assign payload_read_rsp = mem_rsp_valid_i && (state_q == S_PAYLOAD_RUN);

  function automatic logic [PlPtrW-1:0] pl_ptr_next(input logic [PlPtrW-1:0] ptr);
    if (ptr == PlPtrW'(PayloadReadDepth-1)) return '0;
    return ptr + 1'b1;
  endfunction

  assign busy_o = state_q != S_IDLE;
  assign fault_o = fault_q;
  assign last_avail_o = last_avail_q;
  wire [63:0] emit_word = emit_buf_q[emit_buf_rptr_q];
  wire frame_fire = frame_valid_o && frame_ready_i;
  wire emit_word_done = WideOutput ||
                        (emit_pos_q[2:0] == 3'd7) || frame_last_o;
  wire emit_word_pop = frame_fire && emit_word_done;

  // Precomputed per-packet checksum insertion word/lane match (A134) +
  // registered emit_rem_q down-counter (H-RL3) + parallel genvar lane muxes (H-PT2).
  wire tx_csum_active = ChecksumEn && checksum_en_i && virtio_flags_q[0];
  logic [16:0] emit_rem_q;
  wire emit_rem_ge8  = |emit_rem_q[16:3];
  wire emit_rem_le8  = !(|emit_rem_q[16:4]) && (!emit_rem_q[3] || !(|emit_rem_q[2:0]));
  wire csum_hi_word_hit = tx_csum_active && ({1'b0, emit_pos_q[15:3]} == csum_ins_pos_q[16:3]);
  wire csum_lo_word_hit = tx_csum_active && ({1'b0, emit_pos_q[15:3]} == csum_ins_pos1_q[16:3]);

  // H-PT1/A38: standalone checksum-metadata guard (18-bit wrap-safe) and
  // standalone p_emit_cnt always_ff so S_CHAIN never chains into emit counters.
  wire csum_meta_bad = (virtio_gso_q != 8'h0) ||
      (tx_csum_active &&
       ((csum_start_q >= pkt_len_q) ||
        (({1'b0, csum_ins_pos_q} + 18'd2) > {2'b00, pkt_len_q})));
  wire ev_emit_start = (state_q == S_CHAIN) && !drop_q && (payload_left_q == 0) &&
                       !desc_flags_q[0] && (pkt_len_q != 0) && !csum_meta_bad;
  wire ev_emit_step  = (state_q == S_EMIT) && frame_valid_o && frame_ready_i && !frame_last_o;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_emit_cnt
    if (!rst_ni) begin
      emit_pos_q <= 16'h0;
      emit_rem_q <= 17'h0;
    end else if (!enable_i) begin
      emit_pos_q <= 16'h0;
      emit_rem_q <= 17'h0;
    end else if (ev_emit_start) begin
      emit_pos_q <= 16'h0;
      emit_rem_q <= {1'b0, pkt_len_q};
    end else if (ev_emit_step) begin
      emit_pos_q <= emit_pos_q + (WideOutput ? 16'd8 : 16'd1);
      emit_rem_q <= emit_rem_q - (WideOutput ? 17'd8 : 17'd1);
    end
  end

  assign frame8_len_o = emit_rem_ge8 ? 4'd8 : {1'b0, emit_rem_q[2:0]};
  assign frame_last_o = WideOutput ? emit_rem_le8 : (emit_rem_q == 17'd1);

  logic [4:0]  csum_skip;
  logic [4:0]  csum_len5;
  logic [3:0]  csum_rsp_len;
  logic [63:0] csum_rsp_data;
  logic        csum_rsp_valid;
  logic [15:0] csum_sum, csum_checksum;
  logic        csum_done_unused;
  logic [16:0] csum_before_start;

  for (genvar gl = 0; gl < 8; gl++) begin : gen_tx_lane
    wire lane_valid = emit_rem_ge8 || (gl < int'(emit_rem_q[2:0]));
    wire hit_hi     = csum_hi_word_hit && (csum_ins_pos_q[2:0]  == 3'(gl));
    wire hit_lo     = csum_lo_word_hit && (csum_ins_pos1_q[2:0] == 3'(gl));
    assign frame8_data_o[gl*8 +: 8] = !lane_valid ? 8'h0 :
                                      hit_hi      ? csum_checksum[15:8] :
                                      hit_lo      ? csum_checksum[7:0]  :
                                                    emit_word[gl*8 +: 8];
  end
  assign frame_valid_o = (state_q == S_EMIT) && (emit_buf_count_q != 0);
  assign frame_data_o = (tx_csum_active && ({1'b0, emit_pos_q} == csum_ins_pos_q))  ? csum_checksum[15:8] :
                        (tx_csum_active && ({1'b0, emit_pos_q} == csum_ins_pos1_q)) ? csum_checksum[7:0]  :
                        emit_word[emit_pos_q[2:0]*8 +: 8];
  assign used_event_o = state_q == S_DONE;

  function automatic logic [15:0] wrap_inc(input logic [15:0] value,
                                           input logic [15:0] num);
    return (value + 16'd1 == num) ? 16'd0 : value + 16'd1;
  endfunction

  function automatic logic [63:0] used_elem_addr(input logic [15:0] pos);
    return used_base_i + 64'd4 + {45'h0, pos, 3'b000};
  endfunction

  logic [63:0] used_elem_a;
  assign used_elem_a = used_elem_q;


  function automatic logic [2:0] payload_chunk_len(input logic [31:0] remaining,
                                                   input logic [63:0] addr);
    logic [3:0] boundary_space;
    begin
      boundary_space = 4'd8 - {1'b0, addr[2:0]};
      if (remaining >= 32'(boundary_space))
        return boundary_space == 4'd8 ? 3'd0 : boundary_space[2:0];
      return remaining[2:0];
    end
  endfunction

  wire [3:0] payload_rsp_len = eff_len(pl_len_q[pl_rptr_q]);
  wire [16:0] payload_rsp_end = {1'b0, pkt_len_q} + {13'h0, payload_rsp_len};
  assign pram_write_valid = payload_read_rsp &&
                            (payload_rsp_end <= 17'(MaxPacketBytes));
  assign pram_write_data = mem_rdata_i;
  assign pram_write_len = payload_rsp_len;

  // Accumulate the transmitted transport checksum while payload bytes are
  // captured into store-and-forward packet RAM. Responses are contiguous and
  // in order. If a response starts before csum_start, strip that prefix by
  // shifting the right-packed memory data down into lane zero.
  wire [31:0] csum_insert_pos32 = {15'h0, csum_ins_pos_q};

  always_comb begin
    csum_before_start = {1'b0, csum_start_q} - {1'b0, pkt_len_q};
    csum_skip = 5'd0;
    if (pkt_len_q < csum_start_q) begin
      if (csum_before_start < 17'(payload_rsp_len)) csum_skip = 5'(csum_before_start);
      else csum_skip = 5'(payload_rsp_len);
    end
  end
  assign csum_len5 = (5'(payload_rsp_len) > csum_skip) ?
                     (5'(payload_rsp_len) - csum_skip) : 5'd0;
  assign csum_rsp_len = csum_len5[3:0];
  always_comb begin
    unique case (csum_skip[2:0])
      3'd0: csum_rsp_data = mem_rdata_i;
      3'd1: csum_rsp_data = {8'h0,  mem_rdata_i[63:8]};
      3'd2: csum_rsp_data = {16'h0, mem_rdata_i[63:16]};
      3'd3: csum_rsp_data = {24'h0, mem_rdata_i[63:24]};
      3'd4: csum_rsp_data = {32'h0, mem_rdata_i[63:32]};
      3'd5: csum_rsp_data = {40'h0, mem_rdata_i[63:40]};
      3'd6: csum_rsp_data = {48'h0, mem_rdata_i[63:48]};
      default: csum_rsp_data = {56'h0, mem_rdata_i[63:56]};
    endcase
  end
  assign csum_rsp_valid = payload_read_rsp && tx_csum_active &&
                          (csum_rsp_len != 0);

  g6lc_net_csum16x8 i_tx_csum (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .valid_i(csum_rsp_valid), .first_i(!csum_started_q), .last_i(1'b0),
    .data_i(csum_rsp_data), .len_i(csum_rsp_len),
    .sum_o(csum_sum), .checksum_o(csum_checksum), .done_o(csum_done_unused)
  );

  wire [8:0] pkt_last_word = 9'((pkt_len_q - 16'd1) >> 3);
  wire [3:0] emit_pipe_used = {1'b0, emit_buf_count_q} +
                              {3'b000, emit_read_outstanding_q};
  assign pram_read_req = (state_q == S_EMIT) &&
                         (emit_read_ptr_q <= pkt_last_word) &&
                         (emit_pipe_used < 4'd4);

  g6lc_net_packet_ram #(
    .ByteDepth(MaxPacketBytes)
  ) i_packet_ram (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .write_valid_i(pram_write_valid), .write_byte_addr_i(pkt_len_q),
    .write_data_i(pram_write_data), .write_len_i(pram_write_len),
    .read_valid_i(pram_read_req), .read_word_addr_i(emit_read_ptr_q[7:0]),
    .read_ready_o(), .read_valid_o(pram_read_valid), .read_data_o(pram_read_data)
  );

  // Memory request mux. Reads are exact-length little-endian accesses in this
  // leaf abstraction; writes are naturally aligned strobed 32/16-bit fields.
  always_comb begin
    mem_req_valid_o = 1'b0;
    mem_req_write_o = 1'b0;
    mem_addr_o = 64'h0;
    mem_len_o = 3'd0;
    mem_wdata_o = 64'h0;
    mem_wstrb_o = 8'h0;
    unique case (state_q)
      S_AVIDX_REQ: begin
        mem_req_valid_o = 1'b1;
        mem_addr_o = avail_base_i + 64'd2;
        mem_len_o = 3'd2;
      end
      S_AVAIL_REQ: begin
        mem_req_valid_o = 1'b1;
        mem_addr_o = avail_base_i + 64'd4 + (64'(ring_pos_q) << 1);
        mem_len_o = 3'd2;
      end
      S_DADDR_REQ: begin
        mem_req_valid_o = 1'b1;
        mem_addr_o = desc_base_i + (64'(desc_idx_q) << 4);
        mem_len_o = 3'd0; // zero encodes eight bytes in this leaf interface
      end
      S_DMETA_REQ: begin
        mem_req_valid_o = 1'b1;
        mem_addr_o = desc_base_i + (64'(desc_idx_q) << 4) + 64'd8;
        mem_len_o = 3'd0;
      end
      S_HDR0_REQ: begin
        mem_req_valid_o = 1'b1;
        mem_addr_o = desc_addr_q;
        mem_len_o = 3'd0; // virtio header bytes 0..7
      end
      S_HDR1_REQ: begin
        mem_req_valid_o = 1'b1;
        mem_addr_o = desc_addr_q + 64'd8;
        mem_len_o = 3'd2; // csum_offset bytes 8..9
      end
      S_PAYLOAD_RUN: begin
        mem_req_valid_o = !drop_q && !pl_full && (payload_left_q != 0);
        mem_addr_o = payload_addr_q;
        mem_len_o = payload_chunk_len(payload_left_q, payload_addr_q);
      end
      S_PUB_ID: begin
        mem_req_valid_o = 1'b1;
        mem_req_write_o = 1'b1;
        mem_addr_o = used_elem_a & ~64'h7;
        mem_wstrb_o = used_elem_a[2] ? 8'hf0 : 8'h0f;
        mem_wdata_o = used_elem_a[2] ? {{16'h0, first_head_q},32'h0}
                                                    : {32'h0,{16'h0, first_head_q}};
      end
      S_PUB_LEN: begin
        mem_req_valid_o = 1'b1;
        mem_req_write_o = 1'b1;
        mem_addr_o = (used_elem_a + 64'd4) & ~64'h7;
        mem_wstrb_o = used_elem_a[2] ? 8'h0f : 8'hf0;
        mem_wdata_o = 64'h0; // TX completion length is zero by convention
      end
      S_PUB_IDX: begin
        mem_req_valid_o = 1'b1;
        mem_req_write_o = 1'b1;
        mem_addr_o = used_base_i & ~64'h7;
        mem_wstrb_o = used_base_i[2] ? 8'hc0 : 8'h0c;
        mem_wdata_o = used_base_i[2] ? {used_idx_next,48'h0}
                                     : 64'(used_idx_next) << 16;
      end
      default: ;
    endcase
  end

  function automatic logic [3:0] eff_len(input logic [2:0] len);
    return len == 0 ? 4'd8 : {1'b0, len};
  endfunction

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      emit_buf_count_q <= 3'd0;
      emit_buf_rptr_q <= 2'd0;
      emit_buf_wptr_q <= 2'd0;
      emit_read_outstanding_q <= 1'b0;
      emit_read_ptr_q <= 9'd0;
    end else if (!enable_i || state_q != S_EMIT) begin
      emit_buf_count_q <= 3'd0;
      emit_buf_rptr_q <= 2'd0;
      emit_buf_wptr_q <= 2'd0;
      emit_read_outstanding_q <= 1'b0;
      emit_read_ptr_q <= 9'd0;
    end else begin
      if (pram_read_valid) begin
        emit_buf_q[emit_buf_wptr_q] <= pram_read_data;
        emit_buf_wptr_q <= emit_buf_wptr_q + 2'd1;
      end
      if (emit_word_pop) emit_buf_rptr_q <= emit_buf_rptr_q + 2'd1;

      unique case ({pram_read_valid, emit_word_pop})
        2'b10: emit_buf_count_q <= emit_buf_count_q + 3'd1;
        2'b01: emit_buf_count_q <= emit_buf_count_q - 3'd1;
        default: emit_buf_count_q <= emit_buf_count_q;
      endcase

      unique case ({pram_read_req, pram_read_valid})
        2'b10: emit_read_outstanding_q <= 1'b1;
        2'b01: emit_read_outstanding_q <= 1'b0;
        default: emit_read_outstanding_q <= emit_read_outstanding_q;
      endcase
      if (pram_read_req) emit_read_ptr_q <= emit_read_ptr_q + 9'd1;
    end
  end

  // H-PT1 + A146: isolate 224-bit descriptor/payload address & length registers
  // (`used_elem_q`, `desc_addr_q`, `payload_addr_q`, `payload_left_q`) out of the
  // 36-LHS main FSM (<15.5 FO4!).
  wire ue_cap_ev    = enable_i && (state_q == S_AVAIL_WAIT) && mem_rsp_valid_i && avail_has_new_q;
  wire da_cap_ev    = enable_i && mem_rsp_valid_i &&
                      ((state_q == S_DADDR_WAIT) || (state_q == S_DMETA_REQ));
  wire dm_wait_ev   = enable_i && (state_q == S_DMETA_WAIT) && mem_rsp_valid_i;
  wire dm_first_ev  = dm_wait_ev && (chain_count_q == 4'h0);
  wire dm_short_ev  = dm_first_ev && (mem_rdata_i[31:0] < 32'd12);
  wire dm_hdr_ev    = dm_first_ev && !(mem_rdata_i[31:0] < 32'd12);
  wire dm_cont_ev   = dm_wait_ev && (chain_count_q != 4'h0);
  wire pl_step_ev   = enable_i && (state_q == S_PAYLOAD_RUN) && payload_read_fire;

  wire [63:0] ue_addr_c      = used_elem_addr(used_pos_q);
  wire [63:0] daddr_p12_c    = desc_addr_q + 64'd12;
  wire [63:0] pl_addr_step_c = payload_addr_q + 64'(eff_len(mem_len_o));
  wire [31:0] dlen_m12_c     = mem_rdata_i[31:0] - 32'd12;
  wire [31:0] pl_left_step_c = payload_left_q - 32'(eff_len(mem_len_o));

  for (genvar b = 0; b < 8; b++) begin : gen_txq_ad64_b
    logic en_clr, ue_b, da_b, dh_b, dc_b, ps_b;
    assign en_clr = !enable_i;
    assign ue_b   = ue_cap_ev;
    assign da_b   = da_cap_ev;
    assign dh_b   = dm_hdr_ev;
    assign dc_b   = dm_cont_ev;
    assign ps_b   = pl_step_ev;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ue_b
      if (!rst_ni)     used_elem_q[b*8 +: 8] <= '0;
      else if (en_clr) used_elem_q[b*8 +: 8] <= '0;
      else if (ue_b)   used_elem_q[b*8 +: 8] <= ue_addr_c[b*8 +: 8];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_da_b
      if (!rst_ni)   desc_addr_q[b*8 +: 8] <= '0;
      else if (da_b) desc_addr_q[b*8 +: 8] <= mem_rdata_i[b*8 +: 8];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_pa_b
      if (!rst_ni)   payload_addr_q[b*8 +: 8] <= '0;
      else if (dh_b) payload_addr_q[b*8 +: 8] <= daddr_p12_c[b*8 +: 8];
      else if (dc_b) payload_addr_q[b*8 +: 8] <= desc_addr_q[b*8 +: 8];
      else if (ps_b) payload_addr_q[b*8 +: 8] <= pl_addr_step_c[b*8 +: 8];
    end
  end
  for (genvar b = 0; b < 4; b++) begin : gen_txq_pl32_b
    logic ds_b, dh_b, dc_b, ps_b;
    assign ds_b = dm_short_ev;
    assign dh_b = dm_hdr_ev;
    assign dc_b = dm_cont_ev;
    assign ps_b = pl_step_ev;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_pl_b
      if (!rst_ni)   payload_left_q[b*8 +: 8] <= '0;
      else if (ds_b) payload_left_q[b*8 +: 8] <= '0;
      else if (dh_b) payload_left_q[b*8 +: 8] <= dlen_m12_c[b*8 +: 8];
      else if (dc_b) payload_left_q[b*8 +: 8] <= mem_rdata_i[b*8 +: 8];
      else if (ps_b) payload_left_q[b*8 +: 8] <= pl_left_step_c[b*8 +: 8];
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= S_IDLE;
      last_avail_q <= 16'h0;
      ring_pos_q <= 16'h0;
      used_idx_q <= 16'h0;
      used_pos_q <= 16'h0;
      avail_idx_q <= 16'h0;
      head_q <= 16'h0;
      first_head_q <= 16'h0;
      desc_idx_q <= 16'h0;
      desc_len_q <= 32'h0;
      desc_flags_q <= 16'h0;
      desc_next_q <= 16'h0;
      chain_count_q <= 4'h0;
      desc_first_captured_q <= 1'b0;
      avail_first_captured_q <= 1'b0;
      avail_has_new_q <= 1'b0;
      pkt_len_q <= 16'h0;
      pl_wptr_q <= '0;
      pl_rptr_q <= '0;
      pl_count_q <= '0;
      fault_q <= 1'b0;
      drop_q <= 1'b0;
      virtio_flags_q <= 8'h0;
      virtio_gso_q <= 8'h0;
      csum_start_q <= 16'h0;
      csum_offset_q <= 16'h0;
      csum_ins_pos_q <= 17'h0;
      csum_ins_pos1_q <= 17'h0;
      csum_started_q <= 1'b0;
      wr_outstanding_q <= 3'd0;
      notify_clear_o <= 1'b0;
    end else begin
      notify_clear_o <= 1'b0;
      if (payload_read_fire) begin
        pl_len_q[pl_wptr_q] <= mem_len_o;
        pl_wptr_q <= pl_ptr_next(pl_wptr_q);
      end
      if (payload_read_rsp) pl_rptr_q <= pl_ptr_next(pl_rptr_q);
      if (state_q == S_IDLE) csum_started_q <= 1'b0;
      else if (csum_rsp_valid) csum_started_q <= 1'b1;
      unique case ({payload_read_fire, payload_read_rsp})
        2'b10: pl_count_q <= pl_count_q + 1'b1;
        2'b01: pl_count_q <= pl_count_q - 1'b1;
        default: pl_count_q <= pl_count_q;
      endcase
      unique case ({wr_fire, wr_rsp})
        2'b10: wr_outstanding_q <= wr_outstanding_q + 3'd1;
        2'b01: wr_outstanding_q <= wr_outstanding_q - 3'd1;
        default: wr_outstanding_q <= wr_outstanding_q;
      endcase
      if (!enable_i) begin
        state_q <= S_IDLE;
        last_avail_q <= 16'h0;
        ring_pos_q <= 16'h0;
        used_idx_q <= 16'h0;
        used_pos_q <= 16'h0;
        chain_count_q <= 4'h0;
        desc_first_captured_q <= 1'b0;
        avail_first_captured_q <= 1'b0;
        avail_has_new_q <= 1'b0;
        pkt_len_q <= 16'h0;
        pl_wptr_q <= '0;
        pl_rptr_q <= '0;
        pl_count_q <= '0;
        wr_outstanding_q <= 3'd0;
        fault_q <= 1'b0;
        drop_q <= 1'b0;
        virtio_flags_q <= 8'h0;
        virtio_gso_q <= 8'h0;
        csum_start_q <= 16'h0;
        csum_offset_q <= 16'h0;
        csum_started_q <= 1'b0;
      end else unique case (state_q)
        S_IDLE: begin
          drop_q <= 1'b0;
          pkt_len_q <= 16'h0;
          csum_started_q <= 1'b0;
          if (notify_i && queue_num_i != 0) begin
            notify_clear_o <= 1'b1;
            state_q <= S_AVIDX_REQ;
          end
        end

        S_AVIDX_REQ: if (desc_fire) begin
          avail_first_captured_q <= 1'b0;
          avail_has_new_q <= 1'b0;
          state_q <= S_AVAIL_REQ;
        end
        S_AVIDX_WAIT: if (mem_rsp_valid_i) begin
          avail_idx_q <= mem_rdata_i[15:0];
          avail_has_new_q <= mem_rdata_i[15:0] != last_avail_q;
          state_q <= S_AVAIL_WAIT;
        end

        S_AVAIL_REQ: begin
          // The avail-index response may return while the speculative avail
          // entry read is still being issued. Capture it rather than assuming
          // a minimum memory latency; the entry read is harmless if no new
          // descriptor is actually available.
          if (mem_rsp_valid_i) begin
            avail_idx_q <= mem_rdata_i[15:0];
            avail_has_new_q <= mem_rdata_i[15:0] != last_avail_q;
            avail_first_captured_q <= 1'b1;
          end
          if (desc_fire) begin
            state_q <= (avail_first_captured_q || mem_rsp_valid_i) ? S_AVAIL_WAIT : S_AVIDX_WAIT;
          end
        end
        S_AVAIL_WAIT: if (mem_rsp_valid_i) begin
          if (!avail_has_new_q) begin
            state_q <= S_IDLE;
          end else begin
            head_q <= mem_rdata_i[15:0];
            first_head_q <= mem_rdata_i[15:0];
            desc_idx_q <= mem_rdata_i[15:0];
            chain_count_q <= 4'h0;
            if (mem_rdata_i[15:0] >= queue_num_i) begin
              fault_q <= 1'b1;
              drop_q <= 1'b1;
              state_q <= S_PUB_ID;
            end else begin
              state_q <= S_DADDR_REQ;
            end
          end
        end

        S_DADDR_REQ: if (desc_fire) begin
          desc_first_captured_q <= 1'b0;
          state_q <= S_DMETA_REQ;
        end
        S_DADDR_WAIT: if (mem_rsp_valid_i) begin
          state_q <= S_DMETA_WAIT;
        end

        S_DMETA_REQ: begin
          if (mem_rsp_valid_i) begin
            desc_first_captured_q <= 1'b1;
          end
          if (desc_fire) begin
            state_q <= (desc_first_captured_q || mem_rsp_valid_i) ? S_DMETA_WAIT : S_DADDR_WAIT;
          end
        end
        S_DMETA_WAIT: if (mem_rsp_valid_i) begin
          desc_len_q <= mem_rdata_i[31:0];
          desc_flags_q <= mem_rdata_i[47:32];
          desc_next_q <= mem_rdata_i[63:48];
          chain_count_q <= chain_count_q + 4'd1;
          if (mem_rdata_i[47:35] != 0) begin
            fault_q <= 1'b1;
            drop_q <= 1'b1;
          end
          if (mem_rdata_i[34]) begin
            fault_q <= 1'b1;
            drop_q <= 1'b1;
          end

          if (chain_count_q == 0) begin
            if (mem_rdata_i[31:0] < 32'd12) begin
              fault_q <= 1'b1;
              drop_q <= 1'b1;
              state_q <= S_CHAIN;
            end else begin
              state_q <= S_HDR0_REQ;
            end
          end else begin
            state_q <= S_CHAIN;
          end
        end

        S_HDR0_REQ: if (desc_fire) state_q <= S_HDR0_WAIT;
        S_HDR0_WAIT: if (mem_rsp_valid_i) begin
          virtio_flags_q <= mem_rdata_i[7:0];
          virtio_gso_q <= mem_rdata_i[15:8];
          csum_start_q <= mem_rdata_i[63:48];
          state_q <= S_HDR1_REQ;
        end
        S_HDR1_REQ: if (desc_fire) state_q <= S_HDR1_WAIT;
        S_HDR1_WAIT: if (mem_rsp_valid_i) begin
          csum_offset_q <= mem_rdata_i[15:0];
          csum_ins_pos_q <= {1'b0, csum_start_q} + {1'b0, mem_rdata_i[15:0]};
          csum_ins_pos1_q <= {1'b0, csum_start_q} + {1'b0, mem_rdata_i[15:0]} + 17'd1;
          state_q <= S_CHAIN;
        end

        S_PAYLOAD_RUN: begin
          if (payload_read_rsp) begin
            if (payload_rsp_end > 17'(MaxPacketBytes)) begin
              fault_q <= 1'b1;
              drop_q <= 1'b1;
            end else begin
              pkt_len_q <= pkt_len_q + 16'(payload_rsp_len);
            end
          end
          if (drop_q || ((payload_left_q == 0) && (pl_count_q == 0))) begin
            state_q <= S_CHAIN;
          end
        end

        S_CHAIN: begin
          if (!drop_q && payload_left_q != 0) begin
            state_q <= S_PAYLOAD_RUN;
          end else if (!drop_q && desc_flags_q[0] && 32'(chain_count_q) < MaxChainDesc) begin
            if (desc_next_q == desc_idx_q || desc_next_q >= queue_num_i) begin
              fault_q <= 1'b1;
              drop_q <= 1'b1;
              state_q <= S_CHAIN;
            end else begin
              desc_idx_q <= desc_next_q;
              state_q <= S_DADDR_REQ;
            end
          end else if (!drop_q && desc_flags_q[0]) begin
            fault_q <= 1'b1;
            drop_q <= 1'b1;
            state_q <= S_PUB_ID;
          end else if (!drop_q && pkt_len_q != 0) begin
            // GSO is not offered by this controller. Validate the checksum
            // range before emission; malformed offload metadata is a driver
            // protocol fault and the packet is consumed/dropped rather than
            // emitted with a silently wrong checksum.
            if (csum_meta_bad) begin
              fault_q <= 1'b1;
              drop_q <= 1'b1;
              state_q <= S_PUB_ID;
            end else begin
              state_q <= S_EMIT;
            end
          end else begin
            state_q <= S_PUB_ID;
          end
        end

        S_EMIT: begin
          if (frame_valid_o && frame_ready_i && frame_last_o)
            state_q <= S_PUB_ID;
        end

        S_PUB_ID: if (wr_fire) state_q <= S_PUB_LEN;
        S_PUB_LEN: if (wr_fire) state_q <= S_PUB_IDX;
        S_PUB_IDX: if (wr_fire) begin
          used_idx_q <= used_idx_q + 16'd1;
          used_pos_q <= wrap_inc(used_pos_q, queue_num_i);
          last_avail_q <= last_avail_q + 16'd1;
          ring_pos_q <= wrap_inc(ring_pos_q, queue_num_i);
          state_q <= S_PUB_WAIT;
        end

        // The interrupt-visible used-ring update is not complete at request
        // acceptance. Wait for every published write completion (including
        // S_PUB_IDX) before raising the used event so payload, element, index,
        // interrupt and cache invalidation ordering are all enforced by DMA.
        S_PUB_WAIT: if ((wr_outstanding_q == 3'd0) ||
                        ((wr_outstanding_q == 3'd1) && mem_rsp_valid_i)) state_q <= S_DONE;

        S_DONE: begin
          // Completion of one batch entry is also the start of the next
          // packet context when the avail ring is re-checked. The emit/read
          // cursors must therefore reset here as well as in IDLE; otherwise a
          // batch of descriptors published behind one doorbell appends the
          // next payload to the packet that has just completed.
          drop_q <= 1'b0;
          pkt_len_q <= 16'h0;
          csum_started_q <= 1'b0;
          state_q <= enable_i ? S_AVIDX_REQ : S_IDLE;
        end
        default: state_q <= S_IDLE;
      endcase
    end
  end

endmodule
