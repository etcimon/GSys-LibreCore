// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Observational streaming IPv4 TCP/UDP checksum validator for the wide RX
// datapath. FO4-optimized (Rank-0, A118/A132/A134):
//   - Replaces 160-bit dynamic-indexed thdr_q loop with direct 2-byte UDP
//     checksum field capture (only bytes +6/+7 of the transport header are
//     consumed for the UDP zero-checksum escape).
//   - Balanced 3-level parallel adder tree for the IPv4 pseudo-header sum.
//   - Aligned 8-byte word writes into hdr_q[0..7] instead of dynamic bit-slice
//     byte indexing.

module g6lc_net_rx_csum16x8 (
  input  logic        clk_i,
  input  logic        rst_ni,
  input  logic        valid_i,
  input  logic [63:0] data_i,
  input  logic [3:0]  len_i,   // 1..8; zero encodes eight bytes
  input  logic        last_i,
  output logic        done_o,
  output logic        supported_o,
  output logic        csum_valid_o
);

  logic        in_frame_q;
  logic [15:0] next_pos_q;
  logic [511:0] hdr_q;  // byte n occupies bits n*8 +: 8
  logic [6:0]  hdr_len_q;
  logic [7:0]  udp_csum0_q, udp_csum1_q;

  logic        pipe_valid_q, pipe_last_q;
  logic [63:0] pipe_data_q;
  logic [3:0]  pipe_len_q;
  logic [15:0] pipe_pos_q;
  logic        eval_pending_q;
  logic        acc_started_q;
  logic        last_supported_q, last_udp_q;
  logic [15:0] last_pseudo_sum_q, last_transport_end_q, last_frame_len_q;

  function automatic logic [3:0] eff_len(input logic [3:0] len);
    return len == 0 ? 4'd8 : len;
  endfunction

  function automatic logic [15:0] fold20(input logic [19:0] value);
    logic [16:0] once, twice;
    begin
      once = {1'b0, value[15:0]} + {13'h0, value[19:16]};
      twice = {1'b0, once[15:0]} + {16'h0, once[16]};
      return twice[15:0];
    end
  endfunction

  // Ethernet II IPv4 parser.
  wire [7:0]  ip_vihl = hdr_q[14*8 +: 8];
  wire [3:0]  ip_ihl = ip_vihl[3:0];
  wire [15:0] ip_total_len = {hdr_q[16*8 +: 8], hdr_q[17*8 +: 8]};
  wire [7:0]  ip_proto = hdr_q[23*8 +: 8];
  wire [15:0] ihl_bytes = {10'h0, ip_ihl, 2'b00};
  wire [15:0] transport_len_w = ip_total_len - ihl_bytes;
  wire [15:0] transport_start_w = 16'd14 + ihl_bytes;
  wire [15:0] transport_end_w = 16'd14 + ip_total_len;
  wire header_present = hdr_len_q >= 7'd34;
  wire is_ipv4 = header_present && hdr_q[12*8 +: 8] == 8'h08 && hdr_q[13*8 +: 8] == 8'h00 &&
                 ip_vihl[7:4] == 4'h4;
  wire proto_tcp = ip_proto == 8'd6;
  wire proto_udp = ip_proto == 8'd17;
  wire tcp_len_ok = transport_len_w >= 16'd20;
  wire udp_len_ok = transport_len_w >= 16'd8;
  wire min_transport_ok = proto_tcp ? tcp_len_ok : (proto_udp ? udp_len_ok : 1'b0);
  wire ihl_ok = ip_ihl >= 4'd5;
  wire proto_ok = proto_tcp || proto_udp;
  wire frag_offset_ok = (hdr_q[20*8 +: 8] & 8'h3f) == 8'h0;
  wire frag_low_ok = hdr_q[21*8 +: 8] == 8'h0;
  wire total_len_ok = ip_total_len >= ihl_bytes;
  wire parse_supported = is_ipv4 && ihl_ok && proto_ok &&
                         frag_offset_ok && frag_low_ok &&
                         total_len_ok && min_transport_ok;

  // Balanced 3-level parallel tree for the 6-word IPv4 pseudo-header sum.
  wire [15:0] ph_w0 = {hdr_q[26*8 +: 8], hdr_q[27*8 +: 8]};
  wire [15:0] ph_w1 = {hdr_q[28*8 +: 8], hdr_q[29*8 +: 8]};
  wire [15:0] ph_w2 = {hdr_q[30*8 +: 8], hdr_q[31*8 +: 8]};
  wire [15:0] ph_w3 = {hdr_q[32*8 +: 8], hdr_q[33*8 +: 8]};
  wire [15:0] ph_w4 = {8'h0, ip_proto};
  wire [15:0] ph_w5 = transport_len_w;
  wire [16:0] ph_s01 = {1'b0, ph_w0} + {1'b0, ph_w1};
  wire [16:0] ph_s23 = {1'b0, ph_w2} + {1'b0, ph_w3};
  wire [16:0] ph_s45 = {1'b0, ph_w4} + {1'b0, ph_w5};
  wire [17:0] ph_s03 = {1'b0, ph_s01} + {1'b0, ph_s23};
  wire [19:0] pseudo_total = is_ipv4 ? ({2'h0, ph_s03} + {3'h0, ph_s45}) : 20'h0;
  wire [15:0] pseudo_sum = fold20(pseudo_total);

  wire [3:0]  pipe_eff_len = eff_len(pipe_len_q);
  wire [15:0] pipe_end_pos = pipe_pos_q + {12'h0, pipe_eff_len};
  wire process_valid = pipe_valid_q && parse_supported &&
                       (pipe_pos_q < transport_end_w) &&
                       (pipe_end_pos > transport_start_w);
  wire [15:0] acc_start_pos = (pipe_pos_q > transport_start_w) ? pipe_pos_q : transport_start_w;
  wire [15:0] acc_end_pos = (pipe_end_pos < transport_end_w) ? pipe_end_pos : transport_end_w;
  wire [2:0]  acc_skip = 3'(acc_start_pos - pipe_pos_q);
  wire [3:0]  acc_take = 4'(acc_end_pos - acc_start_pos);
  logic [63:0] acc_data;
  always_comb begin
    unique case (acc_skip)
      3'd0: acc_data = pipe_data_q;
      3'd1: acc_data = {8'h0,  pipe_data_q[63:8]};
      3'd2: acc_data = {16'h0, pipe_data_q[63:16]};
      3'd3: acc_data = {24'h0, pipe_data_q[63:24]};
      3'd4: acc_data = {32'h0, pipe_data_q[63:32]};
      3'd5: acc_data = {40'h0, pipe_data_q[63:40]};
      3'd6: acc_data = {48'h0, pipe_data_q[63:48]};
      default: acc_data = {56'h0, pipe_data_q[63:56]};
    endcase
  end
  wire acc_fire = process_valid && (acc_take != 4'd0);

  logic [15:0] transport_sum;
  logic [15:0] transport_checksum;
  logic        transport_done_unused;
  g6lc_net_csum16x8 i_transport_sum (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .valid_i(acc_fire), .first_i(!acc_started_q), .last_i(1'b0),
    .data_i(acc_data), .len_i(acc_take),
    .sum_o(transport_sum), .checksum_o(transport_checksum),
    .done_o(transport_done_unused)
  );

  // Direct 2-byte UDP checksum field capture (bytes transport_start_w + 6, +7).
  wire [15:0] udp_pos0 = transport_start_w + 16'd6;
  wire [15:0] udp_pos1 = transport_start_w + 16'd7;
  wire udp_hit0 = pipe_valid_q && parse_supported && (udp_pos0 >= pipe_pos_q) && (udp_pos0 < pipe_end_pos);
  wire udp_hit1 = pipe_valid_q && parse_supported && (udp_pos1 >= pipe_pos_q) && (udp_pos1 < pipe_end_pos);
  wire [2:0] udp_lane0 = 3'(udp_pos0 - pipe_pos_q);
  wire [2:0] udp_lane1 = 3'(udp_pos1 - pipe_pos_q);
  wire [7:0] udp_byte0 = pipe_data_q[udp_lane0*8 +: 8];
  wire [7:0] udp_byte1 = pipe_data_q[udp_lane1*8 +: 8];
  wire udp_zero_csum = proto_udp && (udp_csum0_q == 8'h0) && (udp_csum1_q == 8'h0);

  wire [15:0] in_pos = in_frame_q ? next_pos_q : 16'h0;
  wire [3:0]  in_len = eff_len(len_i);
  wire [15:0] in_end = in_pos + {12'h0, in_len};
  wire [16:0] final_sum17 = {1'b0, last_pseudo_sum_q} + {1'b0, transport_sum};
  wire [15:0] final_fold = final_sum17[15:0] + {15'h0, final_sum17[16]};

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      in_frame_q <= 1'b0;
      next_pos_q <= 16'h0;
      hdr_len_q <= 7'd0;
      udp_csum0_q <= 8'h0;
      udp_csum1_q <= 8'h0;
      pipe_valid_q <= 1'b0;
      pipe_last_q <= 1'b0;
      pipe_data_q <= 64'h0;
      pipe_len_q <= 4'h0;
      pipe_pos_q <= 16'h0;
      eval_pending_q <= 1'b0;
      acc_started_q <= 1'b0;
      done_o <= 1'b0;
      supported_o <= 1'b0;
      csum_valid_o <= 1'b0;
    end else begin
      pipe_valid_q <= valid_i;
      pipe_last_q <= last_i;
      pipe_data_q <= data_i;
      pipe_len_q <= len_i;
      pipe_pos_q <= in_pos;

      if (valid_i) begin
        // Header capture: incoming beats are aligned 64-bit words (in_pos[2:0]==0)
        // for all beats up to 64 bytes; fall back to byte-enable only if unaligned.
        if (in_pos < 16'd64) begin
          if (in_pos[2:0] == 3'd0) begin
            for (int hb = 0; hb < 8; hb++) begin
              if (hb < in_len)
                hdr_q[{in_pos[5:3], hb[2:0]}*8 +: 8] <= data_i[hb*8 +: 8];
            end
          end else begin
            for (int hb = 0; hb < 8; hb++) begin
              if (hb < in_len && (in_pos[6:0] + 7'(hb)) < 7'd64)
                hdr_q[(in_pos[5:0] + 6'(hb))*8 +: 8] <= data_i[hb*8 +: 8];
            end
          end
        end
        if (!in_frame_q) begin
          hdr_len_q <= {3'h0, in_len};
          udp_csum0_q <= 8'h0;
          udp_csum1_q <= 8'h0;
          done_o <= 1'b0;
          supported_o <= 1'b0;
          csum_valid_o <= 1'b0;
          acc_started_q <= 1'b0;
        end else if (hdr_len_q < 7'd64) begin
          hdr_len_q <= (in_end >= 16'd64) ? 7'd64 : in_end[6:0];
        end
        next_pos_q <= in_end;
        in_frame_q <= !last_i;
      end

      if (acc_fire) acc_started_q <= 1'b1;
      if (udp_hit0) udp_csum0_q <= udp_byte0;
      if (udp_hit1) udp_csum1_q <= udp_byte1;

      if (pipe_valid_q && pipe_last_q) begin
        eval_pending_q <= 1'b1;
        last_supported_q <= parse_supported;
        last_udp_q <= proto_udp;
        last_pseudo_sum_q <= pseudo_sum;
        last_transport_end_q <= transport_end_w;
        last_frame_len_q <= pipe_end_pos;
      end else if (eval_pending_q) begin
        eval_pending_q <= 1'b0;
        done_o <= 1'b1;
        supported_o <= last_supported_q;
        csum_valid_o <= last_supported_q &&
                        (last_transport_end_q <= last_frame_len_q) &&
                        !(last_udp_q && udp_zero_csum) &&
                        (final_fold == 16'hffff);
      end
    end
  end
endmodule
