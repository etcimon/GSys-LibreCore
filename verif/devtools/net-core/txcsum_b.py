from pathlib import Path
block='''
  // Accumulate the transmitted transport checksum while payload bytes are
  // captured into store-and-forward packet RAM. Responses are contiguous and
  // in order. If a response starts before csum_start, strip that prefix by
  // shifting the right-packed memory data down into lane zero.
  logic [4:0]  csum_skip;
  logic [4:0]  csum_len5;
  logic [3:0]  csum_rsp_len;
  logic [63:0] csum_rsp_data;
  logic        csum_rsp_valid;
  logic [15:0] csum_sum, csum_checksum;
  logic        csum_done_unused;
  logic [6:0]  csum_shift_bits;
  logic [16:0] csum_before_start;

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

  function automatic logic [7:0] csum_emit_byte(input logic [15:0] pos,
                                                input logic [7:0] original);
    if (virtio_flags_q[0] && ({16'h0, pos} == csum_insert_pos32))
      return csum_checksum[15:8];
    if (virtio_flags_q[0] && (({16'h0, pos} + 32'd1) == csum_insert_pos32))
      return csum_checksum[7:0];
    return original;
  endfunction
'''
for f in ['corev_apu/net/g6lc_net_txq.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_txq.sv']:
 p=Path(f); s=p.read_bytes().decode().replace('\r\n','\n')
 needle='''  assign pram_write_data = mem_rdata_i;
  assign pram_write_len = payload_rsp_len;
'''
 if needle not in s: raise SystemExit(f+' missing insertion point')
 s=s.replace(needle,needle+block,1)
 p.write_bytes(s.replace('\n','\r\n').encode())
 print('stageB',f)
