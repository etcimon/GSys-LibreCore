// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Correctness-first virtio-net RX queue engine for one split virtqueue.
// Incoming frames are captured into a bounded SRAM-backed store-and-forward
// memory and written into driver-supplied WRITE descriptor chains after the
// modern 12-byte virtio-net header. A small readahead ring hides synchronous
// packet-RAM latency while preserving exact byte ordering.

module g6lc_net_rxq #(
    parameter integer MaxPacketBytes = 2048,
    parameter integer MaxChainDesc = 8,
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

    input  logic        rx_valid_i,
    output logic        rx_ready_o,
    input  logic [63:0] rx_data_i,
    input  logic [3:0]  rx_len_i,
    input  logic        rx_last_i,
    input  logic        rx_error_i,

    output logic        used_event_o,
    output logic [15:0] last_avail_o,
    output logic        busy_o,
    output logic        fault_o,
    output logic        packet_dropped_o
);

  typedef enum logic [4:0] {
    S_IDLE, S_AVIDX_REQ, S_AVIDX_WAIT, S_AVAIL_REQ, S_AVAIL_WAIT,
    S_DADDR_REQ, S_DADDR_WAIT, S_DMETA_REQ, S_DMETA_WAIT,
    S_WRITE_REQ, S_WRITE_DONE, S_CHAIN, S_PUB_ID, S_PUB_LEN, S_PUB_IDX,
    S_PUB_WAIT, S_DONE, S_WAIT_BUFFER
  } state_e;

  state_e state_q;
  logic [15:0] last_avail_q, ring_pos_q, used_idx_q, used_pos_q;
  logic [63:0] used_elem_q;
  logic [15:0] head_q, first_head_q, desc_idx_q;
  logic [63:0] desc_addr_q, write_addr_q;
  logic [31:0] desc_len_q, write_left_q;
  logic [15:0] desc_flags_q, desc_next_q;
  logic desc_first_captured_q;
  logic avail_first_captured_q, avail_has_new_q;
  logic [3:0] chain_count_q;
  logic [15:0] pkt_len_q, capture_len_q, write_seq_q;
  logic [63:0] rx_buf_q [0:3];
  logic [2:0] rx_buf_count_q;
  logic [1:0] rx_buf_rptr_q, rx_buf_wptr_q;
  logic rx_read_outstanding_q;
  logic [8:0] rx_read_ptr_q;
  logic pram_write_valid, pram_read_req, pram_read_valid;
  logic [63:0] pram_read_data;
  logic [3:0] write_len_q;
  logic capture_active_q, packet_pending_q, packet_drop_q, frame_drop_q;
  wire [16:0] rx_len_ext = {13'h0, rx_len_i};
  wire [16:0] rx_capture_next = {1'b0, capture_len_q} + rx_len_ext;
  wire rx_beat_overflow = rx_capture_next > MaxPacketBytes[16:0];
  wire rx_frame_drop_now = (rx_error_i && rx_last_i) || rx_beat_overflow;
  logic fault_q, fault_chain_q;
  logic [63:0] write_raw_addr_q;
  logic [63:0] write_batch_data;
  logic [7:0] write_batch_strb;
  logic [5:0] wr_outstanding_q;
  integer wsl;

  wire req_fire = mem_req_valid_o && mem_req_ready_i;
  wire wr_req_fire = req_fire && mem_req_write_o;
  wire wr_rsp_fire = mem_rsp_valid_i && (wr_outstanding_q != 6'd0);
  wire [15:0] used_idx_next = used_idx_q + 16'd1;
  wire [15:0] pkt_used_len = pkt_len_q + 16'd12;
  assign busy_o = state_q != S_IDLE || capture_active_q || packet_pending_q;
  assign fault_o = fault_q;
  assign packet_dropped_o = packet_drop_q;
  assign last_avail_o = last_avail_q;
  assign used_event_o = state_q == S_DONE;
  assign rx_ready_o = !packet_pending_q;

  function automatic logic [15:0] wrap_inc(input logic [15:0] value,
                                           input logic [15:0] num);
    return (value + 16'd1 == num) ? 16'd0 : value + 16'd1;
  endfunction

  function automatic logic [63:0] used_elem_addr(input logic [15:0] pos);
    return used_base_i + 64'd4 + {45'h0, pos, 3'b000};
  endfunction

  logic [63:0] used_elem_a;
  assign used_elem_a = used_elem_q;

  function automatic logic [3:0] write_batch_len(input logic [63:0] addr,
                                                 input logic [31:0] desc_left,
                                                 input logic [31:0] total_left);
    logic [3:0] align_space;
    logic [31:0] limit;
    begin
      align_space = 4'd8 - {1'b0, addr[2:0]};
      limit = {28'h0, align_space};
      if (desc_left < limit) limit = desc_left;
      if (total_left < limit) limit = total_left;
      return limit[3:0];
    end
  endfunction

  // Single-frame capture. Input beats carry one to eight valid low lanes and
  // are written contiguously through the byte-enabled packet-RAM port.
  // packet_drop_q is a sticky status bit, while frame_drop_q is per-frame so
  // A38 precomputed capture-length overflow/clamp
  wire        rx_cap_ovf   = (rx_capture_next > 17'(MaxPacketBytes));
  wire [15:0] rx_cap_clamp = rx_cap_ovf ? 16'(MaxPacketBytes) : rx_capture_next[15:0];

  // H-PT1 + A146: split capture flags, `capture_len_q`, and byte-sliced `pkt_len_q`
  // (breaks 36-bit compound guard broadcast at L157 -> <15 FO4!)
  wire rx_beat_fire = enable_i && rx_valid_i && rx_ready_o;
  wire rx_pkt_ok_ev = rx_beat_fire && rx_last_i && !rx_frame_drop_now &&
                      !(capture_active_q && frame_drop_q) && (rx_len_i != 4'd0) && !rx_cap_ovf;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rx_cap_flags
    if (!rst_ni) begin
      capture_active_q <= 1'b0;
      packet_pending_q <= 1'b0;
      packet_drop_q    <= 1'b0;
      frame_drop_q     <= 1'b0;
    end else if (enable_i) begin
      if (state_q == S_DONE) packet_pending_q <= 1'b0;
      if (rx_valid_i && rx_ready_o) begin
        capture_active_q <= !rx_last_i;
        frame_drop_q     <= (rx_len_i == 4'd0) || rx_frame_drop_now || (capture_active_q && frame_drop_q);
        if (rx_frame_drop_now || (rx_len_i == 4'd0)) packet_drop_q <= 1'b1;
        if (rx_pkt_ok_ev) packet_pending_q <= 1'b1;
      end
    end else begin
      capture_active_q <= 1'b0;
      packet_pending_q <= 1'b0;
      frame_drop_q     <= 1'b0;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rx_cap_len
    if (!rst_ni)              capture_len_q <= 16'h0;
    else if (!enable_i)       capture_len_q <= 16'h0;
    else if (rx_beat_fire)    capture_len_q <= rx_last_i ? 16'h0 : rx_cap_clamp;
  end

  for (genvar b = 0; b < 2; b++) begin : gen_pkt_len_b
    logic pk_b;
    assign pk_b = rx_pkt_ok_ev;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_pl_b
      if (!rst_ni)   pkt_len_q[b*8 +: 8] <= 8'h00;
      else if (pk_b) pkt_len_q[b*8 +: 8] <= rx_capture_next[b*8 +: 8];
    end
  end

  assign pram_write_valid = rx_valid_i && rx_ready_o && (rx_len_i != 4'd0) &&
                            (rx_capture_next <= 17'(MaxPacketBytes));

  g6lc_net_packet_ram #(
    .ByteDepth(MaxPacketBytes)
  ) i_packet_ram (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .write_valid_i(pram_write_valid), .write_byte_addr_i(capture_len_q),
    .write_data_i(rx_data_i), .write_len_i(rx_len_i),
    .read_valid_i(pram_read_req), .read_word_addr_i(rx_read_ptr_q[7:0]),
    .read_ready_o(), .read_valid_o(pram_read_valid), .read_data_o(pram_read_data)
  );

  // Payload-stream readahead. The host-visible byte stream starts with twelve
  // zero virtio-net header bytes, then consumes packet bytes in order. Ring
  // entry zero/one/etc. always corresponds to increasing aligned packet words;
  // rx_buf_rptr_q points at the lowest word not yet fully consumed.
  wire [8:0] rx_pkt_last_word = 9'((pkt_len_q - 16'd1) >> 3);
  wire [3:0] rx_pipe_used = {1'b0, rx_buf_count_q} +
                            {3'b000, rx_read_outstanding_q};
  assign pram_read_req = enable_i && packet_pending_q &&
                         (rx_read_ptr_q <= rx_pkt_last_word) &&
                         (rx_pipe_used < 4'd4);

  wire [3:0] chain_write_len = write_batch_len(write_addr_q, write_left_q,
                                               32'(pkt_len_q) + 32'd12 - 32'(write_seq_q));
  wire [3:0] batch_len_now = (state_q == S_CHAIN) ? chain_write_len : write_len_q;
  wire [15:0] batch_end_seq = write_seq_q + {12'h0, batch_len_now} - 16'd1;
  wire batch_has_payload = (batch_len_now != 0) && (batch_end_seq >= 16'd12);
  wire [15:0] batch_first_pidx = write_seq_q < 16'd12 ? 16'h0 : write_seq_q - 16'd12;
  wire [15:0] batch_end_pidx = batch_end_seq - 16'd12;
  wire [15:0] batch_first_word = batch_first_pidx >> 3;
  wire [15:0] batch_end_word = batch_end_pidx >> 3;
  wire [1:0] batch_required_words = !batch_has_payload ? 2'd0 :
      (batch_end_word == batch_first_word ? 2'd1 : 2'd2);
  wire rx_batch_ready = (batch_required_words == 0) ||
                        ({1'b0, batch_required_words} <= rx_buf_count_q);
  wire rx_write_fire = (state_q == S_WRITE_REQ) && req_fire && mem_req_write_o;
  wire rx_write_pop = rx_write_fire && batch_has_payload &&
                      ((batch_end_word != batch_first_word) ||
                       (batch_end_pidx[2:0] == 3'd7));

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rx_buf_count_q <= 3'd0;
      rx_buf_rptr_q <= 2'd0;
      rx_buf_wptr_q <= 2'd0;
      rx_read_outstanding_q <= 1'b0;
      rx_read_ptr_q <= 9'd0;
    end else if (!enable_i || !packet_pending_q) begin
      rx_buf_count_q <= 3'd0;
      rx_buf_rptr_q <= 2'd0;
      rx_buf_wptr_q <= 2'd0;
      rx_read_outstanding_q <= 1'b0;
      rx_read_ptr_q <= 9'd0;
    end else begin
      if (pram_read_valid) begin
        rx_buf_q[rx_buf_wptr_q] <= pram_read_data;
        rx_buf_wptr_q <= rx_buf_wptr_q + 2'd1;
      end
      if (rx_write_pop) rx_buf_rptr_q <= rx_buf_rptr_q + 2'd1;

      unique case ({pram_read_valid, rx_write_pop})
        2'b10: rx_buf_count_q <= rx_buf_count_q + 3'd1;
        2'b01: rx_buf_count_q <= rx_buf_count_q - 3'd1;
        default: rx_buf_count_q <= rx_buf_count_q;
      endcase

      unique case ({pram_read_req, pram_read_valid})
        2'b10: rx_read_outstanding_q <= 1'b1;
        2'b01: rx_read_outstanding_q <= 1'b0;
        default: rx_read_outstanding_q <= rx_read_outstanding_q;
      endcase
      if (pram_read_req) rx_read_ptr_q <= rx_read_ptr_q + 9'd1;
    end
  end

  // Validate simple IPv4 TCP/UDP transport checksums while the frame is
  // captured. DATA_VALID is only metadata: malformed/unsupported packets are
  // still delivered with flags clear so the driver performs its normal
  // validation. Packets must never be dropped solely for a bad checksum.
  logic rx_csum_done_impl, rx_csum_supported_impl, rx_csum_valid_impl;
  wire rx_csum_active = ChecksumEn && checksum_en_i;
  wire rx_csum_done = rx_csum_active ? rx_csum_done_impl : 1'b1;
  wire rx_csum_valid = rx_csum_active && rx_csum_valid_impl;
  generate
    if (ChecksumEn) begin : gen_rx_csum
      g6lc_net_rx_csum16x8 i_rx_csum (
        .clk_i(clk_i), .rst_ni(rst_ni),
        .valid_i(rx_csum_active && rx_valid_i && rx_ready_o), .data_i(rx_data_i),
        .len_i(rx_len_i), .last_i(rx_last_i),
        .done_o(rx_csum_done_impl), .supported_o(rx_csum_supported_impl),
        .csum_valid_o(rx_csum_valid_impl)
      );
    end else begin : gen_no_rx_csum
      assign rx_csum_done_impl = 1'b1;
      assign rx_csum_supported_impl = 1'b0;
      assign rx_csum_valid_impl = 1'b0;
    end
  endgenerate

  function automatic logic [7:0] write_source_byte(input logic [15:0] seq);
    logic [15:0] idx;
    logic [1:0] next_ptr;
    begin
      if (seq == 16'd0) return rx_csum_valid ? 8'h02 : 8'h00;
      if (seq < 16'd12) return 8'h00;
      idx = seq - 16'd12;
      next_ptr = rx_buf_rptr_q + 2'd1;
      if ((idx >> 3) == batch_first_word)
        return rx_buf_q[rx_buf_rptr_q][idx[2:0]*8 +: 8];
      return rx_buf_q[next_ptr][idx[2:0]*8 +: 8];
    end
  endfunction

  // Memory request mux. Reads use exact-length leaf accesses. Payload writes
  // are batched up to the next eight-byte boundary and encoded as naturally
  // aligned strobed 64-bit writes. This preserves the single-beat DMA seam
  // while removing the byte-per-request bottleneck from the RX data path.
  always_comb begin
    mem_req_valid_o = 1'b0;
    mem_req_write_o = 1'b0;
    mem_addr_o = 64'h0;
    mem_len_o = 3'd0;
    mem_wdata_o = 64'h0;
    mem_wstrb_o = 8'h0;
    write_batch_data = 64'h0;
    write_batch_strb = 8'h0;
    for (wsl = 0; wsl < 8; wsl++) begin
      if (wsl < write_len_q) begin
        write_batch_strb[wsl] = 1'b1;
        write_batch_data[wsl*8 +: 8] = write_source_byte(write_seq_q + 16'(wsl));
      end
    end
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
        mem_req_valid_o = (wr_outstanding_q == 6'd0);
        mem_addr_o = desc_base_i + (64'(desc_idx_q) << 4);
        mem_len_o = 3'd0;
      end
      S_DMETA_REQ: begin
        mem_req_valid_o = 1'b1;
        mem_addr_o = desc_base_i + (64'(desc_idx_q) << 4) + 64'd8;
        mem_len_o = 3'd0;
      end
      S_WRITE_REQ: begin
        mem_req_valid_o = rx_csum_done;
        mem_req_write_o = 1'b1;
        mem_addr_o = write_raw_addr_q & ~64'h7;
        mem_len_o = write_len_q == 4'd8 ? 3'd0 : write_len_q[2:0];
        mem_wstrb_o = write_batch_strb << write_raw_addr_q[2:0];
        mem_wdata_o = write_batch_data << ({29'h0, write_raw_addr_q[2:0], 3'b000});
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
        mem_wdata_o = used_elem_a[2] ? {32'h0,fault_chain_q ? 32'h0 : {16'h0, pkt_used_len}}
                                     : {fault_chain_q ? 32'h0 : {16'h0, (pkt_len_q + 16'd12)},32'h0};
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

  wire [63:0] next_write_addr = write_addr_q + 64'(write_len_q);
  wire [31:0] next_write_left = write_left_q - 32'(write_len_q);
  wire [15:0] next_write_seq  = write_seq_q + 16'(write_len_q);
  wire [2:0]  rx_buf_count_next = rx_buf_count_q + (pram_read_valid ? 3'd1 : 3'd0) -
                                  (rx_write_pop ? 3'd1 : 3'd0);
  wire [15:0] next_pidx = next_write_seq - 16'd12;
  wire [2:0]  next_req_words = (next_pidx[2:0] == 3'd0) ? 3'd1 : 3'd2;
  wire        can_stream_next8 = !fault_chain_q &&
                                 (next_write_addr[2:0] == 3'd0) &&
                                 (next_write_left >= 32'd8) &&
                                 (next_write_seq >= 16'd12) &&
                                 ({1'b0, next_write_seq} + 17'd8 <= {1'b0, pkt_used_len}) &&
                                 (rx_buf_count_next >= next_req_words);

  // H-PT1: standalone write-once descriptor-fetch metadata domain
  // (isolates head/used_elem/desc_addr/len/flags/next from the 26-LHS write FSM).
  wire ev_avail_accept = enable_i && (state_q == S_AVAIL_WAIT) && mem_rsp_valid_i && avail_has_new_q;
  wire ev_daddr_cap    = enable_i && mem_rsp_valid_i &&
                         ((state_q == S_DADDR_WAIT) || (state_q == S_DMETA_REQ));
  wire ev_dmeta_cap    = enable_i && (state_q == S_DMETA_WAIT) && mem_rsp_valid_i;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rx_desc_meta
    if (!rst_ni) begin
      used_elem_q  <= 64'h0;
      head_q       <= 16'h0;
      first_head_q <= 16'h0;
      desc_addr_q  <= 64'h0;
      desc_len_q   <= 32'h0;
      desc_flags_q <= 16'h0;
      desc_next_q  <= 16'h0;
    end else if (!enable_i) begin
      used_elem_q  <= 64'h0;
    end else begin
      if (ev_avail_accept) begin
        head_q       <= mem_rdata_i[15:0];
        first_head_q <= mem_rdata_i[15:0];
        used_elem_q  <= used_elem_addr(used_pos_q);
      end
      if (ev_daddr_cap) begin
        desc_addr_q <= mem_rdata_i;
      end
      if (ev_dmeta_cap) begin
        desc_len_q   <= mem_rdata_i[31:0];
        desc_flags_q <= mem_rdata_i[47:32];
        desc_next_q  <= mem_rdata_i[63:48];
      end
    end
  end

  // H-PT1: standalone write-engine datapath domain (eliminates 64b write_addr_q
  // + 32b write_left_q muxing from the FSM always_ff and dead len==0 clamp).
  wire ev_wr_load  = enable_i && (state_q == S_DMETA_WAIT) && mem_rsp_valid_i;
  wire ev_wr_kick  = enable_i && (state_q == S_CHAIN) && !fault_chain_q &&
                     (write_seq_q < pkt_used_len) && (write_left_q != 0) && rx_batch_ready;
  wire ev_wr_step  = enable_i && (state_q == S_WRITE_REQ) && req_fire && mem_req_write_o;
  wire ev_wr_reset = !enable_i || (state_q == S_IDLE);

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rx_write_dp
    if (!rst_ni) begin
      write_addr_q     <= 64'h0;
      write_left_q     <= 32'h0;
      write_raw_addr_q <= 64'h0;
      write_seq_q      <= 16'h0;
      write_len_q      <= 4'h0;
    end else if (ev_wr_reset) begin
      write_seq_q <= 16'h0;
      write_len_q <= 4'h0;
    end else if (ev_wr_load) begin
      write_addr_q <= desc_addr_q;
      write_left_q <= mem_rdata_i[31:0];
    end else if (ev_wr_kick) begin
      write_len_q      <= chain_write_len;
      write_raw_addr_q <= write_addr_q;
    end else if (ev_wr_step) begin
      write_addr_q <= next_write_addr;
      write_left_q <= next_write_left;
      write_seq_q  <= next_write_seq;
      if (can_stream_next8) begin
        write_len_q      <= 4'd8;
        write_raw_addr_q <= next_write_addr;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= S_IDLE;
      last_avail_q <= 16'h0;
      ring_pos_q <= 16'h0;
      used_idx_q <= 16'h0;
      used_pos_q <= 16'h0;
      desc_idx_q <= 16'h0;
      chain_count_q <= 4'h0;
      desc_first_captured_q <= 1'b0;
      avail_first_captured_q <= 1'b0;
      avail_has_new_q <= 1'b0;
      fault_q <= 1'b0;
      fault_chain_q <= 1'b0;
      wr_outstanding_q <= 6'd0;
      notify_clear_o <= 1'b0;
    end else begin
      notify_clear_o <= 1'b0;
      unique case ({wr_req_fire, wr_rsp_fire})
        2'b10: wr_outstanding_q <= wr_outstanding_q + 6'd1;
        2'b01: wr_outstanding_q <= wr_outstanding_q - 6'd1;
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
        fault_q <= 1'b0;
        fault_chain_q <= 1'b0;
        wr_outstanding_q <= 6'd0;
      end else unique case (state_q)
        S_IDLE: begin
          fault_chain_q <= 1'b0;
          if (notify_i) notify_clear_o <= 1'b1;
          if (packet_pending_q && queue_num_i != 0) state_q <= S_AVIDX_REQ;
        end

        S_AVIDX_REQ: if (req_fire && !mem_req_write_o) begin
          avail_first_captured_q <= 1'b0;
          avail_has_new_q <= 1'b0;
          state_q <= S_AVAIL_REQ;
        end
        S_AVIDX_WAIT: if (mem_rsp_valid_i) begin
          avail_has_new_q <= mem_rdata_i[15:0] != last_avail_q;
          state_q <= S_AVAIL_WAIT;
        end

        S_WAIT_BUFFER: begin
          if (notify_i) begin
            notify_clear_o <= 1'b1;
            state_q <= S_AVIDX_REQ;
          end
        end

        S_AVAIL_REQ: begin
          // The avail-index response may return while the speculative avail
          // entry read is still being issued. Capture it rather than assuming
          // a minimum memory latency; the entry read is harmless if no new
          // RX buffer is actually available.
          if (mem_rsp_valid_i) begin
            avail_has_new_q <= mem_rdata_i[15:0] != last_avail_q;
            avail_first_captured_q <= 1'b1;
          end
          if (req_fire && !mem_req_write_o) begin
            state_q <= (avail_first_captured_q || mem_rsp_valid_i) ? S_AVAIL_WAIT : S_AVIDX_WAIT;
          end
        end
        S_AVAIL_WAIT: if (mem_rsp_valid_i) begin
          if (!avail_has_new_q) begin
            state_q <= S_WAIT_BUFFER;
          end else begin
            desc_idx_q <= mem_rdata_i[15:0];
            chain_count_q <= 4'h0;
            if (mem_rdata_i[15:0] >= queue_num_i) begin
              fault_q <= 1'b1;
              fault_chain_q <= 1'b1;
              state_q <= S_PUB_ID;
            end else state_q <= S_DADDR_REQ;
          end
        end

        S_DADDR_REQ: if (req_fire && !mem_req_write_o) begin
          desc_first_captured_q <= 1'b0;
          state_q <= S_DMETA_REQ;
        end
        S_DADDR_WAIT: if (mem_rsp_valid_i) begin
          state_q <= S_DMETA_WAIT;
        end

        S_DMETA_REQ: begin
          // The first descriptor-half response may return while the second
          // half is still being requested. Capture it rather than assuming a
          // minimum read latency in the leaf memory protocol.
          if (mem_rsp_valid_i) begin
            desc_first_captured_q <= 1'b1;
          end
          if (req_fire && !mem_req_write_o) begin
            state_q <= (desc_first_captured_q || mem_rsp_valid_i) ? S_DMETA_WAIT : S_DADDR_WAIT;
          end
        end
        S_DMETA_WAIT: if (mem_rsp_valid_i) begin
          chain_count_q <= chain_count_q + 4'd1;
          if (mem_rdata_i[47:35] != 0 || mem_rdata_i[34] || !mem_rdata_i[33]) begin
            // RX buffers must be device-writeable; INDIRECT/reserved flags are unsupported.
            fault_q <= 1'b1;
            fault_chain_q <= 1'b1;
          end
          state_q <= S_CHAIN;
        end

        S_CHAIN: begin
          if (!fault_chain_q && write_seq_q >= pkt_used_len) begin
            state_q <= S_PUB_ID;
          end else if (!fault_chain_q && write_left_q == 0) begin
            if (desc_flags_q[0] && 32'(chain_count_q) < MaxChainDesc &&
                desc_next_q != desc_idx_q && desc_next_q < queue_num_i) begin
              desc_idx_q <= desc_next_q;
              state_q <= S_DADDR_REQ;
            end else begin
              fault_q <= 1'b1;
              fault_chain_q <= 1'b1;
              state_q <= S_PUB_ID;
            end
          end else if (!fault_chain_q) begin
            if (rx_batch_ready) begin
              state_q <= S_WRITE_REQ;
            end
          end else begin
            state_q <= S_PUB_ID;
          end
        end

        S_WRITE_REQ: if (req_fire && mem_req_write_o) begin
          if (can_stream_next8) state_q <= S_WRITE_REQ;
          else                  state_q <= S_CHAIN;
        end

        S_PUB_ID: if (req_fire && mem_req_write_o) state_q <= S_PUB_LEN;
        S_PUB_LEN: if (req_fire && mem_req_write_o) state_q <= S_PUB_IDX;
        S_PUB_IDX: if (req_fire && mem_req_write_o) begin
          used_idx_q <= used_idx_q + 16'd1;
          used_pos_q <= wrap_inc(used_pos_q, queue_num_i);
          last_avail_q <= last_avail_q + 16'd1;
          ring_pos_q <= wrap_inc(ring_pos_q, queue_num_i);
          state_q <= S_PUB_WAIT;
        end

        // The interrupt-visible used-ring update is not complete at request
        // acceptance. Wait for every outstanding write (including S_PUB_IDX)
        // to complete before raising the used event so payload, element, index,
        // interrupt and cache invalidation ordering are all enforced by DMA.
        S_PUB_WAIT: if ((wr_outstanding_q == 6'd0) ||
                        ((wr_outstanding_q == 6'd1) && mem_rsp_valid_i)) state_q <= S_DONE;

        S_DONE: state_q <= S_IDLE;
        default: state_q <= S_IDLE;
      endcase
    end
  end

endmodule
