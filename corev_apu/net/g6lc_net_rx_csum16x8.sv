// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Observational streaming IPv4 TCP/UDP checksum validator for the wide RX
// datapath. Lane zero is the first byte in time. The module parses Ethernet
// II/IPv4 headers, accumulates only the transport length covered by the IPv4
// pseudo-header (excluding Ethernet padding), and reports DATA_VALID only
// when the complete one's-complement sum is correct. Unsupported or malformed
// formats are reported as checked-but-not-valid rather than guessed valid.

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
  logic [159:0] thdr_q; // transport byte n occupies bits n*8 +: 8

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

  function automatic logic [15:0] fold32(input logic [31:0] value);
    logic [16:0] once;
    logic [16:0] twice;
    begin
      once = {1'b0, value[15:0]} + {1'b0, value[31:16]};
      twice = {1'b0, once[15:0]} + {16'h0, once[16]};
      return twice[15:0];
    end
  endfunction

  function automatic logic [15:0] ipword(input logic [7:0] hi,
                                         input logic [7:0] lo);
    return {hi, lo};
  endfunction

  // Ethernet II IPv4 parser. IPv4 options are supported through IHL because
  // they affect only the transport start; the pseudo-header fields remain in
  // the fixed first twenty octets. VLAN tags, IPv6 extension headers and
  // fragmented packets deliberately remain unsupported negative results.
  wire [7:0] ip_vihl = hdr_q[14*8 +: 8];
  wire [3:0] ip_ihl = ip_vihl[3:0];
  wire [15:0] ip_total_len = ipword(hdr_q[16*8 +: 8], hdr_q[17*8 +: 8]);
  wire [7:0] ip_proto = hdr_q[23*8 +: 8];
  wire [15:0] transport_len_w = ip_total_len - {8'h0, ip_ihl, 2'b00};
  wire [15:0] transport_start_w = 16'd14 + {8'h0, ip_ihl, 2'b00};
  wire [15:0] transport_end_w = 16'd14 + ip_total_len;
  wire header_present = hdr_len_q >= 7'd34;
  wire is_ipv4 = header_present && hdr_q[12*8 +: 8] == 8'h08 && hdr_q[13*8 +: 8] == 8'h00 &&
                 ip_vihl[7:4] == 4'h4;
  wire proto_tcp = ip_proto == 8'd6;
  wire proto_udp = ip_proto == 8'd17;
  wire tcp_len_ok = transport_len_w >= 16'd20;
  wire udp_len_ok = transport_len_w >= 16'd8;
  wire min_transport_ok = proto_tcp ? tcp_len_ok :
                          proto_udp ? udp_len_ok : 1'b0;
  wire ihl_ok = ip_ihl >= 4'd5;
  wire proto_ok = proto_tcp || proto_udp;
  wire frag_offset_ok = (hdr_q[20*8 +: 8] & 8'h3f) == 8'h0;
  wire frag_low_ok = hdr_q[21*8 +: 8] == 8'h0;
  wire total_len_ok = {2'h0, ip_total_len} >= {12'h0, ip_ihl, 2'b00};
  wire parse_supported = is_ipv4 && ihl_ok && proto_ok &&
                         frag_offset_ok && frag_low_ok &&
                         total_len_ok && min_transport_ok;

  logic [31:0] pseudo_total;
  logic [15:0] pseudo_sum;
  always_comb begin
    pseudo_total = 32'h0;
    if (is_ipv4) begin
      pseudo_total = {16'h0, ipword(hdr_q[26*8 +: 8], hdr_q[27*8 +: 8])} +
                     {16'h0, ipword(hdr_q[28*8 +: 8], hdr_q[29*8 +: 8])} +
                     {16'h0, ipword(hdr_q[30*8 +: 8], hdr_q[31*8 +: 8])} +
                     {16'h0, ipword(hdr_q[32*8 +: 8], hdr_q[33*8 +: 8])} +
                     {16'h0, 8'h0, ip_proto} +
                     {16'h0, transport_len_w};
    end
  end
  assign pseudo_sum = fold32(pseudo_total);

  wire [3:0] pipe_eff_len = eff_len(pipe_len_q);
  wire [15:0] pipe_end_pos = pipe_pos_q + {12'h0, pipe_eff_len};
  wire process_valid = pipe_valid_q && parse_supported &&
                       (pipe_pos_q < transport_end_w) &&
                       (pipe_end_pos > transport_start_w);
  wire [15:0] acc_start_pos = pipe_pos_q > transport_start_w ?
                              pipe_pos_q : transport_start_w;
  wire [15:0] acc_end_pos = pipe_end_pos < transport_end_w ?
                            pipe_end_pos : transport_end_w;
  wire [3:0] acc_skip = 4'(acc_start_pos - pipe_pos_q);
  wire [3:0] acc_take = 4'(acc_end_pos - acc_start_pos);
  wire [63:0] acc_data = pipe_data_q >> ({3'h0, acc_skip} << 3);
  wire acc_fire = process_valid && acc_take != 0;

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

  wire udp_zero_csum = proto_udp && thdr_q[6*8 +: 8] == 8'h0 && thdr_q[7*8 +: 8] == 8'h0;

  integer hb, tb;
  logic [15:0] pl;
  logic [15:0] in_pos;
  logic [3:0] in_len;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      in_frame_q <= 1'b0;
      next_pos_q <= 16'h0;
      hdr_len_q <= 7'd0;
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
      // Pipeline one accepted beat so header bytes in that beat are visible
      // in hdr_q before transport-start/end decisions are made for it.
      pipe_valid_q <= valid_i;
      pipe_last_q <= last_i;
      pipe_data_q <= data_i;
      pipe_len_q <= len_i;
      pipe_pos_q <= in_frame_q ? next_pos_q : 16'h0;

      if (valid_i) begin
        in_pos = in_frame_q ? next_pos_q : 16'h0;
        in_len = eff_len(len_i);
        for (hb = 0; hb < 8; hb++) begin
          if (hb < in_len && (in_pos + 16'(hb)) < 16'd64)
            hdr_q[(in_pos + 16'(hb))*8 +: 8] <= data_i[hb*8 +: 8];
        end
        if (!in_frame_q) begin
          hdr_len_q <= in_len > 4'd8 ? 7'd8 : {3'h0, in_len};
          done_o <= 1'b0;
          supported_o <= 1'b0;
          csum_valid_o <= 1'b0;
          acc_started_q <= 1'b0;
        end else if (hdr_len_q < 7'd64) begin
          hdr_len_q <= (in_pos + {12'h0, in_len}) > 16'(hdr_len_q) ?
                       7'((in_pos + {12'h0, in_len}) > 16'd64 ? 16'd64 :
                          in_pos + {12'h0, in_len}) : hdr_len_q;
        end
        next_pos_q <= in_pos + {12'h0, in_len};
        in_frame_q <= !last_i;
      end

      if (acc_fire) acc_started_q <= 1'b1;

      // Capture enough of the transport header to inspect the UDP zero
      // checksum escape. TCP's checksum is mandatory and needs no exemption.
      if (pipe_valid_q && parse_supported) begin
        for (tb = 0; tb < 8; tb++) begin
          if (tb < pipe_eff_len) begin
            pl = pipe_pos_q + 16'(tb);  // lane position for range compare
            if (pl >= transport_start_w && pl < (transport_start_w + 16'd20) &&
                (pl - transport_start_w) < 16'd20)
              thdr_q[(pl - transport_start_w)*8 +: 8] <= pipe_data_q[tb*8 +: 8];
          end
        end
      end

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
                        last_transport_end_q <= last_frame_len_q &&
                        !(last_udp_q && udp_zero_csum) &&
                        fold32({16'h0, last_pseudo_sum_q} + {16'h0, transport_sum}) == 16'hffff;
      end
    end
  end
endmodule
