// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Self-checking Verilator bench for the first-party VESA DisplayPort 1.2/1.4
// SST transmitter under corev_apu/dp/. Five cases:
//   1) exhaustive g6lc_dp_8b10b round-trip: all 256 data bytes swept in
//      several orderings so every byte is encoded at both running
//      disparities, all 12 K-symbols, one invalid-K detect, and a
//      continuous sweep proving running disparity never violates,
//   2) g6lc_dp_scrambler exact VESA sequence (SR reset -> FF 17 C0 14 B2
//      E7 02 82), K passthrough, SR reset, scramble-disable passthrough,
//   3) g6lc_dp_aux + g6lc_dp_link_train vs a behavioral DPCD sink injecting
//      two DEFER replies (automatic-retry proof) ending ACTIVE + HPD IRQ,
//   4) g6lc_dp_display_top end-to-end: link trains, exact MSA fields,
//      BE/BS/VB-ID framing, bit-exact expanded-RGB565 pixels recovered
//      through a 4-lane 10b/8b decoder + descrambler, timing census,
//      VSync-latched scanout flip, and a 32bpp BGRX line-0 check,
//   5) DpEn=0 tie-off of g6lc_dp_display_top.
//
// Receiver side: each lane is decoded with the proven g6lc_pcie_8b10b_dec
// (identical bit ordering: sym[0]=a wire-first) then descrambled with the
// same Galois LFSR (poly 0x0039) advanced once per decoded symbol. The TX
// encode path is three register stages deep (scrambler -> 8b10b -> stream
// output register) before the combinational decoder, so a three-deep LFSR
// delay line aligns the descramble mask to the symbol.
//
// Pixel gating: control-burst data bytes (MSA fields, VB-ID/Mvid/Maud) and
// IDLE/hblank fill are also kin=0, so pixels are collected only when the
// link is up AND the pixel-data-enable, delayed by the four-register
// pipeline (scrambler, 8b10b, stream output, descrambler), is high. Byte g
// of a frame is striped to lane g%NumLanes, recovered per lane as
// cnt[l]*NumLanes + l.

