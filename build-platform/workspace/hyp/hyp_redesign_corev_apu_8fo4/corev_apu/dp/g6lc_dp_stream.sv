// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// VESA DisplayPort 1.2/1.4 SST main-link framer and per-lane encode chain.
// lt_mode_i selects the emitted symbol stream:
//   IDLE    - scrambled 0x00 fill.
//   TPS1    - D10.2 (8'h4A) on every lane, unscrambled.
//   TPS2    - repeating 10-symbol {BS, D11.6, BS, D11.6, D10.2 x6}, unscrambled.
//   ACTIVE  - full SST framing: on vs_i rising edge a 27-symbol MSA packet
//             (SS, SS, Mvid, Htotal..Vheight, Nvid, MISC0, MISC1, SE) is sent
//             uniformly on all lanes; on each de_i rising edge BE (K27.7)
//             precedes the active pixels; on each de_i falling edge the
//             BS/VB-ID/Mvid[7:0]/Maud[7:0] header burst is sent; RGB888
//             pixels are striped across active_lanes_i lanes (byte n -> lane
//             n mod lanes) through a 16-byte queue with FS fill on lanes
//             that have no byte due. NumLanes is 1, 2, 4 or 8; the 1
//             pixel/clk RGB888 rate needs active_lanes_i >= 3 (fewer lanes
//             need a pix_valid throttle, documented not implemented).
//
// Every lane runs g6lc_dp_scrambler -> g6lc_dp_8b10b. lane_sym_o is the
// registered 10-bit symbol {j,h,g,f,i,e,d,c,b,a} (bit0=a first);
// lane_k_o/lane_byte_o expose the post-scramble K-flag/byte entering the
// encoder. DpEn=0 ties outputs off.

module g6lc_dp_stream
  import g6lc_dp_pkg::*;
