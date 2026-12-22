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
    typedef enum logic [2:0] {
      Q_IDLE, Q_MSA, Q_BLANK, Q_BE
    } seq_state_e;

    seq_state_e seq_q;
    logic [5:0] seq_idx_q;
    logic       seq_valid, seq_k;
    logic [7:0] seq_dat;
    logic       vs_p, de_p;
    logic       vs_rise, de_rise, de_fall;
    logic       msa_pulse_q;

    assign vs_rise  = vs_i && !vs_p;
    assign de_rise  = de_i && !de_p;
    assign de_fall  = !de_i && de_p;

    // MSA packet: 192-bit vector, MSB = first byte on the wire.
    logic [191:0] msa_pkt;
    assign msa_pkt = {msa_i.mvid[23:16], msa_i.mvid[15:8], msa_i.mvid[7:0],
                      msa_i.htotal[15:8], msa_i.htotal[7:0],
                      msa_i.vtotal[15:8], msa_i.vtotal[7:0],
                      msa_i.hstart[15:8], msa_i.hstart[7:0],
                      msa_i.vstart[15:8], msa_i.vstart[7:0],
                      msa_i.hsync_width[15:8], msa_i.hsync_width[7:0],
                      msa_i.vsync_width[15:8], msa_i.vsync_width[7:0],
                      msa_i.hwidth[15:8],  msa_i.hwidth[7:0],
                      msa_i.vheight[15:8], msa_i.vheight[7:0],
                      msa_i.nvid[23:16], msa_i.nvid[15:8], msa_i.nvid[7:0],
                      msa_i.misc0, msa_i.misc1};

    // BLANK burst secondary bytes (Mvid[7:0], Maud[7:0] placeholder).
    logic [7:0] blank_b1, blank_b2;
    assign blank_b1 = msa_i.mvid[7:0];
    assign blank_b2 = 8'h00;

    // Current sequencer symbol (combinational).
    always_comb begin
      seq_valid = 1'b0; seq_k = 1'b0; seq_dat = 8'h00;
      case (seq_q)
        Q_MSA: begin
          seq_valid = 1'b1;
          if (seq_idx_q < 6'd2) begin
            seq_k = 1'b1; seq_dat = DP_K_SS;      // SS, SS
          end else if (seq_idx_q == 6'd26) begin
            seq_k = 1'b1; seq_dat = DP_K_SE;      // SE
          end else begin
            // data byte index d = idx-2 (0..23); byte d = pkt[(23-d)*8 +:8]
            seq_dat = msa_pkt[(25 - seq_idx_q) * 8 +: 8];
          end
        end
        Q_BLANK: begin
          seq_valid = 1'b1;
          case (seq_idx_q[1:0])
            2'd0: begin seq_k = 1'b1; seq_dat = DP_K_BS; end   // BS
            2'd1: begin seq_dat = 8'h00; end                  // VB-ID
            2'd2: begin seq_dat = blank_b1; end               // Mvid[7:0]
            default: begin seq_dat = blank_b2; end            // Maud[7:0]
          endcase
        end
        Q_BE: begin
          seq_valid = 1'b1;
          seq_k = 1'b1; seq_dat = DP_K_BE;                    // BE
        end
        default: ;
      endcase
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        seq_q       <= Q_IDLE;
        seq_idx_q   <= '0;
        vs_p        <= 1'b0; de_p <= 1'b0;
        msa_pulse_q <= 1'b0;
      end else begin
        vs_p <= vs_i; de_p <= de_i;
        msa_pulse_q <= 1'b0;
        if (lt_mode_i != DP_LT_ACTIVE) begin
          seq_q     <= Q_IDLE;
          seq_idx_q <= '0;
        end else begin
          case (seq_q)
            Q_IDLE: begin
              seq_idx_q <= '0;
              if (vs_rise)      seq_q <= Q_MSA;
              else if (de_fall) seq_q <= Q_BLANK;
              else if (de_rise) seq_q <= Q_BE;
            end
            Q_MSA: begin
              if (seq_idx_q == 6'd26) begin
                seq_q <= Q_IDLE; seq_idx_q <= '0; msa_pulse_q <= 1'b1;
              end else seq_idx_q <= seq_idx_q + 6'd1;
            end
            Q_BLANK: begin
              if (seq_idx_q == 6'd3) begin seq_q <= Q_IDLE; seq_idx_q <= '0; end
              else                   seq_idx_q <= seq_idx_q + 6'd1;
            end
            Q_BE: begin
              seq_q <= Q_IDLE; seq_idx_q <= '0;
            end
            default: seq_q <= Q_IDLE;
          endcase
        end
      end
    end

    // ---------------------------------------------------------------
    // Pixel byte queue (16 deep) + lane-phase striping.
    // ---------------------------------------------------------------
    localparam int unsigned PFIFO_D  = 16;
    // Bit width needed to index the NumLanes-entry prd tap array.
    localparam int unsigned PRD_IDX_W = (NumLanes > 1) ? $clog2(NumLanes) : 1;
    logic [7:0] pfifo [0:PFIFO_D-1];
    logic [3:0] wr_ptr_q, rd_ptr_q;
    logic [4:0] cnt_q;
    logic [3:0] lane_ph_q;

    // de extension: hold pixel emission DE_TAIL cycles past the de_i falling
    // edge so the FIFO's last line/frame tail drains while the receiver's
    // delayed de window still captures it; nothing stale leaks into the next
    // frame.  The bench derives the identical window from dp_de.
    localparam int unsigned DE_TAIL = 16;
    logic [4:0] de_tail_q;
    wire de_ext = de_i || (de_tail_q != 5'd0);

    // lanes_act = min(active_lanes_i, NumLanes); emit_n = min(cnt, lanes_act)
    logic [3:0] lanes_act;
    logic [3:0] emit_n;
    assign lanes_act = (active_lanes_i[2:0] > NumLanes[2:0]) ?
                       NumLanes[2:0] : {1'b0, active_lanes_i[2:0]};
    assign emit_n = (cnt_q < {1'b0, lanes_act}) ? cnt_q[3:0] : lanes_act;

    wire push_px = (lt_mode_i == DP_LT_ACTIVE) && de_i &&
                   (cnt_q <= (PFIFO_D - 3));
    // Emit drains the pixel FIFO for the whole de_ext window (active video
    // plus the post-de tail), so the last pixel of every line/frame is emitted
    // while the receiver still samples it as video.
    wire emit_px = (lt_mode_i == DP_LT_ACTIVE) && !seq_valid && de_ext;

    // pfifo read taps: next NumLanes bytes from rd_ptr (circular, mod16).
    logic [7:0] prd [0:NumLanes-1];
    for (genvar gj = 0; gj < NumLanes; gj++) begin : gen_prd
      assign prd[gj] = pfifo[(rd_ptr_q + gj) & 4'hF];
    end

    // Per-lane symbol source (combinational), then registered chains.
    logic        src_k  [0:NumLanes-1];
    logic [7:0]  src_b  [0:NumLanes-1];
    logic        scr_k  [0:NumLanes-1];
    logic [7:0]  scr_b  [0:NumLanes-1];
    logic [9:0]  enc_sym[0:NumLanes-1];
    // Observability taps delayed to match the 8b10b register so that
    // lane_k_o/lane_byte_o describe the same source symbol as lane_sym_o.
    logic        scr_k_q[0:NumLanes-1];
    logic [7:0]  scr_b_q[0:NumLanes-1];
    logic [NumLanes-1:0] enc_rd, enc_kerr;
    logic [3:0]  tps2_idx_q;

    // Scramble enable: on for IDLE and ACTIVE, off for TPS1/TPS2.
    wire scramble_en = (lt_mode_i == DP_LT_ACTIVE) || (lt_mode_i == DP_LT_IDLE);

    // lane_ph advance: (lane_ph + emit_n) mod lanes_act (one subtract).
    logic [3:0] ph_sum, lane_next;
    assign ph_sum    = lane_ph_q + emit_n;
    assign lane_next = (ph_sum >= lanes_act) ? (ph_sum - lanes_act) : ph_sum;

    // next cnt: push adds 3, emit removes emit_n (only while emitting).
    logic [4:0] cnt_next;
    assign cnt_next = cnt_q + (push_px ? 5'd3 : 5'd0) -
                      (emit_px ? {1'b0, emit_n} : 5'd0);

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
        if (lt_mode_i == DP_LT_TPS1) begin
          src_b[gj] = DP_D10_2;
        end else if (lt_mode_i == DP_LT_TPS2) begin
          case (tps2_idx_q)
            4'd0, 4'd2: begin src_k[gj]=1'b1; src_b[gj]=DP_K_BS;   end
            4'd1, 4'd3: begin src_b[gj]=DP_D11_6;                  end
            default:    begin src_b[gj]=DP_D10_2;                  end
          endcase
        end else if (lt_mode_i == DP_LT_ACTIVE) begin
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
        // IDLE: src stays 0x00 data (scrambled below)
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

    // Registered lane outputs (the encode chain is already registered).
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        for (int l = 0; l < NumLanes; l++) begin
          scr_k_q[l]    <= 1'b0;
          scr_b_q[l]    <= 8'h00;
          lane_sym_o[l] <= '0;
          lane_k_o[l]   <= 1'b0;
          lane_byte_o[l]<= 8'h00;
        end
        wr_ptr_q   <= '0; rd_ptr_q <= '0; cnt_q <= '0; lane_ph_q <= '0;
        tps2_idx_q <= '0; de_tail_q <= '0;
      end else begin
        for (int l = 0; l < NumLanes; l++) begin
          scr_k_q[l]    <= scr_k[l];
          scr_b_q[l]    <= scr_b[l];
          lane_sym_o[l] <= enc_sym[l];
          lane_k_o[l]   <= scr_k_q[l];
          lane_byte_o[l]<= scr_b_q[l];
        end
        // TPS2 pattern index free-runs mod-10 in TPS2, held at 0 elsewhere.
        if (lt_mode_i == DP_LT_TPS2)
          tps2_idx_q <= (tps2_idx_q == 4'd9) ? 4'd0 : tps2_idx_q + 4'd1;
        else
          tps2_idx_q <= '0;

        // Pixel queue push (r,g,b order) and emit (pop emit_n).
        if (push_px) begin
          pfifo[wr_ptr_q]                 <= r_i;
          pfifo[(wr_ptr_q + 4'd1) & 4'hF] <= g_i;
          pfifo[(wr_ptr_q + 4'd2) & 4'hF] <= b_i;
          wr_ptr_q <= wr_ptr_q + 4'd3;
        end
        if (emit_px && (emit_n != 4'd0)) begin
          rd_ptr_q  <= rd_ptr_q + emit_n;
          lane_ph_q <= lane_next;
        end
        cnt_q <= cnt_next;
        // de tail: reload while de_i is high, count down after it falls.
        if (de_i)            de_tail_q <= 5'(DE_TAIL);
        else if (de_tail_q != 5'd0) de_tail_q <= de_tail_q - 5'd1;
      end
    end

    // Sink the per-lane encoder observability not used at this level, plus
    // the hs_i timing input (framing keys off de_i/vs_i only).
    logic unused;
    assign unused = |enc_rd | |enc_kerr | hs_i;

  end
endmodule