`timescale 1ns/1ps

import g6lc_apu_vg_pkg::apu_vg_scanout_t;
import g6lc_dp_pkg::*;

// ------------------------------------------------------------------
// Behavioral DPCD sink on the AUX byte PHY. Captures each request burst,
// computes the DPCD reply, drives it back. DeferCount leading
// transactions are answered DEFER without applying the write.
// ------------------------------------------------------------------
module dpcd_sink #(
    parameter int unsigned DeferCount = 0,
    parameter logic [7:0] MaxLinkRate  = DP_RATE_HBR2,
    parameter logic [7:0] MaxLanes     = 8'd4
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        tx_valid_i,
    output logic        tx_ready_o,
    input  logic [7:0]  tx_data_i,
    input  logic        tx_last_i,
    output logic        rx_valid_o,
    output logic [7:0]  rx_data_o,
    output logic        rx_last_o
);
  typedef enum logic [1:0] { S_IDLE, S_PROC, S_RX0, S_RX1 } d_state_e;
  d_state_e state_q;
  logic [7:0] req [0:4];
  logic [2:0] cap_idx_q;
  logic [7:0] rx_b0_q, rx_b1_q;
  int unsigned defer_cnt;
  int unsigned n_defer, n_ack;

  // DPCD image (bw_set_q/lanes_set_q kept for completeness; pattern_q is
  // what the status registers reflect).
  logic [7:0] bw_set_q, lanes_set_q, pattern_q;

  assign tx_ready_o = 1'b1;

  // Per-lane status nibble: bit0 CR_DONE, bit1 EQ_DONE, bit2 SYMBOL_LOCKED.
  function automatic logic [3:0] lane_nib(input logic [7:0] pat);
    if (pat == 8'h21)      return 4'h1;   // TPS1: CR_DONE only
    else if (pat == 8'h22) return 4'h7;   // TPS2: CR|EQ|SYMBOL_LOCKED
    else                   return 4'h0;
  endfunction
  function automatic logic [7:0] dpcd_read(input logic [19:0] a);
    case (a)
      DPCD_MAX_LINK_RATE:      return MaxLinkRate;
      DPCD_MAX_LANE_COUNT:     return MaxLanes;
      DPCD_LANE0_1_STATUS:     return {lane_nib(pattern_q), lane_nib(pattern_q)};
      DPCD_LANE2_3_STATUS:     return {lane_nib(pattern_q), lane_nib(pattern_q)};
      DPCD_LANE_ALIGN_STATUS:  return (pattern_q == 8'h22) ? 8'h01 : 8'h00;
      default:                 return 8'h00;
    endcase
  endfunction

  // Request byte0 = {CMD[3:0], ADDR[19:16]}: cmd in the high nibble, the
  // top address nibble in the low nibble (VESA DP 1.4 section 2.7.7).
  wire [3:0]  req_cmd   = req[0][7:4];
  wire [19:0] req_addr  = {req[0][3:0], req[1], req[2]};
  wire        is_write  = (req_cmd == DP_AUX_NATIVE_WRITE);
  wire        is_read   = (req_cmd == DP_AUX_NATIVE_READ);
  wire [3:0]  rsp_cmd   = (defer_cnt < DeferCount) ? DP_AUX_DEFER : DP_AUX_ACK;

  // verilator lint_off UNUSED
  logic unused_dpcd;
  assign unused_dpcd = ^{bw_set_q, lanes_set_q, n_defer[7:0], n_ack[7:0],
                        defer_cnt[7:0], cap_idx_q};
  // verilator lint_on UNUSED

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q    <= S_IDLE;
      cap_idx_q  <= '0;
      rx_b0_q    <= '0; rx_b1_q <= '0;
      rx_valid_o <= 1'b0; rx_data_o <= '0; rx_last_o <= 1'b0;
      defer_cnt  <= 0; n_defer <= 0; n_ack <= 0;
      bw_set_q   <= '0; lanes_set_q <= '0; pattern_q <= '0;
      for (int i = 0; i < 5; i++) req[i] <= '0;
    end else begin
      rx_valid_o <= 1'b0;
      rx_last_o  <= 1'b0;
      case (state_q)
        S_IDLE: begin
          if (tx_valid_i) begin
            req[cap_idx_q] <= tx_data_i;
            if (tx_last_i) begin
              cap_idx_q <= '0;
              state_q   <= S_PROC;
            end else begin
              cap_idx_q <= cap_idx_q + 3'd1;
            end
          end
        end
        S_PROC: begin
          if (rsp_cmd == DP_AUX_DEFER) begin
            n_defer   <= n_defer + 1;
            defer_cnt <= defer_cnt + 1;
          end else begin
            n_ack <= n_ack + 1;
            if (is_write && (rsp_cmd == DP_AUX_ACK)) begin
              case (req_addr)
                DPCD_LINK_BW_SET:          bw_set_q    <= req[4];
                DPCD_LANE_COUNT_SET:       lanes_set_q <= req[4];
                DPCD_TRAINING_PATTERN_SET: pattern_q   <= req[4];
                default: ;
              endcase
            end
          end
          rx_b0_q <= {rsp_cmd, 4'h0};
          rx_b1_q <= is_read ? dpcd_read(req_addr) : 8'h00;
          if (is_read) begin
            state_q <= S_RX0;             // two reply bytes, last on byte1
          end else begin
            // single reply byte for a write: drive it this cycle
            rx_valid_o <= 1'b1;
            rx_data_o  <= {rsp_cmd, 4'h0};
            rx_last_o  <= 1'b1;
            state_q    <= S_IDLE;
          end
        end
        S_RX0: begin
          rx_valid_o <= 1'b1;
          rx_data_o  <= rx_b0_q;
          rx_last_o  <= 1'b0;
          state_q    <= S_RX1;
        end
        S_RX1: begin
          rx_valid_o <= 1'b1;
          rx_data_o  <= rx_b1_q;
          rx_last_o  <= 1'b1;
          state_q    <= S_IDLE;
        end
        default: state_q <= S_IDLE;
      endcase
    end
  end

endmodule

module tb_g6lc_dp_tx;
  localparam int unsigned HAct   = 64;
  localparam int unsigned VAct   = 16;
  localparam int unsigned HTotal = HAct + 160;        // 224
  localparam int unsigned VTotal = VAct + 45;         // 61
  localparam int unsigned NPIX   = HAct * VAct;       // 1024
  localparam int unsigned NL     = 4;
  localparam int unsigned NPB    = HAct * VAct * 3;   // 3072 pixel bytes/frame
  localparam logic [31:0] SIMPLE_FB = 32'h8ef0_0000;
  localparam logic [31:0] B32_BASE  = 32'hA000_0000;

  logic clk = 0, rst_ni = 0;
  always #5 clk = ~clk;

  int errors = 0, checks = 0;
  task automatic check(input string name, input logic ok);
    checks++;
    if (ok !== 1'b1) begin
      errors++;
      $display("FAIL %s", name);
    end
  endtask

  // ==================================================================
  // CASE 1: exhaustive g6lc_dp_8b10b round-trip
  // ==================================================================
  logic       e1_en = 1'b1, e1_kin = 1'b0;
  logic [7:0] e1_data = 8'h00;
  wire [9:0]  e1_sym;  wire e1_rd, e1_kerr;
  wire [7:0]  d1_data; wire d1_k, d1_err, d1_derr, d1_comma; wire d1_rd;

  g6lc_dp_8b10b #(.DpEn(1'b1)) enc1 (
    .clk_i(clk), .rst_ni(rst_ni), .en_i(e1_en), .kin_i(e1_kin),
    .data_i(e1_data), .disp_rst_i(1'b0),
    .sym_o(e1_sym), .rd_o(e1_rd), .kerr_o(e1_kerr)
  );
  g6lc_pcie_8b10b_dec dec1 (
    .clk_i(clk), .rst_ni(rst_ni), .en_i(1'b1), .sym_i(e1_sym),
    .data_o(d1_data), .k_o(d1_k), .err_o(d1_err), .disp_err_o(d1_derr),
    .comma_o(d1_comma), .rd_o(d1_rd)
  );

  // Dedicated encoder for the deterministic both-RD coverage sweep. Its
  // inputs are driven only by cov_run so rd_o can be attributed per symbol;
  // disp_rst_i forces rd_q=0 (RD-) and a seed byte forces rd_q=1 (RD+) so
  // every data byte is provably encoded at both running-disparity polarities.
  logic       cov_en = 1'b1, cov_kin = 1'b0, cov_drestr = 1'b0;
  logic [7:0] cov_data = 8'h00;
  wire        cov_rd;
  g6lc_dp_8b10b #(.DpEn(1'b1)) enc_cov (
    .clk_i(clk), .rst_ni(rst_ni), .en_i(cov_en), .kin_i(cov_kin),
    .data_i(cov_data), .disp_rst_i(cov_drestr),
    .sym_o(), .rd_o(cov_rd), .kerr_o()
  );

  localparam int COV_MAX = 1400;
  localparam int TAG_IGN = 256, TAG_PROBE = 257;
  logic [7:0] cov_d  [0:COV_MAX-1];
  logic       cov_k  [0:COV_MAX-1];
  logic       cov_dr [0:COV_MAX-1];
  int         cov_tag[0:COV_MAX-1];
  int         cov_n;
  logic [1:0] cov_seen [0:255];   // [0]=seen at RD-, [1]=seen at RD+
  logic [7:0] cov_probe_rd;

  // cov_seen[ptag][0]=RD-, [1]=RD+; cov_rd=0 -> RD-, 1 -> RD+.
  task automatic cov_note(input int ptag);
    if (ptag >= 0 && ptag < 256)
      cov_seen[ptag] <= cov_seen[ptag] | (cov_rd ? 2'b10 : 2'b01);
    else if (ptag == TAG_PROBE)
      cov_probe_rd <= {7'b0, cov_rd};
  endtask

  // Stream cov_n symbols through enc_cov, one per clock. cov_rd (rd_o) for
  // symbol j is captured at the negedge following its encoding posedge and
  // folded into cov_seen[tag]; TAG_PROBE records the raw rd into cov_probe_rd.
  task automatic cov_run;
    int j, ptag;
    @(negedge clk);
    cov_data <= cov_d[0]; cov_kin <= cov_k[0]; cov_drestr <= cov_dr[0];
    ptag = cov_tag[0];
    for (j = 1; j < cov_n; j++) begin
      @(negedge clk);
      cov_note(ptag);
      cov_data <= cov_d[j]; cov_kin <= cov_k[j]; cov_drestr <= cov_dr[j];
      ptag = cov_tag[j];
    end
    @(negedge clk);
    cov_note(ptag);
  endtask

  // Deterministic per-byte both-RD coverage. For every byte b emit
  // [disp_rst, b]      -> rd_o(b)=0 (RD-)
  // [disp_rst, seed, b]-> rd_o(b)=1 (RD+), where seed leaves rd_q=1 from RD-.
  task automatic case1_rd_coverage;
    int b, c, covmiss, seed;
    logic [7:0] probe_rd;
    // ---- find an RD+ seed: byte leaving rd_q=1 when encoded from RD- ----
    seed = -1;
    for (c = 0; c < 256; c++) begin
      cov_n = 3;
      cov_d[0]=8'h00; cov_k[0]=1'b0; cov_dr[0]=1'b1; cov_tag[0]=TAG_IGN;
      cov_d[1]=c[7:0]; cov_k[1]=1'b0; cov_dr[1]=1'b0; cov_tag[1]=TAG_IGN;
      cov_d[2]=8'h00; cov_k[2]=1'b0; cov_dr[2]=1'b0; cov_tag[2]=TAG_PROBE;
      cov_run();
      probe_rd = cov_probe_rd;
      if (probe_rd === 8'h01) begin seed = c; c = 999; end
    end
    check("8b10b RD+ seed found", seed >= 0);
    // ---- per-byte both-RD coverage ----
    for (b = 0; b < 256; b++) cov_seen[b] = 2'b00;
    cov_n = 0;
    for (b = 0; b < 256; b++) begin
      cov_d[cov_n]=8'h00; cov_k[cov_n]=1'b0; cov_dr[cov_n]=1'b1; cov_tag[cov_n]=TAG_IGN; cov_n++;
      cov_d[cov_n]=b[7:0]; cov_k[cov_n]=1'b0; cov_dr[cov_n]=1'b0; cov_tag[cov_n]=b;      cov_n++;
      cov_d[cov_n]=8'h00; cov_k[cov_n]=1'b0; cov_dr[cov_n]=1'b1; cov_tag[cov_n]=TAG_IGN; cov_n++;
      cov_d[cov_n]=(seed >= 0) ? seed[7:0] : 8'h00;
      cov_k[cov_n]=1'b0; cov_dr[cov_n]=1'b0; cov_tag[cov_n]=TAG_IGN; cov_n++;
      cov_d[cov_n]=b[7:0]; cov_k[cov_n]=1'b0; cov_dr[cov_n]=1'b0; cov_tag[cov_n]=b;      cov_n++;
    end
    cov_run();
    covmiss = 0;
    for (b = 0; b < 256; b++)
      if (cov_seen[b] !== 2'b11) covmiss++;
    check("8b10b per-byte both-RD coverage", covmiss == 0);
  endtask

  // Present one {kin,data} symbol; inputs held until the next drive.
  task automatic c1_sym(input logic [7:0] d, input logic k);
    @(negedge clk);
    e1_data <= d; e1_kin <= k;
  endtask
  // Sample the decode result two cycles after presenting (enc reg + dec).
  task automatic c1_sample(output logic [7:0] dd, output logic dk,
                           output logic de, output logic dde, output logic dkerr,
                           output logic drd);
    @(negedge clk); @(negedge clk);
    dd=8'h00; dk=0; de=0; dde=0; dkerr=0; drd=0;
    dd    = d1_data; dk = d1_k; de = d1_err; dde = d1_derr;
    dkerr = e1_kerr;  drd = e1_rd;
  endtask

  task automatic case1_sweeps;
    int ord, b, i, bad, rd0, rd1, derr_bad;
    logic [7:0] dd; logic dk, de, dde, dkerr, drd;
    bad = 0; rd0 = 0; rd1 = 0; derr_bad = 0;

    // Three orderings give each byte several distinct RD contexts.
    for (ord = 0; ord < 3; ord++) begin
      for (i = 0; i < 256; i++) begin
        case (ord)
          0: b = i;
          1: b = 255 - i;
          default: b = (i * 73 + 31) & 8'hFF;   // odd stride -> phase shift
        endcase
        c1_sym(b[7:0], 1'b0);
        c1_sample(dd, dk, de, dde, dkerr, drd);
        if (dd !== b[7:0] || dk !== 1'b0 || de !== 1'b0 || dkerr !== 1'b0) begin
          if (bad < 6) begin
            bad++;
            $display("FAIL enc ord%0d byte=%02h got=%02h k=%b err=%b kerr=%b",
                     ord, b[7:0], dd, dk, de, dkerr);
          end
        end
        if (dde !== 1'b0) derr_bad++;
        if (drd === 1'b1) rd1++; else rd0++;
      end
    end
    check("8b10b all-256 decode bit-exact (3 orderings)", bad == 0);
    check("8b10b running disparity bounded (disp_err=0)", derr_bad == 0);
    check("8b10b both RD exercised", (rd0 > 100) && (rd1 > 100));
    e1_data <= 8'h00; e1_kin <= 1'b0;
  endtask

  task automatic case1_ksyms;
    // All 12 valid K-symbols: K28.0..7 then K23.7,K27.7,K29.7,K30.7.
    logic [7:0] ks [0:11];
    int i, bad;
    ks[0]=8'h1C; ks[1]=8'h3C; ks[2]=8'h5C; ks[3]=8'h7C;
    ks[4]=8'h9C; ks[5]=8'hBC; ks[6]=8'hDC; ks[7]=8'hFC;
    ks[8]=DP_K_FE; ks[9]=DP_K_BE; ks[10]=DP_K_SE; ks[11]=DP_K_FS;
    bad = 0;
    for (i = 0; i < 12; i++) begin
      c1_sym(ks[i], 1'b1);
      begin
        logic [7:0] dd; logic dk, de, dde, dkerr, drd;
        c1_sample(dd, dk, de, dde, dkerr, drd);
        if (dd !== ks[i] || dk !== 1'b1 || de !== 1'b0 || dkerr !== 1'b0) begin
          if (bad < 6) begin
            bad++;
            $display("FAIL ksym[%0d]=%02h got=%02h k=%b err=%b kerr=%b",
                     i, ks[i], dd, dk, de, dkerr);
          end
        end
      end
    end
    check("8b10b 12 K-symbols decode", bad == 0);
    // invalid K: K29.0 (x=29,y=0 -> data 0x1D) is not a valid control symbol.
    c1_sym(8'h1D, 1'b1);
    begin
      logic [7:0] dd; logic dk, de, dde, dkerr, drd;
      c1_sample(dd, dk, de, dde, dkerr, drd);
      check("8b10b invalid K flags kerr", dkerr === 1'b1);
    end
    e1_data <= 8'h00; e1_kin <= 1'b0;
  endtask

  // ==================================================================
  // CASE 2: g6lc_dp_scrambler
  // ==================================================================
  logic       s2_en = 1'b1, s2_scr = 1'b1, s2_kin = 1'b0;
  logic [7:0] s2_data = 8'h00;
  wire        s2_kin_o; wire [7:0] s2_data_o;
  g6lc_dp_scrambler #(.DpEn(1'b1)) scr2 (
    .clk_i(clk), .rst_ni(rst_ni), .en_i(s2_en), .scramble_en_i(s2_scr),
    .kin_i(s2_kin), .data_i(s2_data), .kin_o(s2_kin_o), .data_o(s2_data_o)
  );

  task automatic case2_scrambler;
    logic [7:0] exp_seq [0:7];
    logic [7:0] got [0:7];
    int i, bad;
    exp_seq[0]=8'hFF; exp_seq[1]=8'h17; exp_seq[2]=8'hC0; exp_seq[3]=8'h14;
    exp_seq[4]=8'hB2; exp_seq[5]=8'hE7; exp_seq[6]=8'h02; exp_seq[7]=8'h82;
    for (i = 0; i < 8; i++) got[i] = 8'h00;
    // Reset the LFSR with K_SR, then feed 0x00 and capture the exact
    // VESA sequence. data_o is registered, so capture one cycle behind.
    @(negedge clk); s2_kin <= 1'b1; s2_data <= DP_K_SR; s2_scr <= 1'b1;
    @(negedge clk); s2_kin <= 1'b0; s2_data <= 8'h00; s2_scr <= 1'b1;
    for (i = 0; i < 8; i++) begin
      @(negedge clk);
      got[i] = s2_data_o;
      s2_data <= 8'h00;
    end
    bad = 0;
    for (i = 0; i < 8; i++)
      if (got[i] !== exp_seq[i]) begin
        bad++;
        if (bad < 4) $display("FAIL scr seq[%0d] got=%02h exp=%02h", i, got[i], exp_seq[i]);
      end
    check("scrambler VESA sequence FF17C014B2E70282", bad == 0);
    // K passthrough: feed BS -> data_o==BS, kin_o==1, LFSR still advances.
    @(negedge clk); s2_kin <= 1'b1; s2_data <= DP_K_BS; s2_scr <= 1'b1;
    @(negedge clk); @(negedge clk);
    check("scrambler K passthrough", s2_data_o === DP_K_BS && s2_kin_o === 1'b1);
    // SR reset: K_SR resets LFSR; next two 0x00 -> FF,17. Capture one symbol
    // per negedge (same pacing as the 8-symbol sequence above) so no extra
    // 0x00 slips through between the two reads.
    @(negedge clk); s2_kin <= 1'b1; s2_data <= DP_K_SR; s2_scr <= 1'b1;
    @(negedge clk); s2_kin <= 1'b0; s2_data <= 8'h00; s2_scr <= 1'b1;
    begin
      logic [7:0] g2 [0:1];
      for (int i = 0; i < 2; i++) begin
        @(negedge clk);
        g2[i] = s2_data_o;
        s2_data <= 8'h00;
      end
      check("scrambler SR reset -> FF,17", g2[0] === 8'hFF && g2[1] === 8'h17);
    end
    // scramble_en=0 passthrough.
    @(negedge clk); s2_scr <= 1'b0; s2_data <= 8'hA5; s2_kin <= 1'b0;
    @(negedge clk); @(negedge clk);
    check("scrambler disable passthrough", s2_data_o === 8'hA5);
    s2_scr <= 1'b1; s2_data <= 8'h00; s2_kin <= 1'b0;
  endtask

  // ==================================================================
  // CASE 3: aux + link_train standalone vs DPCD sink (2 DEFERs)
  // ==================================================================
  logic        a3_cmd_valid, a3_cmd_ready, a3_cmd_write;
  logic [19:0] a3_cmd_addr; logic [7:0] a3_cmd_wdata;
  logic        a3_rsp_valid, a3_rsp_ok; logic [3:0] a3_rsp_status; logic [7:0] a3_rsp_rdata;
  logic        a3_tx_valid, a3_tx_ready, a3_tx_last, a3_rx_valid, a3_rx_last;
  logic [7:0]  a3_tx_data, a3_rx_data;
  logic        a3_hpd = 1'b1, a3_hpd_conn, a3_hpd_irq;
  dp_lt_mode_e a3_lt_mode; logic [2:0] a3_lanes; logic [7:0] a3_rate;
  logic        a3_link_up, a3_fail;

  g6lc_dp_aux #(.DpEn(1'b1)) i_aux3 (
    .clk_i(clk), .rst_ni(rst_ni),
    .cmd_valid_i(a3_cmd_valid), .cmd_ready_o(a3_cmd_ready),
    .cmd_write_i(a3_cmd_write), .cmd_addr_i(a3_cmd_addr), .cmd_wdata_i(a3_cmd_wdata),
    .rsp_valid_o(a3_rsp_valid), .rsp_ok_o(a3_rsp_ok),
    .rsp_status_o(a3_rsp_status), .rsp_rdata_o(a3_rsp_rdata),
    .aux_tx_valid_o(a3_tx_valid), .aux_tx_ready_i(a3_tx_ready),
    .aux_tx_data_o(a3_tx_data), .aux_tx_last_o(a3_tx_last),
    .aux_rx_valid_i(a3_rx_valid), .aux_rx_data_i(a3_rx_data), .aux_rx_last_i(a3_rx_last),
    .hpd_i(a3_hpd), .hpd_connected_o(a3_hpd_conn), .hpd_irq_o(a3_hpd_irq)
  );

  dpcd_sink #(.DeferCount(2), .MaxLinkRate(DP_RATE_HBR2), .MaxLanes(8'd4)) sink3 (
    .clk_i(clk), .rst_ni(rst_ni),
    .tx_valid_i(a3_tx_valid), .tx_ready_o(a3_tx_ready), .tx_data_i(a3_tx_data),
    .tx_last_i(a3_tx_last),
    .rx_valid_o(a3_rx_valid), .rx_data_o(a3_rx_data), .rx_last_o(a3_rx_last)
  );

  g6lc_dp_link_train #(.DpEn(1'b1), .MaxLanes(4), .MaxRate(DP_RATE_HBR),
                       .TrainWaitCycles(16)) i_train3 (
    .clk_i(clk), .rst_ni(rst_ni),
    .hpd_connected_i(a3_hpd_conn), .retrain_i(1'b0),
    .aux_cmd_valid_o(a3_cmd_valid), .aux_cmd_ready_i(a3_cmd_ready),
    .aux_cmd_write_o(a3_cmd_write), .aux_cmd_addr_o(a3_cmd_addr),
    .aux_cmd_wdata_o(a3_cmd_wdata),
    .aux_rsp_valid_i(a3_rsp_valid), .aux_rsp_ok_i(a3_rsp_ok),
    .aux_rsp_rdata_i(a3_rsp_rdata),
    .lt_mode_o(a3_lt_mode), .active_lanes_o(a3_lanes), .active_rate_o(a3_rate),
    .link_up_o(a3_link_up), .train_fail_o(a3_fail)
  );

  task automatic case3_link_train;
    int guard;
    guard = 0;
    while (!a3_link_up && guard < 40000) begin @(posedge clk); guard++; end
    check("case3 link_up", a3_link_up === 1'b1);
    check("case3 active_lanes==4", a3_lanes === 3'd4);
    check("case3 active_rate==HBR", a3_rate === DP_RATE_HBR);
    check("case3 lt_mode ACTIVE", a3_lt_mode == DP_LT_ACTIVE);
    check("case3 sink saw >=2 defers", sink3.n_defer >= 2);
    check("case3 sink saw acks", sink3.n_ack >= 8);
    // HPD short-pulse IRQ: pull hpd_i low briefly then release high.
    @(negedge clk); a3_hpd = 1'b0;
    repeat (4) @(negedge clk);
    @(negedge clk); a3_hpd = 1'b1;
    // count irq pulses over a window (hpd_irq_o is a 1-cycle pulse). The
    // pulse fires on the first posedge after hpd_i returns high, so sample
    // starting at that very posedge -- no leading wait or it is missed.
    begin
      int irq_seen = 0;
      for (int i = 0; i < 400; i++) begin
        @(posedge clk); #1;
        if (a3_hpd_irq) irq_seen++;
      end
      check("case3 hpd_irq pulse", irq_seen >= 1);
    end
    a3_hpd = 1'b1;
  endtask

  // ==================================================================
  // CASE 4: g6lc_dp_display_top end-to-end
  // ==================================================================
  apu_vg_scanout_t scanout_i;
  logic            scanout_flush_i = 1'b0;

  wire        dp_ar_valid, dp_r_ready, dp_link_up, dp_hpd_conn, dp_hpd_irq;
  wire        dp_msa_sent, dp_hs, dp_vs, dp_de, dp_event;
  wire [31:0] dp_ar_addr; wire [7:0] dp_ar_len; wire [2:0] dp_ar_size; wire [1:0] dp_ar_burst;
  wire [NL-1:0][9:0] dp_sym;
  wire        dp_aux_tx_valid, dp_aux_tx_ready, dp_aux_tx_last, dp_aux_rx_valid, dp_aux_rx_last;
  wire [7:0]  dp_aux_tx_data, dp_aux_rx_data;
  logic        dp_hpd = 1'b1;

  g6lc_dp_display_top #(.DpEn(1'b1), .NumLanes(NL), .HAct(HAct), .VAct(VAct),
                        .TrainWaitCycles(16)) dut (
    .clk_i(clk), .rst_ni(rst_ni),
    .scanout_i(scanout_i), .scanout_flush_i(scanout_flush_i),
    .ar_valid_o(dp_ar_valid), .ar_ready_i(1'b1),
    .ar_addr_o(dp_ar_addr), .ar_len_o(dp_ar_len), .ar_size_o(dp_ar_size), .ar_burst_o(dp_ar_burst),
    .r_valid_i(dp_r_valid), .r_ready_o(dp_r_ready), .r_data_i(dp_r_data), .r_last_i(dp_r_last),
    .hpd_i(dp_hpd),
    .aux_tx_valid_o(dp_aux_tx_valid), .aux_tx_ready_i(dp_aux_tx_ready),
    .aux_tx_data_o(dp_aux_tx_data), .aux_tx_last_o(dp_aux_tx_last),
    .aux_rx_valid_i(dp_aux_rx_valid), .aux_rx_data_i(dp_aux_rx_data), .aux_rx_last_i(dp_aux_rx_last),
    .dp_sym_o(dp_sym), .link_up_o(dp_link_up), .hpd_connected_o(dp_hpd_conn),
    .hpd_irq_o(dp_hpd_irq), .msa_sent_o(dp_msa_sent),
    .hs_o(dp_hs), .vs_o(dp_vs), .de_o(dp_de), .display_event_o(dp_event)
  );

  // DpEn=0 twin: every output must stay quiet.
  wire        off_ar_v, off_r_rdy, off_aux_txv, off_aux_txlast;
  wire        off_linkup, off_hpdconn, off_hpdirq, off_msasent;
  wire        off_hs, off_vs, off_de, off_event;
  wire [NL-1:0][9:0] off_sym;
  wire [7:0]  off_aux_txdata;
  logic        off_hpd = 1'b1;
  g6lc_dp_display_top #(.DpEn(1'b0), .NumLanes(NL)) dut_off (
    .clk_i(clk), .rst_ni(rst_ni),
    .scanout_i(scanout_i), .scanout_flush_i(scanout_flush_i),
    .ar_valid_o(off_ar_v), .ar_ready_i(1'b1),
    .ar_addr_o(), .ar_len_o(), .ar_size_o(), .ar_burst_o(),
    .r_valid_i(1'b0), .r_ready_o(off_r_rdy), .r_data_i(64'h0), .r_last_i(1'b0),
    .hpd_i(off_hpd),
    .aux_tx_valid_o(off_aux_txv), .aux_tx_ready_i(1'b1),
    .aux_tx_data_o(off_aux_txdata), .aux_tx_last_o(off_aux_txlast),
    .aux_rx_valid_i(1'b0), .aux_rx_data_i(8'h0), .aux_rx_last_i(1'b0),
    .dp_sym_o(off_sym), .link_up_o(off_linkup), .hpd_connected_o(off_hpdconn),
    .hpd_irq_o(off_hpdirq), .msa_sent_o(off_msasent),
    .hs_o(off_hs), .vs_o(off_vs), .de_o(off_de), .display_event_o(off_event)
  );

  // ---- synthetic framebuffers (indexed by addr[11:0]) ----
  function automatic logic [15:0] pix16(input int x, input int y);
    return {x[4:0], y[5:0], x[4:0] ^ y[4:0]};
  endfunction
  function automatic logic [63:0] beat16(input logic [31:0] a);
    int unsigned y, b;
    y = a[11:7];
    b = a[6:3];
    return {pix16(b * 4 + 3, y), pix16(b * 4 + 2, y),
            pix16(b * 4 + 1, y), pix16(b * 4 + 0, y)};
  endfunction
  // 32bpp B8G8R8X8 input: input line pitch 256B, 2 px32 per beat.
  // DUT packs px[23:16]->R, [15:8]->G, [7:0]->B into RGB565.
  function automatic logic [31:0] px32(input int x, input int y);
    return {8'h5A, x[7:0], x[7:0] ^ y[7:0], y[7:0]};
  endfunction
  function automatic logic [63:0] beat32(input logic [31:0] a);
    int unsigned iln, ki;
    iln = a[11:8];
    ki  = a[7:3];
    return {px32(2 * ki + 1, iln), px32(2 * ki, iln)};
  endfunction
  // RGB565 -> expanded RGB888 as the scanout emits it.
  function automatic logic [7:0] exp5(input logic [4:0] c);
    return {c, c[4:2]};
  endfunction
  function automatic logic [7:0] exp6(input logic [5:0] c);
    return {c, c[5:4]};
  endfunction
  function automatic logic [15:0] exp32_565(input int x, input int y);
    // pack_rgb565(bgr=1): r=px[23:16], g=px[15:8], b=px[7:0]
    return {x[7:3], x[7:2] ^ y[7:2], y[7:3]};
  endfunction

  // ---- AXI read slave ----
  logic        dp_r_valid = 0, dp_r_last = 0;
  logic [63:0] dp_r_data = 0;
  logic [31:0] dp_r_addr_q = 0;
  logic [7:0]  dp_r_len_q  = 0;
  logic        dp_r_active_q = 0, dp_r_32bpp_q = 0;
  logic [8:0]  dp_r_beat_q  = 0;
  int          dp_ar_count  = 0;
  localparam int AR_MAX = 1024;
  logic [31:0] dp_ar_addr_seen [0:AR_MAX-1];
  logic [7:0]  dp_ar_len_seen  [0:AR_MAX-1];

  always_ff @(posedge clk) begin
    if (!rst_ni) begin
      dp_r_active_q <= 1'b0; dp_r_beat_q <= 9'd0; dp_r_32bpp_q <= 1'b0;
      dp_ar_count <= 0;
    end else begin
      if (!dp_r_active_q && dp_ar_valid) begin
        dp_r_addr_q   <= dp_ar_addr;
        dp_r_len_q    <= dp_ar_len;
        dp_r_32bpp_q  <= (dp_ar_len == 8'd255);
        dp_r_beat_q   <= 9'd0;
        dp_r_active_q <= 1'b1;
        if (dp_ar_count < AR_MAX) begin
          dp_ar_addr_seen[dp_ar_count] <= dp_ar_addr;
          dp_ar_len_seen [dp_ar_count] <= dp_ar_len;
        end
        dp_ar_count <= dp_ar_count + 1;
      end else if (dp_r_active_q) begin
        if (dp_r_valid && dp_r_ready) begin
          if (dp_r_beat_q == {1'b0, dp_r_len_q}) dp_r_active_q <= 1'b0;
          dp_r_beat_q <= dp_r_beat_q + 9'd1;
        end
      end
    end
  end
  always_comb begin
    if (dp_r_active_q) begin
      dp_r_valid = 1'b1;
      dp_r_last  = (dp_r_beat_q == {1'b0, dp_r_len_q});
      dp_r_data  = dp_r_32bpp_q
                   ? beat32(dp_r_addr_q + {20'h0, dp_r_beat_q, 3'b0})
                   : beat16(dp_r_addr_q + {20'h0, dp_r_beat_q, 3'b0});
    end else begin
      dp_r_valid = 1'b0; dp_r_last = 1'b0; dp_r_data = 64'h0;
    end
  end

  // ---- DPCD sink for the display_top AUX ----
  dpcd_sink #(.DeferCount(0), .MaxLinkRate(DP_RATE_HBR2), .MaxLanes(8'd4)) sink4 (
    .clk_i(clk), .rst_ni(rst_ni),
    .tx_valid_i(dp_aux_tx_valid), .tx_ready_o(dp_aux_tx_ready),
    .tx_data_i(dp_aux_tx_data), .tx_last_i(dp_aux_tx_last),
    .rx_valid_o(dp_aux_rx_valid), .rx_data_o(dp_aux_rx_data), .rx_last_o(dp_aux_rx_last)
  );

  // ---- 4-lane 10b/8b decode ----
  wire [7:0] dec_b [0:NL-1];
  wire       dec_k [0:NL-1], dec_err [0:NL-1];
  genvar gl;
  generate
    for (gl = 0; gl < NL; gl++) begin : gen_dec
      wire [9:0] d_sym;
      assign d_sym = dp_sym[gl];
      g6lc_pcie_8b10b_dec ldc (
        .clk_i(clk), .rst_ni(rst_ni), .en_i(1'b1), .sym_i(d_sym),
        .data_o(dec_b[gl]), .k_o(dec_k[gl]), .err_o(dec_err[gl]),
        .disp_err_o(), .comma_o(), .rd_o()
      );
    end
  endgenerate

  // ---- descramble: Galois LFSR poly 0x0039, 3-deep delay for pipeline ----
  function automatic logic [15:0] lfsr_step8(input logic [15:0] s);
    logic [15:0] t;
    begin
      t = s;
      for (int i = 0; i < 8; i++)
        t = t[15] ? ({t[14:0], 1'b0} ^ 16'h0039) : {t[14:0], 1'b0};
      return t;
    end
  endfunction
  function automatic logic [7:0] lfsr_mask(input logic [15:0] l);
    return {l[8], l[9], l[10], l[11], l[12], l[13], l[14], l[15]};
  endfunction

  logic [15:0] dlfsr [0:NL-1][0:3];
  logic        rxk  [0:NL-1];
  logic [7:0]  rxb  [0:NL-1];
  // Descramble only while the link is up (ACTIVE); the LFSR advances every
  // decoded symbol regardless so it stays aligned through TPS/IDLE.
  logic        scr_on;
  assign scr_on = dp_link_up;

  always_ff @(posedge clk or negedge rst_ni) begin
    if (!rst_ni) begin
      for (int l = 0; l < NL; l++) begin
        for (int d = 0; d < 4; d++) dlfsr[l][d] <= 16'hFFFF;
        rxk[l] <= 1'b0; rxb[l] <= 8'h00;
      end
    end else begin
      for (int l = 0; l < NL; l++) begin
        dlfsr[l][3] <= dlfsr[l][2];
        dlfsr[l][2] <= dlfsr[l][1];
        dlfsr[l][1] <= dlfsr[l][0];
        if (dec_k[l] && (dec_b[l] == DP_K_SR)) dlfsr[l][0] <= 16'hFFFF;
        else                                   dlfsr[l][0] <= lfsr_step8(dlfsr[l][0]);
        rxk[l] <= dec_k[l];
        rxb[l] <= (scr_on && !dec_k[l]) ? (dec_b[l] ^ lfsr_mask(dlfsr[l][3]))
                                      : dec_b[l];
      end
    end
  end

  // de_o extended by the same DE_TAIL post-de window the stream uses, so the
  // collection window stays open while the FIFO drains each line's tail.
  localparam int unsigned DE_TAIL = 16;
  logic [4:0] de_tail_q;
  // de_ext delayed by the four-register pipeline to align with rxb
  // (src->scrambler->8b10b->lane_sym->comb-dec->rxb = 4 cycles).
  wire de_ext = dp_de || (de_tail_q != 5'd0);
  logic de_d0, de_d1, de_d2, de_d3;
  always_ff @(posedge clk or negedge rst_ni) begin
    if (!rst_ni) begin
      de_tail_q <= '0; de_d0 <= 1'b0; de_d1 <= 1'b0; de_d2 <= 1'b0; de_d3 <= 1'b0;
    end else begin
      if (dp_de)                 de_tail_q <= 5'(DE_TAIL);
      else if (de_tail_q != 5'd0) de_tail_q <= de_tail_q - 5'd1;
      de_d0 <= de_ext; de_d1 <= de_d0; de_d2 <= de_d1; de_d3 <= de_d2;
    end
  end

  // ---- SST framing + pixel reassembly ----
  // Striping invariant: pixel byte global index g -> lane g % NumLanes.
  // Per-lane counters (reset each frame at MSA-SE) recover g = cnt[l]*NL + l.
  logic [10:0] px_cnt [0:NL-1];
  logic [7:0]  px_buf [0:NPB-1];
  typedef enum logic [1:0] { M_IDLE, M_SS1, M_DATA } msa_state_e;
  msa_state_e msa_state;
  logic [4:0]  msa_idx;
  logic [7:0]  msa_bytes [0:23];
  int          msa_seen;
  // framing counters (ACTIVE only): BE/BS per line, VB-ID after each BS.
  int be_seen, bs_seen, vbid_seen;
  logic prev_bs;
  // After each BS the BLANK burst carries three kin=0 secondary-data bytes
  // (VB-ID, Mvid, Maud) that must not be collected as pixels; skip them.
  logic [2:0] sec_skip;

  task automatic check_frame_pixels(input int frame_tag, input int bpp_mode);
    // bpp_mode 0 -> 16bpp pix16; 1 -> 32bpp exp32_565 (line0 only checked
    // by caller via npix argument folded into the loop bound below).
    int p, x, y, bad, npix;
    logic [15:0] rgb; logic [7:0] er, eg, eb;
    npix = (bpp_mode == 0) ? NPIX : HAct;   // 32bpp: line0 only
    bad = 0;
    for (p = 0; p < npix; p++) begin
      x = p % HAct; y = p / HAct;
      rgb = (bpp_mode == 0) ? pix16(x, y) : exp32_565(x, y);
      er = exp5(rgb[15:11]); eg = exp6(rgb[10:5]); eb = exp5(rgb[4:0]);
      if (px_buf[3*p] !== er || px_buf[3*p+1] !== eg || px_buf[3*p+2] !== eb) begin
        if (bad < 6) begin
          bad++;
          $display("FAIL px%0d (x=%0d y=%0d) got=%02h%02h%02h exp=%02h%02h%02h",
                   p, x, y, px_buf[3*p], px_buf[3*p+1], px_buf[3*p+2], er, eg, eb);
        end
      end
    end
    checks++;
    if (bad != 0) begin errors++; $display("FAIL frame%0d(%0dbpp) mismatches=%0d", frame_tag, bpp_mode*16, bad); end
  endtask

  // Sample descrambled lane streams at negedge (registered, stable).
  always @(negedge clk) begin
    if (!rst_ni) begin
      for (int l = 0; l < NL; l++) px_cnt[l] <= '0;
      msa_state <= M_IDLE; msa_idx <= '0;
      msa_seen <= 0; be_seen <= 0; bs_seen <= 0; vbid_seen <= 0; prev_bs <= 1'b0;
      sec_skip <= 3'd0;
      for (int i = 0; i < 24; i++) msa_bytes[i] <= '0;
    end else begin
      // ---- MSA parse on lane 0 (K-symbols have rxk==1) ----
      case (msa_state)
        M_IDLE: begin
          if (rxk[0] && (rxb[0] == DP_K_SS)) msa_state <= M_SS1;
        end
        M_SS1: begin
          if (rxk[0] && (rxb[0] == DP_K_SS)) begin
            msa_state <= M_DATA; msa_idx <= '0;
          end else begin
            msa_state <= M_IDLE;
          end
        end
        M_DATA: begin
          if (rxk[0]) begin
            if (rxb[0] == DP_K_SE) begin
              msa_state <= M_IDLE; msa_seen <= msa_seen + 1;
              for (int l = 0; l < NL; l++) px_cnt[l] <= '0;   // new frame
            end
          end else if (msa_idx < 5'd24) begin
            msa_bytes[msa_idx] <= rxb[0];
            msa_idx <= msa_idx + 5'd1;
          end
        end
        default: msa_state <= M_IDLE;
      endcase

      // ---- framing counters on lane 0, ACTIVE only ----
      if (dp_link_up && rxk[0]) begin
        if (rxb[0] == DP_K_BE) be_seen <= be_seen + 1;
        if (rxb[0] == DP_K_BS) begin
          bs_seen <= bs_seen + 1;
          prev_bs <= 1'b1;
        end
      end
      // VB-ID is the kin=0 byte right after a BS (0x00 placeholder).
      if (dp_link_up && prev_bs && !rxk[0]) begin
        if (rxb[0] == 8'h00) vbid_seen <= vbid_seen + 1;
        prev_bs <= 1'b0;
      end
      // sec_skip arms on every BS and free-runs down one per cycle so the
      // three kin=0 BLANK data bytes (VB-ID/Mvid/Maud) are never collected.
      if (dp_link_up && rxk[0] && (rxb[0] == DP_K_BS)) sec_skip <= 3'd3;
      else if (sec_skip != 3'd0)                          sec_skip <= sec_skip - 3'd1;

      // ---- pixel collection: link up + delayed de + kin=0 + not sec ----
      if (dp_link_up && de_d3 && (sec_skip == 3'd0)) begin
        for (int l = 0; l < NL; l++) begin
          if (!rxk[l]) begin
            if (px_cnt[l] < 11'd768) begin
              px_buf[px_cnt[l]*NL + l] <= rxb[l];
            end
            px_cnt[l] <= px_cnt[l] + 11'd1;
          end
        end
      end
    end
  end

  // ==================================================================
  // Main sequence
  // ==================================================================
  initial begin
    scanout_i = '{enabled: 1'b0, res_id: 32'h0, base_addr: 64'h0,
                  stride: 32'h0, width: 16'h0, height: 16'h0,
                  rect_x: 16'h0, rect_y: 16'h0, format: 8'h0,
                  flush_seq: 16'h0};
    scanout_flush_i = 1'b0;

    repeat (4) @(posedge clk);
    rst_ni = 1'b1;
    repeat (8) @(posedge clk);

    e1_data <= 8'h00; e1_kin <= 1'b0;
    s2_data <= 8'h00; s2_kin <= 1'b0; s2_scr <= 1'b1;
    a3_hpd = 1'b1; dp_hpd = 1'b1;

    // ---- CASE 1 ----
    case1_sweeps();
    case1_ksyms();
    case1_rd_coverage();

    // ---- CASE 2 ----
    case2_scrambler();

    // ---- CASE 3 ----
    case3_link_train();

    // ---- CASE 4 ----
    begin : c4
      int g;
      g = 0;
      while (!dp_link_up && g < 60000) begin @(posedge clk); g++; end
      check("case4 link_up", dp_link_up === 1'b1);
      check("case4 hpd_connected", dp_hpd_conn === 1'b1);
      // wait for two MSA frames so px_buf holds a complete frame
      g = 0;
      while (msa_seen < 2 && g < HTotal*VTotal*4) begin @(posedge clk); g++; end
      check("case4 saw >=2 MSA frames", msa_seen >= 2);
      // wait until the full 16bpp frame's bytes are collected into px_buf
      // (px_cnt was reset at this frame's MSA-SE, so poll for a full frame).
      g = 0;
      while ((px_cnt[0]+px_cnt[1]+px_cnt[2]+px_cnt[3] < NPIX*3) &&
             g < HTotal*VTotal*2) begin @(posedge clk); g++; end
      check_frame_pixels(0, 0);
      // MSA field checks (msa_bytes = 24 data bytes: mvid..misc1)
      check("case4 MSA mvid",   {msa_bytes[0],msa_bytes[1],msa_bytes[2]} == 24'd0);
      check("case4 MSA htotal", {msa_bytes[3], msa_bytes[4]}  == 16'(HTotal));
      check("case4 MSA vtotal", {msa_bytes[5], msa_bytes[6]}  == 16'(VTotal));
      check("case4 MSA hstart", {msa_bytes[7], msa_bytes[8]}  == 16'd0);
      check("case4 MSA vstart", {msa_bytes[9], msa_bytes[10]} == 16'd0);
      check("case4 MSA hsync",  {msa_bytes[11],msa_bytes[12]} == 16'd96);
      check("case4 MSA vsync",  {msa_bytes[13],msa_bytes[14]} == 16'd2);
      check("case4 MSA hwidth", {msa_bytes[15],msa_bytes[16]} == 16'(HAct));
      check("case4 MSA vheight",{msa_bytes[17],msa_bytes[18]} == 16'(VAct));
      check("case4 MSA nvid",   {msa_bytes[19],msa_bytes[20],msa_bytes[21]} == 24'd0);
      check("case4 MSA misc0",  msa_bytes[22] == 8'h20);
      check("case4 MSA misc1",  msa_bytes[23] == 8'h00);
      check("case4 MSA pulse seen", msa_seen >= 1);
      // BE/BS/VB-ID framing: over >=2 frames expect >=2*VAct of each.
      check("case4 BE framing", be_seen >= 2*VAct);
      check("case4 BS framing", bs_seen >= 2*VAct);
      check("case4 VB-ID framing", vbid_seen >= 2*VAct);

      // timing census over one frame
      begin
        int hs_cnt=0, vs_cnt=0, de_cnt=0;
        @(posedge clk);
        for (int i = 0; i < HTotal*VTotal; i++) begin
          @(posedge clk); #1;
          if (dp_hs) hs_cnt++; if (dp_vs) vs_cnt++; if (dp_de) de_cnt++;
        end
        check("case4 de count", de_cnt == NPIX);
        check("case4 hs count", hs_cnt == 96*VTotal);
        check("case4 vs count", vs_cnt == 2*HTotal);
      end
      check("case4 AR issued", dp_ar_count >= 8);
      check("case4 AR base", dp_ar_addr_seen[0][31:12] == SIMPLE_FB[31:12]);

      // ---- VSync-latched flip to a 32bpp BGRX framebuffer ----
      scanout_i = '{enabled: 1'b1, res_id: 32'h1, base_addr: 64'(B32_BASE),
                    stride: 32'(256), width: 16'(HAct), height: 16'(VAct),
                    rect_x: 16'h0, rect_y: 16'h0,
                    format: g6lc_apu_vg_pkg::APU_VG_FMT_B8G8R8X8_UNORM,
                    flush_seq: 16'h0};
      @(negedge clk); scanout_flush_i = 1'b1;
      @(negedge clk); scanout_flush_i = 1'b0;
      // display_event_o must pulse exactly once on the next vsync.
      begin
        int ev_seen = 0;
        @(posedge clk);
        for (int i = 0; i < HTotal*VTotal*2; i++) begin
          @(posedge clk); #1;
          if (dp_event) ev_seen++;
        end
        check("case4 display_event on flush", ev_seen == 1);
      end
      // wait for the next frame boundary then one full 32bpp frame
      g = 0;
      while (msa_seen < 3 && g < HTotal*VTotal*4) begin @(posedge clk); g++; end
      check("case4 32bpp frame seen", msa_seen >= 3);
      // wait until line0 of the 32bpp frame is collected (px_cnt reset at the
      // frame's MSA-SE; poll for HAct pixels = HAct*3 bytes plus margin).
      g = 0;
      while ((px_cnt[0]+px_cnt[1]+px_cnt[2]+px_cnt[3] < HAct*3 + 32) &&
             g < HTotal*VTotal) begin @(posedge clk); g++; end
      check_frame_pixels(1, 1);   // line0 only, 32bpp BGRX->RGB565
      // 32bpp mode raises ar_len to 255
      begin
        int n255 = 0;
        for (int i = 0; i < dp_ar_count && i < AR_MAX; i++)
          if (dp_ar_len_seen[i] == 8'd255 &&
              dp_ar_addr_seen[i][31:12] == B32_BASE[31:12]) n255++;
        check("case4 32bpp AR len=255 @ B32", n255 >= 4);
      end
      // restore simplefb for cleanliness
      scanout_i = '{enabled: 1'b0, res_id: 32'h0, base_addr: 64'h0,
                    stride: 32'h0, width: 16'h0, height: 16'h0,
                    rect_x: 16'h0, rect_y: 16'h0, format: 8'h0,
                    flush_seq: 16'h0};
    end

    // ---- CASE 5 ----
    check("case5 DpEn=0 ar_valid quiet", off_ar_v === 1'b0 && off_r_rdy === 1'b0);
    check("case5 DpEn=0 aux quiet", off_aux_txv === 1'b0);
    check("case5 DpEn=0 link quiet",
          off_linkup===1'b0 && off_hpdconn===1'b0 && off_hpdirq===1'b0 &&
          off_msasent===1'b0 && off_hs===1'b0 && off_vs===1'b0 && off_de===1'b0 &&
          off_event===1'b0 && (off_sym === '0));

    if (errors != 0)
      $fatal(1, "tb_g6lc_dp_tx errors=%0d checks=%0d", errors, checks);
    $display("PASS tb_g6lc_dp_tx cases=5 checks=%0d errors=0", checks);
    $finish;
  end
endmodule
