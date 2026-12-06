// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// 8-FO4 functionally split IPv4 TCP/UDP RX checksum validator
// (ALGORITHMS-EXPERTS Part XII / A118 / A132 / A134):
//   - Sub-block 1 (Header capture): aligned 8B word capture into hdr_q
//   - Sub-block 2 (Beat & UDP csum capture): 1-stage input beat pipe +
//     direct 2-byte UDP checksum field capture
//   - Sub-block 3 (Pipelined pseudo-header CSA + 8-bit carry-select final fold):
//     evaluates pseudo-header + transport_sum over 2 registered 8-bit fold
//     stages aligned with the 4-stage carry-save g6lc_net_csum16x8.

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

  // ---- Sub-block 1: header & position capture ----
  logic        in_frame_q;
  logic [15:0] next_pos_q;
  logic [511:0] hdr_q;
  logic [6:0]  hdr_len_q;

  wire [3:0]  in_len = (len_i == 4'd0) ? 4'd8 : len_i;
  wire [15:0] in_pos = in_frame_q ? next_pos_q : 16'h0;
  wire [15:0] in_end = in_pos + {12'h0, in_len};

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_hdr_cap
    if (!rst_ni) begin
      in_frame_q <= 1'b0;
      next_pos_q <= 16'h0;
      hdr_len_q  <= 7'd0;
    end else if (valid_i) begin
      if (in_pos[15:6] == 10'h0) begin
        unique case (in_pos[5:3])
          3'd0: hdr_q[63:0]    <= data_i;
          3'd1: hdr_q[127:64]  <= data_i;
          3'd2: hdr_q[191:128] <= data_i;
          3'd3: hdr_q[255:192] <= data_i;
          3'd4: hdr_q[319:256] <= data_i;
          3'd5: hdr_q[383:320] <= data_i;
          3'd6: hdr_q[447:384] <= data_i;
          default: hdr_q[511:448] <= data_i;
        endcase
      end
      if (!in_frame_q) hdr_len_q <= {3'h0, in_len};
      else if (hdr_len_q < 7'd64) hdr_len_q <= (in_end >= 16'd64) ? 7'd64 : in_end[6:0];
      next_pos_q <= in_end;
      in_frame_q <= !last_i;
    end
  end

  // ---- Sub-block 2: 1-stage beat pipe + parser wires ----
  logic        pipe_valid_q, pipe_last_q, pipe_first_q;
  logic [63:0] pipe_data_q;
  logic [3:0]  pipe_len_q;
  logic [15:0] pipe_pos_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_beat_pipe
    if (!rst_ni) begin
      pipe_valid_q <= 1'b0;
      pipe_last_q  <= 1'b0;
      pipe_first_q <= 1'b0;
      pipe_data_q  <= 64'h0;
      pipe_len_q   <= 4'h0;
      pipe_pos_q   <= 16'h0;
    end else begin
      pipe_valid_q <= valid_i;
      pipe_last_q  <= last_i;
      pipe_first_q <= valid_i && !in_frame_q;
      pipe_data_q  <= data_i;
      pipe_len_q   <= in_len;
      pipe_pos_q   <= in_pos;
    end
  end

  wire [7:0]  ip_vihl           = hdr_q[14*8 +: 8];
  wire [3:0]  ip_ihl            = ip_vihl[3:0];
  wire [15:0] ip_total_len      = {hdr_q[16*8 +: 8], hdr_q[17*8 +: 8]};
  wire [7:0]  ip_proto          = hdr_q[23*8 +: 8];
  wire [15:0] ihl_bytes         = {10'h0, ip_ihl, 2'b00};
  wire [15:0] transport_len_w   = ip_total_len - ihl_bytes;
  wire [15:0] transport_start_w = 16'd14 + ihl_bytes;
  wire [15:0] transport_end_w   = 16'd14 + ip_total_len;
  wire header_present   = hdr_len_q >= 7'd34;
  wire is_ipv4          = header_present && (hdr_q[12*8 +: 8] == 8'h08) &&
                          (hdr_q[13*8 +: 8] == 8'h00) && (ip_vihl[7:4] == 4'h4);
  wire proto_tcp        = (ip_proto == 8'd6);
  wire proto_udp        = (ip_proto == 8'd17);
  wire min_transport_ok = proto_tcp ? (transport_len_w >= 16'd20) :
                          (proto_udp ? (transport_len_w >= 16'd8) : 1'b0);
  wire parse_supported  = is_ipv4 && (ip_ihl >= 4'd5) && (proto_tcp || proto_udp) &&
                          ((hdr_q[20*8 +: 8] & 8'h3f) == 8'h0) &&
                          (hdr_q[21*8 +: 8] == 8'h0) &&
                          (ip_total_len >= ihl_bytes) && min_transport_ok;

  // Beat window slice for transport checksum engine
  wire [15:0] pipe_end_pos  = pipe_pos_q + {12'h0, pipe_len_q};
  wire process_valid        = pipe_valid_q && parse_supported &&
                              (pipe_pos_q < transport_end_w) &&
                              (pipe_end_pos > transport_start_w);
  wire [15:0] acc_start_pos = (pipe_pos_q > transport_start_w) ? pipe_pos_q : transport_start_w;
  wire [15:0] acc_end_pos   = (pipe_end_pos < transport_end_w) ? pipe_end_pos : transport_end_w;
  wire [2:0]  acc_skip      = 3'(acc_start_pos - pipe_pos_q);
  wire [3:0]  acc_take      = 4'(acc_end_pos - acc_start_pos);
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

  logic acc_started_q;
  logic [15:0] transport_sum, transport_checksum;
  logic        transport_done_unused;
  g6lc_net_csum16x8 i_transport_sum (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .valid_i(acc_fire), .first_i(!acc_started_q), .last_i(1'b0),
    .data_i(acc_data), .len_i(acc_take),
    .sum_o(transport_sum), .checksum_o(transport_checksum),
    .done_o(transport_done_unused)
  );

  // Direct 2-byte UDP zero-checksum capture using constant 8:1 lane muxes
  logic [7:0] udp_csum0_q, udp_csum1_q;
  logic [7:0] udp_byte0, udp_byte1;
  wire [15:0] udp_pos0  = transport_start_w + 16'd6;
  wire [15:0] udp_pos1  = transport_start_w + 16'd7;
  wire        udp_hit0  = pipe_valid_q && parse_supported && (udp_pos0 >= pipe_pos_q) && (udp_pos0 < pipe_end_pos);
  wire        udp_hit1  = pipe_valid_q && parse_supported && (udp_pos1 >= pipe_pos_q) && (udp_pos1 < pipe_end_pos);
  wire [2:0]  udp_lane0 = 3'(udp_pos0 - pipe_pos_q);
  wire [2:0]  udp_lane1 = 3'(udp_pos1 - pipe_pos_q);
  always_comb begin
    unique case (udp_lane0)
      3'd0: udp_byte0 = pipe_data_q[7:0];   3'd1: udp_byte0 = pipe_data_q[15:8];
      3'd2: udp_byte0 = pipe_data_q[23:16]; 3'd3: udp_byte0 = pipe_data_q[31:24];
      3'd4: udp_byte0 = pipe_data_q[39:32]; 3'd5: udp_byte0 = pipe_data_q[47:40];
      3'd6: udp_byte0 = pipe_data_q[55:48]; default: udp_byte0 = pipe_data_q[63:56];
    endcase
    unique case (udp_lane1)
      3'd0: udp_byte1 = pipe_data_q[7:0];   3'd1: udp_byte1 = pipe_data_q[15:8];
      3'd2: udp_byte1 = pipe_data_q[23:16]; 3'd3: udp_byte1 = pipe_data_q[31:24];
      3'd4: udp_byte1 = pipe_data_q[39:32]; 3'd5: udp_byte1 = pipe_data_q[47:40];
      3'd6: udp_byte1 = pipe_data_q[55:48]; default: udp_byte1 = pipe_data_q[63:56];
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_udp_cap
    if (!rst_ni) begin
      acc_started_q <= 1'b0;
      udp_csum0_q   <= 8'h0;
      udp_csum1_q   <= 8'h0;
    end else begin
      if (valid_i && !in_frame_q) begin
        acc_started_q <= 1'b0;
        udp_csum0_q   <= 8'h0;
        udp_csum1_q   <= 8'h0;
      end else if (acc_fire) begin
        acc_started_q <= 1'b1;
      end
      if (udp_hit0) udp_csum0_q <= udp_byte0;
      if (udp_hit1) udp_csum1_q <= udp_byte1;
    end
  end

  // ---- Sub-block 3: Pipelined CSA pseudo-header + 8-bit carry-select eval ----
  // Pseudo-header 6-word 3:2 CSA compression (0 CPA on capture edge!)
  wire [15:0] ph_w0 = {hdr_q[26*8 +: 8], hdr_q[27*8 +: 8]};
  wire [15:0] ph_w1 = {hdr_q[28*8 +: 8], hdr_q[29*8 +: 8]};
  wire [15:0] ph_w2 = {hdr_q[30*8 +: 8], hdr_q[31*8 +: 8]};
  wire [15:0] ph_w3 = {hdr_q[32*8 +: 8], hdr_q[33*8 +: 8]};
  wire [15:0] ph_w4 = {8'h0, ip_proto};
  wire [15:0] ph_w5 = transport_len_w;

  // Level-1 CSA: (w0,w1,w2)->(sa,ca) and (w3,w4,w5)->(sb,cb) in parallel
  wire [15:0] ph_sa = ph_w0 ^ ph_w1 ^ ph_w2;
  wire [15:0] ph_ca = (ph_w0 & ph_w1) | (ph_w0 & ph_w2) | (ph_w1 & ph_w2);
  wire [15:0] ph_sb = ph_w3 ^ ph_w4 ^ ph_w5;
  wire [15:0] ph_cb = (ph_w3 & ph_w4) | (ph_w3 & ph_w5) | (ph_w4 & ph_w5);

  logic [15:0] ph_sa_q, ph_ca_q, ph_sb_q, ph_cb_q;
  logic [15:0] ph_s_q, ph_c_q;
  logic [15:0] fin_s_q, fin_c_q;
  logic [8:0]  fin_lo0_q, fin_lo1_q, fin_hi0_q, fin_hi1_q;
  logic [15:0] ev_tend_q, ev_flen_q;
  logic        ev_sup_q, ev_len_ok_q, ev_udp_q;
  logic [4:0]  eval_pipe_q;

  // Stage E1: 4:2 CSA compresses (ph_sa_q, ph_ca_q, ph_sb_q, ph_cb_q) -> (ph_s_q, ph_c_q)
  wire [15:0] e1_s0 = ph_sa_q ^ ph_ca_q ^ ph_sb_q;
  wire [15:0] e1_c0 = (ph_sa_q & ph_ca_q) | (ph_sa_q & ph_sb_q) | (ph_ca_q & ph_sb_q);
  wire [15:0] e1_c0r = {e1_c0[14:0], e1_c0[15]};
  wire [15:0] e1_s1 = e1_s0 ^ e1_c0r ^ ph_cb_q;
  wire [15:0] e1_c1 = (e1_s0 & e1_c0r) | (e1_s0 & ph_cb_q) | (e1_c0r & ph_cb_q);
  wire [15:0] e1_c1r = {e1_c1[14:0], e1_c1[15]};

  // Stage E2 (at eval_pipe_q[3] when transport_sum settles): 3:2 CSA (ph_s_q, ph_c_q, transport_sum)
  wire [15:0] e2_s = ph_s_q ^ ph_c_q ^ transport_sum;
  wire [15:0] e2_c = (ph_s_q & ph_c_q) | (ph_s_q & transport_sum) | (ph_c_q & transport_sum);
  wire [15:0] e2_cr = {e2_c[14:0], e2_c[15]};

  // Stage E3: 8-bit speculative split adds
  wire [8:0] fl_lo0 = {1'b0, fin_s_q[7:0]}  + {1'b0, fin_c_q[7:0]};
  wire [8:0] fl_lo1 = {1'b0, fin_s_q[7:0]}  + {1'b0, fin_c_q[7:0]}  + 9'd1;
  wire [8:0] fl_hi0 = {1'b0, fin_s_q[15:8]} + {1'b0, fin_c_q[15:8]};
  wire [8:0] fl_hi1 = {1'b0, fin_s_q[15:8]} + {1'b0, fin_c_q[15:8]} + 9'd1;

  // Stage E4: zero-adder end-around carry-select fold + == 16'hffff check
  wire        fl_eac    = fin_lo0_q[8] ? fin_hi1_q[8] : fin_hi0_q[8];
  wire        fl_hisel  = fl_eac ? fin_lo1_q[8] : fin_lo0_q[8];
  wire [15:0] fl_folded = {fl_hisel ? fin_hi1_q[7:0] : fin_hi0_q[7:0],
                           fl_eac   ? fin_lo1_q[7:0] : fin_lo0_q[7:0]};
  wire        udp_zero_csum = ev_udp_q && (udp_csum0_q == 8'h0) && (udp_csum1_q == 8'h0);

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_eval_pipe
    if (!rst_ni) begin
      eval_pipe_q <= 5'h0;
      ev_tend_q   <= 16'h0; ev_flen_q <= 16'h0;
      ev_sup_q    <= 1'b0;
      ev_len_ok_q <= 1'b0;
      ev_udp_q    <= 1'b0;
      ph_sa_q     <= 16'h0; ph_ca_q <= 16'h0; ph_sb_q <= 16'h0; ph_cb_q <= 16'h0;
      ph_s_q      <= 16'h0; ph_c_q  <= 16'h0;
      fin_s_q     <= 16'h0; fin_c_q <= 16'h0;
      fin_lo0_q   <= 9'h0;  fin_lo1_q <= 9'h0; fin_hi0_q <= 9'h0; fin_hi1_q <= 9'h0;
      done_o      <= 1'b0;
      supported_o <= 1'b0;
      csum_valid_o <= 1'b0;
    end else begin
      if (valid_i && !in_frame_q) begin
        done_o       <= 1'b0;
        supported_o  <= 1'b0;
        csum_valid_o <= 1'b0;
        eval_pipe_q  <= 5'h0;
      end else begin
        eval_pipe_q <= {eval_pipe_q[3:0], (pipe_valid_q && pipe_last_q)};
      end

      if (pipe_valid_q && pipe_last_q) begin
        ev_sup_q    <= parse_supported;
        ev_tend_q   <= transport_end_w;
        ev_flen_q   <= pipe_end_pos;
        ev_udp_q    <= proto_udp;
        ph_sa_q     <= is_ipv4 ? ph_sa : 16'h0;
        ph_ca_q     <= is_ipv4 ? {ph_ca[14:0], ph_ca[15]} : 16'h0;
        ph_sb_q     <= is_ipv4 ? ph_sb : 16'h0;
        ph_cb_q     <= is_ipv4 ? {ph_cb[14:0], ph_cb[15]} : 16'h0;
      end
      if (eval_pipe_q[0]) begin
        ev_len_ok_q <= (ev_tend_q <= ev_flen_q);
        ph_s_q <= e1_s1;
        ph_c_q <= e1_c1r;
      end
      if (eval_pipe_q[2]) begin
        fin_s_q <= e2_s;
        fin_c_q <= e2_cr;
      end
      if (eval_pipe_q[3]) begin
        fin_lo0_q <= fl_lo0;
        fin_lo1_q <= fl_lo1;
        fin_hi0_q <= fl_hi0;
        fin_hi1_q <= fl_hi1;
      end
      if (eval_pipe_q[4]) begin
        done_o       <= 1'b1;
        supported_o  <= ev_sup_q;
        csum_valid_o <= ev_sup_q && ev_len_ok_q && !udp_zero_csum && (&fl_folded);
      end
    end
  end

endmodule