#(
    parameter bit          DpEn     = 1'b0,
    parameter int unsigned NumLanes = 2
) (
    input  logic             clk_i,
    input  logic             rst_ni,
    input  dp_lt_mode_e      lt_mode_i,
    input  logic [2:0]       active_lanes_i,
    input  dp_msa_t          msa_i,
    input  logic             hs_i,
    input  logic             vs_i,
    input  logic             de_i,
    input  logic [7:0]       r_i,
    input  logic [7:0]       g_i,
    input  logic [7:0]       b_i,
    output logic [NumLanes-1:0][9:0] lane_sym_o,
    output logic [NumLanes-1:0]      lane_k_o,
    output logic [NumLanes-1:0][7:0] lane_byte_o,
    output logic             msa_sent_o
);

  if (!DpEn) begin : gen_off
    assign lane_sym_o  = '0;
    assign lane_k_o    = '0;
    assign lane_byte_o = '0;
    assign msa_sent_o  = 1'b0;
    logic unused;
    assign unused = clk_i | rst_ni | |lt_mode_i | (|active_lanes_i) | |msa_i |
                    hs_i | vs_i | de_i | (|r_i) | (|g_i) | (|b_i);
  end else begin : gen_on

    // ---------------------------------------------------------------
    // Control-symbol sequencer: uniform symbols broadcast on all lanes.
    // ---------------------------------------------------------------
    // S-RL (H-PT2): One-hot sequencer shift registers (msa_oh_q[26:0],
    // blk_oh_q[3:0], be_v_q) — eliminates 6-bit seq_idx_q's 60-load fanout
    // and 27-way binary decoder (21.57 -> <= 6.50 FO4, 0 latency delta).
    // ---------------------------------------------------------------
    logic [26:0] msa_oh_q;
    logic [3:0]  blk_oh_q;
    logic        be_v_q, seq_active_q;
    logic        seq_valid, seq_k;
    logic [7:0]  seq_dat;
    logic        vs_p, de_p;
    logic        vs_rise, de_rise, de_fall;
    logic        msa_pulse_q;

    assign vs_rise = vs_i & ~vs_p;
    assign de_rise = de_i & ~de_p;
    assign de_fall = ~de_i & de_p;

    logic [7:0] blank_b1;
    assign blank_b1  = msa_i.mvid[7:0];
    assign seq_valid = seq_active_q;
    assign seq_k     = msa_oh_q[0] | msa_oh_q[1] | msa_oh_q[26] | blk_oh_q[0] | be_v_q;

    wire [7:0] seq_g0 = ({8{msa_oh_q[0] | msa_oh_q[1]}} & DP_K_SS)         |
                        ({8{msa_oh_q[2]}}               & msa_i.mvid[23:16])|
                        ({8{msa_oh_q[3]}}               & msa_i.mvid[15:8]) |
                        ({8{msa_oh_q[4] | blk_oh_q[2]}} & blank_b1);
    wire [7:0] seq_g1 = ({8{msa_oh_q[5]}}               & msa_i.htotal[15:8])|
                        ({8{msa_oh_q[6]}}               & msa_i.htotal[7:0]) |
                        ({8{msa_oh_q[7]}}               & msa_i.vtotal[15:8])|
                        ({8{msa_oh_q[8]}}               & msa_i.vtotal[7:0]);
    wire [7:0] seq_g2 = ({8{msa_oh_q[9]}}               & msa_i.hstart[15:8])|
                        ({8{msa_oh_q[10]}}              & msa_i.hstart[7:0]) |
                        ({8{msa_oh_q[11]}}              & msa_i.vstart[15:8])|
                        ({8{msa_oh_q[12]}}              & msa_i.vstart[7:0]);
    wire [7:0] seq_g3 = ({8{msa_oh_q[13]}}              & msa_i.hsync_width[15:8])|
                        ({8{msa_oh_q[14]}}              & msa_i.hsync_width[7:0]) |
                        ({8{msa_oh_q[15]}}              & msa_i.vsync_width[15:8])|
                        ({8{msa_oh_q[16]}}              & msa_i.vsync_width[7:0]);
    wire [7:0] seq_g4 = ({8{msa_oh_q[17]}}              & msa_i.hwidth[15:8]) |
                        ({8{msa_oh_q[18]}}              & msa_i.hwidth[7:0])  |
                        ({8{msa_oh_q[19]}}              & msa_i.vheight[15:8])|
                        ({8{msa_oh_q[20]}}              & msa_i.vheight[7:0]);
    wire [7:0] seq_g5 = ({8{msa_oh_q[21]}}              & msa_i.nvid[23:16]) |
                        ({8{msa_oh_q[22]}}              & msa_i.nvid[15:8])  |
                        ({8{msa_oh_q[23]}}              & msa_i.nvid[7:0])   |
                        ({8{msa_oh_q[24]}}              & msa_i.misc0);
    wire [7:0] seq_g6 = ({8{msa_oh_q[25]}}              & msa_i.misc1)       |
                        ({8{msa_oh_q[26]}}              & DP_K_SE)           |
                        ({8{blk_oh_q[0]}}               & DP_K_BS)           |
                        ({8{be_v_q}}                    & DP_K_BE);
    assign seq_dat = ((seq_g0 | seq_g1) | (seq_g2 | seq_g3)) |
                     ((seq_g4 | seq_g5) | seq_g6);

    // A146: split msa_oh_q[26:1] out of the multi-arm start case (bits 26:1 only
    // shift or clear, never load!) so lt_mode_i != DP_LT_ACTIVE never broadcasts
    // across 27+4+2 = 33 bits in one bundle!
    wire mode_act_w  = (lt_mode_i == DP_LT_ACTIVE);
    wire mode_tps1_w = (lt_mode_i == DP_LT_TPS1);
    wire mode_tps2_w = (lt_mode_i == DP_LT_TPS2);
    wire seq_end_w   = msa_oh_q[26] | blk_oh_q[3] | be_v_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        vs_p        <= 1'b0;
        de_p        <= 1'b0;
        msa_pulse_q <= 1'b0;
      end else begin
        vs_p        <= vs_i;
        de_p        <= de_i;
        msa_pulse_q <= mode_act_w & msa_oh_q[26];
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        msa_oh_q[0]  <= 1'b0;
        blk_oh_q     <= '0;
        be_v_q       <= 1'b0;
        seq_active_q <= 1'b0;
      end else if (!mode_act_w) begin
        msa_oh_q[0]  <= 1'b0;
        blk_oh_q     <= '0;
        be_v_q       <= 1'b0;
        seq_active_q <= 1'b0;
      end else if (!seq_active_q) begin
        if (vs_rise) begin
          msa_oh_q[0]  <= 1'b1;
          seq_active_q <= 1'b1;
        end else if (de_fall) begin
          blk_oh_q     <= 4'd1;
          seq_active_q <= 1'b1;
        end else if (de_rise) begin
          be_v_q       <= 1'b1;
          seq_active_q <= 1'b1;
        end
      end else begin
        msa_oh_q[0] <= 1'b0;
        blk_oh_q    <= {blk_oh_q[2:0], 1'b0};
        be_v_q      <= 1'b0;
        if (seq_end_w) seq_active_q <= 1'b0;
      end
    end
    for (genvar gm = 1; gm <= 26; gm++) begin : g_msa_ring
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni)     msa_oh_q[gm] <= 1'b0;
        else if (!mode_act_w) msa_oh_q[gm] <= 1'b0;
        else             msa_oh_q[gm] <= seq_active_q & msa_oh_q[gm - 1];
      end
    end

    // ---------------------------------------------------------------
    // Pixel byte queue (16 deep, S-RL row-local genvar + S-SI SelectIncrement).
    // ---------------------------------------------------------------
    localparam int unsigned PFIFO_D   = 16;
    localparam int unsigned PRD_IDX_W = (NumLanes > 1) ? $clog2(NumLanes) : 1;
    logic [7:0]  pfifo [0:PFIFO_D-1];
    logic [15:0] wr_oh_q;
    logic [15:0] rd_oh_q;
    logic [4:0]  cnt_q;
    logic [3:0]  lane_ph_q;

    localparam int unsigned DE_TAIL = 16;
    logic [4:0] de_tail_q;
    wire de_ext = de_i | (|de_tail_q);

    logic [3:0] lanes_act_q;
    logic [3:0] lanes_act;
    logic [3:0] emit_n;
    assign lanes_act = lanes_act_q;
    assign emit_n    = (cnt_q < {1'b0, lanes_act_q}) ? cnt_q[3:0] : lanes_act_q;

    wire push_px = mode_act_w & de_i & ~(cnt_q[4] | (&cnt_q[3:1]));
    wire emit_px = mode_act_w & ~seq_valid & de_ext;

    // A104 one-hot masked-OR FIFO read: when rd_oh_q[k]==1, lane gj reads pfifo[(k + gj) & 15]!
    logic [7:0] prd [0:NumLanes-1];
    for (genvar gj = 0; gj < NumLanes; gj++) begin : gen_prd
      wire [7:0] rg0 = ({8{rd_oh_q[0]}}  & pfifo[(0  + gj) & 15]) |
                       ({8{rd_oh_q[1]}}  & pfifo[(1  + gj) & 15]) |
                       ({8{rd_oh_q[2]}}  & pfifo[(2  + gj) & 15]) |
                       ({8{rd_oh_q[3]}}  & pfifo[(3  + gj) & 15]);
      wire [7:0] rg1 = ({8{rd_oh_q[4]}}  & pfifo[(4  + gj) & 15]) |
                       ({8{rd_oh_q[5]}}  & pfifo[(5  + gj) & 15]) |
                       ({8{rd_oh_q[6]}}  & pfifo[(6  + gj) & 15]) |
                       ({8{rd_oh_q[7]}}  & pfifo[(7  + gj) & 15]);
      wire [7:0] rg2 = ({8{rd_oh_q[8]}}  & pfifo[(8  + gj) & 15]) |
                       ({8{rd_oh_q[9]}}  & pfifo[(9  + gj) & 15]) |
                       ({8{rd_oh_q[10]}} & pfifo[(10 + gj) & 15]) |
                       ({8{rd_oh_q[11]}} & pfifo[(11 + gj) & 15]);
      wire [7:0] rg3 = ({8{rd_oh_q[12]}} & pfifo[(12 + gj) & 15]) |
                       ({8{rd_oh_q[13]}} & pfifo[(13 + gj) & 15]) |
                       ({8{rd_oh_q[14]}} & pfifo[(14 + gj) & 15]) |
                       ({8{rd_oh_q[15]}} & pfifo[(15 + gj) & 15]);
      assign prd[gj] = (rg0 | rg1) | (rg2 | rg3);
    end

    logic        src_k   [0:NumLanes-1];
    logic [7:0]  src_b   [0:NumLanes-1];
    logic        scr_k   [0:NumLanes-1];
    logic [7:0]  scr_b   [0:NumLanes-1];
    logic        scr_k_q [0:NumLanes-1];
    logic [7:0]  scr_b_q [0:NumLanes-1];
    logic [9:0]  enc_sym [0:NumLanes-1];
    logic [NumLanes-1:0] enc_rd, enc_kerr;
    // S-RL: 10-bit one-hot TPS2 pattern ring (eliminates 4-bit ==9 + +1 cone).
    logic [9:0] tps2_oh_q;

    wire scramble_en = (lt_mode_i == DP_LT_ACTIVE) | (lt_mode_i == DP_LT_IDLE);

    // SelectIncrement (A88/A91): precompute all constant-offset candidates off
    // lane_ph_q and cnt_q directly at Q, then select with emit_n (<= 7.0 FO4!).
    logic [3:0] ph_cand [0:4];
    for (genvar gk = 0; gk <= 4; gk++) begin : g_ph_cand
      wire [4:0] s = {1'b0, lane_ph_q} + 5'(gk);
      wire [4:0] w = s - {1'b0, lanes_act_q};
      assign ph_cand[gk] = w[4] ? s[3:0] : w[3:0];
    end
    logic [3:0] lane_next;
    always_comb begin
      unique case (emit_n[2:0])
        3'd0:    lane_next = ph_cand[0];
        3'd1:    lane_next = ph_cand[1];
        3'd2:    lane_next = ph_cand[2];
        3'd3:    lane_next = ph_cand[3];
        default: lane_next = ph_cand[4];
      endcase
    end

    wire [4:0] cnt_p3 = cnt_q + 5'd3;
    wire [4:0] cnt_p2 = cnt_q + 5'd2;
    wire [4:0] cnt_p1 = cnt_q + 5'd1;
    wire [4:0] cnt_m1 = cnt_q - 5'd1;
    wire [4:0] cnt_m2 = cnt_q - 5'd2;
    wire [4:0] cnt_m3 = cnt_q - 5'd3;
    wire [4:0] cnt_m4 = cnt_q - 5'd4;
    logic [4:0] cnt_only_emit, cnt_push_emit, cnt_next;
    always_comb begin
      unique case (emit_n[2:0])
        3'd0:    begin cnt_only_emit = cnt_q;  cnt_push_emit = cnt_p3; end
        3'd1:    begin cnt_only_emit = cnt_m1; cnt_push_emit = cnt_p2; end
        3'd2:    begin cnt_only_emit = cnt_m2; cnt_push_emit = cnt_p1; end
        3'd3:    begin cnt_only_emit = cnt_m3; cnt_push_emit = cnt_q;  end
        default: begin cnt_only_emit = cnt_m4; cnt_push_emit = cnt_m1; end
      endcase
      unique case ({push_px, emit_px})
        2'b10:   cnt_next = cnt_p3;
        2'b01:   cnt_next = cnt_only_emit;
        2'b11:   cnt_next = cnt_push_emit;
        default: cnt_next = cnt_q;
      endcase
    end
    logic [15:0] rd_oh_next;
    always_comb begin
      unique case (emit_n[2:0])
        3'd0:    rd_oh_next = rd_oh_q;
        3'd1:    rd_oh_next = {rd_oh_q[14:0], rd_oh_q[15]};
        3'd2:    rd_oh_next = {rd_oh_q[13:0], rd_oh_q[15:14]};
        3'd3:    rd_oh_next = {rd_oh_q[12:0], rd_oh_q[15:13]};
        default: rd_oh_next = {rd_oh_q[11:0], rd_oh_q[15:12]};
      endcase
    end

    assign msa_sent_o = msa_pulse_q;

    for (genvar gj = 0; gj < NumLanes; gj++) begin : gen_lane
      // j = this lane's emit-index within the group (mod lanes_act);
      // forced 0 for inactive lanes so the prd index stays in bounds.
      wire [3:0] j_lane = 4'((gj >= lanes_act) ? 0 :
                              ((gj >= lane_ph_q) ? (gj - lane_ph_q) :
                                                    (gj + lanes_act - lane_ph_q)));
      wire       has_px = emit_px && (j_lane < emit_n);
      wire [7:0] px_byte = prd[j_lane[PRD_IDX_W-1:0]];

      always_comb begin
        // ---- default: mode pattern / fill -------------------------
        src_k[gj] = 1'b0;
        src_b[gj] = 8'h00;
        if (mode_tps1_w) begin
          src_b[gj] = DP_D10_2;
        end else if (mode_tps2_w) begin
          if (tps2_oh_q[0] | tps2_oh_q[2]) begin
            src_k[gj] = 1'b1; src_b[gj] = DP_K_BS;
          end else if (tps2_oh_q[1] | tps2_oh_q[3]) begin
            src_b[gj] = DP_D11_6;
          end else begin
            src_b[gj] = DP_D10_2;
          end
        end else if (mode_act_w) begin
          if (seq_valid) begin
            src_k[gj] = seq_k; src_b[gj] = seq_dat;
          end else if (emit_px) begin
            if (gj < lanes_act) begin
              if (has_px) begin src_b[gj] = px_byte; end
              else        begin src_k[gj] = 1'b1; src_b[gj] = DP_K_FS; end
            end else begin
              src_b[gj] = 8'h00;   // inactive lane: plain fill
            end
          end else begin
            src_b[gj] = 8'h00;     // hblank/vblank fill (FIFO empty)
          end
        end
      end

      // ---- per-lane scrambler -> 8b10b ---------------------------
      g6lc_dp_scrambler #(.DpEn(1'b1)) i_scr (
        .clk_i(clk_i), .rst_ni(rst_ni), .en_i(1'b1),
        .scramble_en_i(scramble_en), .kin_i(src_k[gj]), .data_i(src_b[gj]),
        .kin_o(scr_k[gj]), .data_o(scr_b[gj])
      );
      g6lc_dp_8b10b #(.DpEn(1'b1)) i_enc (
        .clk_i(clk_i), .rst_ni(rst_ni), .en_i(1'b1),
        .kin_i(scr_k[gj]), .data_i(scr_b[gj]), .disp_rst_i(1'b0),
        .sym_o(enc_sym[gj]), .rd_o(enc_rd[gj]), .kerr_o(enc_kerr[gj])
      );
    end

    // S-RL (A135) + A104 one-hot masked-OR row-local pfifo entries (<= 7.5 FO4!).
    for (genvar ge = 0; ge < PFIFO_D; ge++) begin : g_pfifo
      localparam int unsigned IDX_G = (ge + 15) & 15;
      localparam int unsigned IDX_B = (ge + 14) & 15;
      wire       hit_e = wr_oh_q[ge] | wr_oh_q[IDX_G] | wr_oh_q[IDX_B];
      wire [7:0] wd_e  = ({8{wr_oh_q[ge]}}    & r_i) |
                         ({8{wr_oh_q[IDX_G]}} & g_i) |
                         ({8{wr_oh_q[IDX_B]}} & b_i);
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni)              pfifo[ge] <= 8'h00;
        else if (push_px & hit_e) pfifo[ge] <= wd_e;
      end
    end

    for (genvar gl = 0; gl < NumLanes; gl++) begin : g_lane_reg
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          scr_k_q[gl]     <= 1'b0;
          scr_b_q[gl]     <= 8'h00;
          lane_sym_o[gl]  <= '0;
          lane_k_o[gl]    <= 1'b0;
          lane_byte_o[gl] <= 8'h00;
        end else begin
          scr_k_q[gl]     <= scr_k[gl];
          scr_b_q[gl]     <= scr_b[gl];
          lane_sym_o[gl]  <= enc_sym[gl];
          lane_k_o[gl]    <= scr_k_q[gl];
          lane_byte_o[gl] <= scr_b_q[gl];
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) lanes_act_q <= NumLanes[3:0];
      else lanes_act_q <= ({1'b0, active_lanes_i[2:0]} > NumLanes[3:0])
                          ? NumLanes[3:0] : {1'b0, active_lanes_i[2:0]};
    end
    for (genvar gt = 0; gt < 10; gt++) begin : g_tps2_ring
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni)          tps2_oh_q[gt] <= (gt == 0);
        else if (mode_tps2_w) tps2_oh_q[gt] <= tps2_oh_q[(gt + 9) % 10];
        else                  tps2_oh_q[gt] <= (gt == 0);
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni)         de_tail_q <= '0;
      else if (de_i)       de_tail_q <= 5'(DE_TAIL);
      else if (|de_tail_q) de_tail_q <= de_tail_q - 5'd1;
    end

    wire emit_adv_w = emit_px & (|emit_n);
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        wr_oh_q   <= 16'h0001;
        rd_oh_q   <= 16'h0001;
        cnt_q     <= '0;
        lane_ph_q <= '0;
      end else begin
        if (push_px)    wr_oh_q <= {wr_oh_q[12:0], wr_oh_q[15:13]};
        if (emit_adv_w) begin
          rd_oh_q   <= rd_oh_next;
          lane_ph_q <= lane_next;
        end
        cnt_q <= cnt_next;
      end
    end

    // Sink the per-lane encoder observability not used at this level, plus
    // the hs_i timing input (framing keys off de_i/vs_i only).
    logic unused;
    assign unused = |enc_rd | |enc_kerr | hs_i;

  end
endmodule
