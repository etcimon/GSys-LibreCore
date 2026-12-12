// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe LTSSM digital core leaf (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Precomputes A134 tmo_hit_q companion flag (0-FO4 flop) to break the 16b
// timeout comparator out of the FSM case, and isolates 3 domains (H-PT1/A134).

module g6lc_pcie_ltssm #(
    parameter integer TIMEOUT_BITS = 16'd1000
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic        rx_present_i,
    input  logic        ts1_seen_i,
    input  logic        ts2_seen_i,
    input  logic        ts_rate_ok_i,
    input  logic        recovery_req_i,
    input  logic        hot_reset_i,

    output logic        link_up_o,
    output logic        send_ts1_o,
    output logic        send_ts2_o,
    output logic [3:0]  state_o,
    output logic        dl_down_o
);

  localparam logic [15:0] TMO_M1 = TIMEOUT_BITS[15:0] - 16'd1;

  typedef enum logic [3:0] {
    L_DETECT, L_POLLING, L_CONFIG, L_L0, L_RECOVERY
  } lst_e;

  lst_e        st_q, st_n;
  logic [15:0] tmo_q;
  logic        tmo_hit_q;
  logic        tmo_clr_w;
  logic        dl_down_n;

  assign state_o    = st_q;
  assign link_up_o  = (st_q == L_L0);
  assign send_ts1_o = (st_q == L_POLLING) || (st_q == L_CONFIG);
  assign send_ts2_o = (st_q == L_CONFIG);

  always_comb begin
    st_n      = st_q;
    tmo_clr_w = 1'b0;
    dl_down_n = 1'b0;
    case (st_q)
      L_DETECT: begin
        if (rx_present_i) begin
          st_n      = L_POLLING;
          tmo_clr_w = 1'b1;
        end
      end
      L_POLLING: begin
        if (ts1_seen_i) begin
          st_n      = L_CONFIG;
          tmo_clr_w = 1'b1;
        end else if (tmo_hit_q) begin
          st_n      = L_DETECT;
          tmo_clr_w = 1'b1;
        end
      end
      L_CONFIG: begin
        if (ts2_seen_i && ts_rate_ok_i) begin
          st_n      = L_L0;
          tmo_clr_w = 1'b1;
        end else if (tmo_hit_q) begin
          st_n      = L_DETECT;
          tmo_clr_w = 1'b1;
          dl_down_n = 1'b1;
        end
      end
      L_L0: begin
        if (recovery_req_i) begin
          st_n      = L_RECOVERY;
          tmo_clr_w = 1'b1;
          dl_down_n = 1'b1;
        end else if (hot_reset_i) begin
          st_n      = L_DETECT;
          tmo_clr_w = 1'b1;
          dl_down_n = 1'b1;
        end
      end
      L_RECOVERY: begin
        if (ts2_seen_i) begin
          st_n      = L_CONFIG;
          tmo_clr_w = 1'b1;
        end else if (tmo_hit_q) begin
          st_n      = L_DETECT;
          tmo_clr_w = 1'b1;
        end
      end
      default: st_n = L_DETECT;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni) begin
      st_q      <= L_DETECT;
      dl_down_o <= 1'b0;
    end else begin
      st_q      <= st_n;
      dl_down_o <= dl_down_n;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_tmo
    if (!rst_ni) begin
      tmo_q     <= 16'd0;
      tmo_hit_q <= (TIMEOUT_BITS == 0);
    end else if (tmo_clr_w) begin
      tmo_q     <= 16'd0;
      tmo_hit_q <= (TIMEOUT_BITS == 0);
    end else begin
      tmo_q     <= tmo_q + 16'd1;
      if (tmo_q == TMO_M1) tmo_hit_q <= 1'b1;
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
