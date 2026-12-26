// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// VESA DisplayPort 1.2/1.4 link-training master for SST. On HPD connect
// (or retrain_i) it walks the DPCD sequence over the AUX command seam:
// read MAX_LINK_RATE / MAX_LANE_COUNT, clamp to the local MaxRate /
// MaxLanes, write LINK_BW_SET and LANE_COUNT_SET (enhanced framing),
// drive TPS1 then TPS2 clock-recovery / equalization, and finally drop
// scrambler/idle fill for ACTIVE video. Polls the per-lane status
// registers for CR_DONE, then CR_DONE&EQ_DONE&SYMBOL_LOCKED plus
// INTERLANE_ALIGN_DONE. link_up_o drops and the machine returns to IDLE
// if hpd_connected_i falls. DpEn=0 ties outputs off.

module g6lc_dp_link_train
  import g6lc_dp_pkg::*;
#(
    parameter bit          DpEn            = 1'b0,
    parameter int unsigned MaxLanes        = 2,
    parameter logic [7:0]  MaxRate         = DP_RATE_HBR,
    parameter int unsigned TrainWaitCycles = 16
) (
    input  logic            clk_i,
    input  logic            rst_ni,
    input  logic            hpd_connected_i,
    input  logic            retrain_i,
    // AUX master command/response seam (to g6lc_dp_aux)
    output logic            aux_cmd_valid_o,
    input  logic            aux_cmd_ready_i,
    output logic            aux_cmd_write_o,
    output logic [19:0]     aux_cmd_addr_o,
    output logic [7:0]      aux_cmd_wdata_o,
    input  logic            aux_rsp_valid_i,
    input  logic            aux_rsp_ok_i,
    input  logic [7:0]      aux_rsp_rdata_i,
    // Status
    output dp_lt_mode_e     lt_mode_o,
    output logic [2:0]      active_lanes_o,
    output logic [7:0]      active_rate_o,
    output logic            link_up_o,
    output logic            train_fail_o
);

  if (!DpEn) begin : gen_off
    assign aux_cmd_valid_o = 1'b0;
    assign aux_cmd_write_o = 1'b0;
    assign aux_cmd_addr_o  = '0;
    assign aux_cmd_wdata_o = '0;
    assign lt_mode_o       = DP_LT_IDLE;
    assign active_lanes_o  = '0;
    assign active_rate_o   = '0;
    assign link_up_o       = 1'b0;
    assign train_fail_o    = 1'b0;
    logic unused;
    assign unused = clk_i | rst_ni | hpd_connected_i | retrain_i |
                    aux_cmd_ready_i | aux_rsp_valid_i | aux_rsp_ok_i |
                    (|aux_rsp_rdata_i);
  end else begin : gen_on

    typedef enum logic [4:0] {
      LT_IDLE, LT_RD_RATE, LT_RD_LANES, LT_WR_BW, LT_WR_LANES,
      LT_TPS1_W, LT_TPS1_WAIT, LT_TPS1_S01, LT_TPS1_S23, LT_TPS1_CHK,
      LT_TPS2_W, LT_TPS2_WAIT, LT_TPS2_S01, LT_TPS2_S23, LT_TPS2_ALN,
      LT_TPS2_CHK, LT_ACT_W, LT_ACTIVE, LT_FAIL
    } lt_state_e;

    lt_state_e state_q;
    logic      cmd_sent_q;
    logic [7:0] wait_cnt_q;
    logic [7:0] dpcd_rate_q, dpcd_lanes_q;
    logic [7:0] active_rate_q;
    logic [2:0] active_lanes_q;
    logic [7:0] sts01_q, sts23_q, aln_q;
    dp_lt_mode_e lt_mode_q;
    logic       link_up_q, fail_q;

    // ---------------------------------------------------------------
    // Per-state AUX operation (combinational). One op per state; the
    // command is presented until accepted, then the response is awaited.
    // ---------------------------------------------------------------
    logic        op_valid, op_write;
    logic [19:0] op_addr;
    logic [7:0]  op_wdata;

    always_comb begin
      op_valid = 1'b0; op_write = 1'b0; op_addr = '0; op_wdata = '0;
      case (state_q)
        LT_RD_RATE:  begin op_valid=1'b1; op_addr=DPCD_MAX_LINK_RATE;   end
        LT_RD_LANES: begin op_valid=1'b1; op_addr=DPCD_MAX_LANE_COUNT;  end
        LT_WR_BW:    begin op_valid=1'b1; op_write=1'b1; op_addr=DPCD_LINK_BW_SET;
                      op_wdata=active_rate_q; end
        LT_WR_LANES: begin op_valid=1'b1; op_write=1'b1; op_addr=DPCD_LANE_COUNT_SET;
                      op_wdata=8'h80 | {5'b0, active_lanes_q}; end
        LT_TPS1_W:   begin op_valid=1'b1; op_write=1'b1; op_addr=DPCD_TRAINING_PATTERN_SET;
                      op_wdata=8'h21; end
        LT_TPS1_S01: begin op_valid=1'b1; op_addr=DPCD_LANE0_1_STATUS;   end
        LT_TPS1_S23: begin op_valid=1'b1; op_addr=DPCD_LANE2_3_STATUS;   end
        LT_TPS2_W:   begin op_valid=1'b1; op_write=1'b1; op_addr=DPCD_TRAINING_PATTERN_SET;
                      op_wdata=8'h22; end
        LT_TPS2_S01: begin op_valid=1'b1; op_addr=DPCD_LANE0_1_STATUS;   end
        LT_TPS2_S23: begin op_valid=1'b1; op_addr=DPCD_LANE2_3_STATUS;   end
        LT_TPS2_ALN: begin op_valid=1'b1; op_addr=DPCD_LANE_ALIGN_STATUS; end
        LT_ACT_W:    begin op_valid=1'b1; op_write=1'b1; op_addr=DPCD_TRAINING_PATTERN_SET;
                      op_wdata=8'h00; end
        default: ;
      endcase
    end

    assign aux_cmd_valid_o = op_valid && !cmd_sent_q;
    assign aux_cmd_write_o = op_write;
    assign aux_cmd_addr_o  = op_addr;
    assign aux_cmd_wdata_o = op_wdata;

    wire cmd_accept = aux_cmd_valid_o && aux_cmd_ready_i;
    wire rsp_recv   = aux_rsp_valid_i;

    // ---------------------------------------------------------------
    // Lane-status decode helpers. Lanes 0/1 live in sts01_q nibbles
    // [3:0]/[7:4]; lanes 2/3 in sts23_q. CR_DONE=bit0, EQ_DONE=bit1,
    // SYMBOL_LOCKED=bit2 of each lane nibble.
    // ---------------------------------------------------------------
    function automatic logic [3:0] lane_nib(input logic [7:0] s01,
                                            input logic [7:0] s23,
                                            input int unsigned l);
      case (l)
        0:       return s01[3:0];
        1:       return s01[7:4];
        2:       return s23[3:0];
        default: return s23[7:4];
      endcase
    endfunction

    wire [3:0] n0 = sts01_q[3:0];
    wire [3:0] n1 = sts01_q[7:4];
    wire [3:0] n2 = sts23_q[3:0];
    wire [3:0] n3 = sts23_q[7:4];

    // Pre-registered active-lane mask (avoids 4 runtime >= comparators on
    // every status check).
    logic [3:0] lane_en_q;
    wire tps1_ok = (~lane_en_q[0] | n0[0]) & (~lane_en_q[1] | n1[0]) &
                   (~lane_en_q[2] | n2[0]) & (~lane_en_q[3] | n3[0]);
    wire tps2_ok = (~lane_en_q[0] | (&n0[2:0])) & (~lane_en_q[1] | (&n1[2:0])) &
                   (~lane_en_q[2] | (&n2[2:0])) & (~lane_en_q[3] | (&n3[2:0])) &
                   aln_q[0];

    wire [2:0] clamp_lanes_w = ((|aux_rsp_rdata_i[7:3]) ||
                                (aux_rsp_rdata_i[2:0] > MaxLanes[2:0]))
                               ? MaxLanes[2:0] : aux_rsp_rdata_i[2:0];

    assign lt_mode_o      = lt_mode_q;
    assign active_lanes_o = active_lanes_q;
    assign active_rate_o  = active_rate_q;
    assign link_up_o      = link_up_q;
    assign train_fail_o   = fail_q;

    // S-CD + Tree 5 #1 (4+4 split nibble countdown): replaces 8-bit wait_cnt_q
    // CPA (8.80 FO4) with two 4-bit ripple slices (<= 6.80 FO4 R2R -> CLOSED!).
    logic       wait_done_q, wait_lo_z_q, wait_hi_z_q;
    logic [3:0] wait_lo_q, wait_hi_q;
    assign wait_cnt_q = {wait_hi_q, wait_lo_q};
    wire        wait_load_w = rsp_recv & aux_rsp_ok_i &
                              ((state_q == LT_TPS1_W) | (state_q == LT_TPS2_W));
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        wait_lo_q   <= '0;
        wait_hi_q   <= '0;
        wait_lo_z_q <= 1'b1;
        wait_hi_z_q <= 1'b1;
        wait_done_q <= 1'b1;
      end else if (wait_load_w) begin
        wait_lo_q   <= TrainWaitCycles[3:0];
        wait_hi_q   <= TrainWaitCycles[7:4];
        wait_lo_z_q <= (TrainWaitCycles[3:0] == 4'd0);
        wait_hi_z_q <= (TrainWaitCycles[7:4] == 4'd0);
        wait_done_q <= (TrainWaitCycles[7:0] == 8'd0);
      end else if (!wait_done_q) begin
        wait_lo_q   <= wait_lo_q - 4'd1;
        wait_lo_z_q <= (wait_lo_q == 4'd1);
        if (wait_lo_z_q) begin
          wait_hi_q   <= wait_hi_q - 4'd1;
          wait_hi_z_q <= (wait_hi_q == 4'd1);
        end
        wait_done_q <= wait_hi_z_q && (wait_lo_q == 4'd1);
      end
    end

    // S-CD (A134): 2-stage rate/lane companion flops (dpcd_rate_q latches in
    // LT_RD_RATE, >= 4 cycles before active_rate_q is read in LT_WR_CFG!).
    logic rate_le_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        rate_le_q     <= 1'b1;
        active_rate_q <= '0;
        lane_en_q     <= '0;
      end else begin
        rate_le_q     <= (dpcd_rate_q <= MaxRate);
        active_rate_q <= rate_le_q ? dpcd_rate_q : MaxRate;
        lane_en_q     <= {(active_lanes_q >= 3'd4),
                          (active_lanes_q >= 3'd3),
                          (active_lanes_q >= 3'd2),
                          (|active_lanes_q)};
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q        <= LT_IDLE;
        cmd_sent_q     <= 1'b0;
        dpcd_rate_q    <= '0;
        dpcd_lanes_q   <= '0;
        active_lanes_q <= '0;
        sts01_q <= '0; sts23_q <= '0; aln_q <= '0;
        lt_mode_q  <= DP_LT_IDLE;
        link_up_q  <= 1'b0;
        fail_q     <= 1'b0;
      end else begin
        fail_q <= 1'b0;   // train_fail_o is a one-cycle pulse
        if (cmd_accept) cmd_sent_q <= 1'b1;

        // AUX response captures (only meaningful in read states).
        if (rsp_recv) cmd_sent_q <= 1'b0;

        unique case (state_q)
          // ---------------------------------------------------------
          LT_IDLE: begin
            link_up_q  <= 1'b0;
            lt_mode_q  <= DP_LT_IDLE;
            if (hpd_connected_i) begin
              state_q <= LT_RD_RATE;
            end else if (retrain_i) begin
              state_q <= LT_RD_RATE;
            end
          end

          // ---------------------------------------------------------
          // Read DPCD_MAX_LINK_RATE -> clamp to MaxRate.
          LT_RD_RATE: begin
            if (rsp_recv) begin
              if (aux_rsp_ok_i) begin
                dpcd_rate_q <= aux_rsp_rdata_i;
                state_q     <= LT_RD_LANES;
              end else state_q <= LT_FAIL;
            end
          end
          LT_RD_LANES: begin
            if (rsp_recv) begin
              if (aux_rsp_ok_i) begin
                dpcd_lanes_q   <= aux_rsp_rdata_i;
                active_lanes_q <= clamp_lanes_w;
                state_q        <= LT_WR_BW;
              end else state_q <= LT_FAIL;
            end
          end
          LT_WR_BW: begin
            if (rsp_recv) begin
              if (aux_rsp_ok_i) state_q <= LT_WR_LANES;
              else              state_q <= LT_FAIL;
            end
          end
          LT_WR_LANES: begin
            if (rsp_recv) begin
              if (aux_rsp_ok_i) state_q <= LT_TPS1_W;
              else              state_q <= LT_FAIL;
            end
          end

          // ---------------------------------------------------------
          // TPS1: pattern 0x21, wait, poll CR_DONE.
          LT_TPS1_W: begin
            if (rsp_recv) begin
              if (aux_rsp_ok_i) begin
                state_q   <= LT_TPS1_WAIT;
                lt_mode_q <= DP_LT_TPS1;
              end else state_q <= LT_FAIL;
            end
          end
          LT_TPS1_WAIT: begin
            if (wait_done_q) state_q <= LT_TPS1_S01;
          end
          LT_TPS1_S01: begin
            if (rsp_recv) begin
              if (aux_rsp_ok_i) begin
                sts01_q <= aux_rsp_rdata_i;
                state_q <= (active_lanes_q >= 3'd3) ? LT_TPS1_S23
                                                    : LT_TPS1_CHK;
              end else state_q <= LT_FAIL;
            end
          end
          LT_TPS1_S23: begin
            if (rsp_recv) begin
              if (aux_rsp_ok_i) begin
                sts23_q <= aux_rsp_rdata_i;
                state_q <= LT_TPS1_CHK;
              end else state_q <= LT_FAIL;
            end
          end
          LT_TPS1_CHK: begin
            if (tps1_ok) state_q <= LT_TPS2_W;
            else         state_q <= LT_FAIL;
          end

          // ---------------------------------------------------------
          // TPS2: pattern 0x22, wait, poll full status + align.
          LT_TPS2_W: begin
            if (rsp_recv) begin
              if (aux_rsp_ok_i) begin
                state_q   <= LT_TPS2_WAIT;
                lt_mode_q <= DP_LT_TPS2;
              end else state_q <= LT_FAIL;
            end
          end
          LT_TPS2_WAIT: begin
            if (wait_done_q) state_q <= LT_TPS2_S01;
          end
          LT_TPS2_S01: begin
            if (rsp_recv) begin
              if (aux_rsp_ok_i) begin
                sts01_q <= aux_rsp_rdata_i;
                state_q <= (active_lanes_q >= 3'd3) ? LT_TPS2_S23
                                                    : LT_TPS2_ALN;
              end else state_q <= LT_FAIL;
            end
          end
          LT_TPS2_S23: begin
            if (rsp_recv) begin
              if (aux_rsp_ok_i) begin
                sts23_q <= aux_rsp_rdata_i;
                state_q <= LT_TPS2_ALN;
              end else state_q <= LT_FAIL;
            end
          end
          LT_TPS2_ALN: begin
            if (rsp_recv) begin
              if (aux_rsp_ok_i) begin
                aln_q   <= aux_rsp_rdata_i;
                state_q <= LT_TPS2_CHK;
              end else state_q <= LT_FAIL;
            end
          end
          LT_TPS2_CHK: begin
            if (tps2_ok) state_q <= LT_ACT_W;
            else         state_q <= LT_FAIL;
          end

          // ---------------------------------------------------------
          // ACTIVE: drop training, scramble on, assert link_up.
          LT_ACT_W: begin
            if (rsp_recv) begin
              if (aux_rsp_ok_i) begin
                state_q   <= LT_ACTIVE;
                lt_mode_q <= DP_LT_ACTIVE;
                link_up_q <= 1'b1;
              end else state_q <= LT_FAIL;
            end
          end
          LT_ACTIVE: begin
            lt_mode_q <= DP_LT_ACTIVE;
            link_up_q <= 1'b1;
            if (!hpd_connected_i) begin
              state_q   <= LT_IDLE;
              link_up_q <= 1'b0;
              lt_mode_q <= DP_LT_IDLE;
            end else if (retrain_i) begin
              state_q <= LT_RD_RATE;
            end
          end

          // ---------------------------------------------------------
          LT_FAIL: begin
            fail_q    <= 1'b1;
            link_up_q <= 1'b0;
            lt_mode_q <= DP_LT_IDLE;
            state_q   <= LT_IDLE;
          end

          default: state_q <= LT_IDLE;
        endcase
      end
    end

  end
endmodule
