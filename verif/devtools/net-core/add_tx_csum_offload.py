from pathlib import Path

def patch(path):
    p=Path(path)
    s=p.read_bytes().decode('utf-8').replace('\r\n','\n')
    def rep(old,new,name):
        nonlocal_s[0]=nonlocal_s[0].replace(old,new,1)
    ns=[s]
    def rep(old,new,name):
        if old not in ns[0]: raise SystemExit(f'{path}: missing {name}')
        ns[0]=ns[0].replace(old,new,1)

    rep('''    S_DADDR_REQ, S_DADDR_WAIT, S_DMETA_REQ, S_DMETA_WAIT,
    S_PAYLOAD_RUN, S_CHAIN,''','''    S_DADDR_REQ, S_DADDR_WAIT, S_DMETA_REQ, S_DMETA_WAIT,
    S_HDR0_REQ, S_HDR0_WAIT, S_HDR1_REQ, S_HDR1_WAIT,
    S_PAYLOAD_RUN, S_CHAIN,''','header states')

    rep('''  logic [15:0] pkt_len_q, emit_pos_q;
  logic fault_q, drop_q;
''','''  logic [15:0] pkt_len_q, emit_pos_q;
  logic fault_q, drop_q;
  logic [7:0]  virtio_flags_q, virtio_gso_q;
  logic [15:0] csum_start_q, csum_offset_q;
  logic        csum_started_q;
''','checksum state declarations')

    rep('''  wire [3:0] payload_rsp_len = eff_len(pl_len_q[pl_rptr_q]);
  wire [16:0] payload_rsp_end = {1'b0, pkt_len_q} + {13'h0, payload_rsp_len};
  assign pram_write_valid = payload_read_rsp &&
                            (payload_rsp_end <= 17'(MaxPacketBytes));
  assign pram_write_data = mem_rdata_i;
  assign pram_write_len = payload_rsp_len;
''','''  wire [3:0] payload_rsp_len = eff_len(pl_len_q[pl_rptr_q]);
  wire [16:0] payload_rsp_end = {1'b0, pkt_len_q} + {13'h0, payload_rsp_len};
  assign pram_write_valid = payload_read_rsp &&
                            (payload_rsp_end <= 17'(MaxPacketBytes));
  assign pram_write_data = mem_rdata_i;
  assign pram_write_len = payload_rsp_len;

  // Accumulate the transmitted transport checksum while payload bytes are
  // captured into store-and-forward packet RAM. Responses are contiguous and
  // in order. If the first response starts before csum_start, strip that
  // prefix by shifting the right-packed memory data down into lane zero.
  logic [4:0]  csum_skip;
  logic [4:0]  csum_len5;
  logic [3:0]  csum_rsp_len;
  logic [63:0] csum_rsp_data;
  logic        csum_rsp_valid;
  logic [15:0] csum_sum, csum_checksum;
  logic        csum_done_unused;
  logic [6:0]  csum_shift_bits;

  always_comb begin
    csum_skip = 5'd0;
    if (pkt_len_q < csum_start_q) begin
      logic [16:0] before_start;
      before_start = {1'b0, csum_start_q} - {1'b0, pkt_len_q};
      if (before_start < 17'(payload_rsp_len)) csum_skip = 5'(before_start);
      else csum_skip = 5'(payload_rsp_len);
    end
  end
  assign csum_len5 = (5'(payload_rsp_len) > csum_skip) ?
                     (5'(payload_rsp_len) - csum_skip) : 5'd0;
  assign csum_rsp_len = csum_len5[3:0];
  assign csum_shift_bits = 7'(csum_skip) << 3;
  assign csum_rsp_data = mem_rdata_i >> csum_shift_bits;
  assign csum_rsp_valid = payload_read_rsp && virtio_flags_q[0] &&
                          (csum_rsp_len != 0);

  g6lc_net_csum16x8 i_tx_csum (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .valid_i(csum_rsp_valid), .first_i(!csum_started_q), .last_i(1'b0),
    .data_i(csum_rsp_data), .len_i(csum_rsp_len),
    .sum_o(csum_sum), .checksum_o(csum_checksum), .done_o(csum_done_unused)
  );

  wire [31:0] csum_insert_pos32 = {16'h0, csum_start_q} + {16'h0, csum_offset_q};
  wire [15:0] csum_insert_pos = csum_insert_pos32[15:0];

  function automatic logic [7:0] csum_emit_byte(input logic [15:0] pos,
                                                input logic [7:0] original);
    if (virtio_flags_q[0] && ({16'h0, pos} == csum_insert_pos32))
      return csum_checksum[15:8];
    if (virtio_flags_q[0] && ({16'h0, pos} + 32'hffff_ffff == csum_insert_pos32))
      return csum_checksum[7:0];
    return original;
  endfunction
''','checksum capture block')

    rep('''      S_DMETA_REQ: begin
        mem_req_valid_o = 1'b1;
        mem_addr_o = desc_base_i + {48'h0, desc_idx_q, 4'b0000} + 64'd8;
        mem_len_o = 3'd0;
      end
      S_PAYLOAD_RUN: begin''','''      S_DMETA_REQ: begin
        mem_req_valid_o = 1'b1;
        mem_addr_o = desc_base_i + {48'h0, desc_idx_q, 4'b0000} + 64'd8;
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
      S_PAYLOAD_RUN: begin''','header memory requests')

    rep('''      frame8_data_o = 64'h0;
    for (ol = 0; ol < 8; ol++) begin
      if (ol < frame8_len_o) frame8_data_o[ol*8 +: 8] = emit_word[ol*8 +: 8];
    end
  end
  assign frame_valid_o = (state_q == S_EMIT) && (emit_buf_count_q != 0);
  assign frame_data_o = emit_word[emit_pos_q[2:0]*8 +: 8];
''','''      frame8_data_o = 64'h0;
    for (ol = 0; ol < 8; ol++) begin
      if (ol < frame8_len_o) begin
        frame8_data_o[ol*8 +: 8] = csum_emit_byte(emit_pos_q + 16'(ol),
                                                  emit_word[ol*8 +: 8]);
      end
    end
  end
  assign frame_valid_o = (state_q == S_EMIT) && (emit_buf_count_q != 0);
  assign frame_data_o = csum_emit_byte(emit_pos_q, emit_word[emit_pos_q[2:0]*8 +: 8]);
''','emission checksum insertion')

    rep('''      fault_q <= 1'b0;
      drop_q <= 1'b0;
      notify_clear_o <= 1'b0;
''','''      fault_q <= 1'b0;
      drop_q <= 1'b0;
      virtio_flags_q <= 8'h0;
      virtio_gso_q <= 8'h0;
      csum_start_q <= 16'h0;
      csum_offset_q <= 16'h0;
      csum_started_q <= 1'b0;
      notify_clear_o <= 1'b0;
''','checksum reset')

    rep('''        fault_q <= 1'b0;
        drop_q <= 1'b0;
      end else unique case (state_q)
        S_IDLE: begin
          drop_q <= 1'b0;
''','''        fault_q <= 1'b0;
        drop_q <= 1'b0;
        virtio_flags_q <= 8'h0;
        virtio_gso_q <= 8'h0;
        csum_start_q <= 16'h0;
        csum_offset_q <= 16'h0;
        csum_started_q <= 1'b0;
      end else unique case (state_q)
        S_IDLE: begin
          drop_q <= 1'b0;
''','checksum disable clear')

    rep('''        S_IDLE: begin
          drop_q <= 1'b0;
          pkt_len_q <= 16'h0;
          emit_pos_q <= 16'h0;
''','''        S_IDLE: begin
          drop_q <= 1'b0;
          pkt_len_q <= 16'h0;
          emit_pos_q <= 16'h0;
          csum_started_q <= 1'b0;
''','new packet checksum reset')

    rep('''      if (payload_read_rsp) pl_rptr_q <= pl_ptr_next(pl_rptr_q);
''','''      if (payload_read_rsp) pl_rptr_q <= pl_ptr_next(pl_rptr_q);
      if (state_q == S_IDLE) csum_started_q <= 1'b0;
      else if (csum_rsp_valid) csum_started_q <= 1'b1;
''','checksum started tracking')

    rep('''          if (chain_count_q == 0) begin
            if (mem_rdata_i[31:0] < 32'd12) begin
              fault_q <= 1'b1;
              drop_q <= 1'b1;
              payload_left_q <= 32'h0;
            end else begin
              payload_addr_q <= desc_addr_q + 64'd12;
              payload_left_q <= mem_rdata_i[31:0] - 32'd12;
            end
          end else begin
            payload_addr_q <= desc_addr_q;
            payload_left_q <= mem_rdata_i[31:0];
          end
          state_q <= S_CHAIN;
        end

        S_PAYLOAD_RUN: begin''','''          if (chain_count_q == 0) begin
            if (mem_rdata_i[31:0] < 32'd12) begin
              fault_q <= 1'b1;
              drop_q <= 1'b1;
              payload_left_q <= 32'h0;
              state_q <= S_CHAIN;
            end else begin
              payload_addr_q <= desc_addr_q + 64'd12;
              payload_left_q <= mem_rdata_i[31:0] - 32'd12;
              state_q <= S_HDR0_REQ;
            end
          end else begin
            payload_addr_q <= desc_addr_q;
            payload_left_q <= mem_rdata_i[31:0];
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
        S_HDR1_REQ: if (desc_fire) state_q <= S_HDR
