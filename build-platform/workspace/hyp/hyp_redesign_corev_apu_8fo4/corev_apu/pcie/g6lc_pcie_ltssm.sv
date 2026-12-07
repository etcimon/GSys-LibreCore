// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe LTSSM digital core leaf. Implements the link training state machine
// skeleton per the base spec: Detect -> Polling -> Configuration -> L0 with
// Recovery/Reset arcs, at the digital-decision level. Ordered-set exchange
// and lane-to-lane analog behavior cross the PHY seam as abstract inputs
// (ts1/ts2 detected, rate-change accepted); the leaf owns the state
// sequencing, timeouts, and the link-up indication the data link layer
// keys on. Per-lane electrical details and speed negotiation arithmetic
// are composition/PHY-level, documented in architecture/pcie.

module g6lc_pcie_ltssm #(
    parameter integer TIMEOUT_BITS = 16'd1000  // state timeout in cycles (scaled)
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic        rx_present_i,    // receiver detects a far-end transmitter
    input  logic        ts1_seen_i,      // TS1 ordered set received
    input  logic        ts2_seen_i,      // TS2 ordered set received
    input  logic        ts_rate_ok_i,    // speed/lane negotiation fields acceptable
    input  logic        recovery_req_i,  // link errors demand retraining
    input  logic        hot_reset_i,     // inband hot reset received

    output logic        link_up_o,       // L0: data link layer may operate
    output logic        send_ts1_o,
    output logic        send_ts2_o,
    output logic [3:0]  state_o,
    output logic        dl_down_o        // pulse: data link must reinitialize
);

  typedef enum logic [3:0] {
    L_DETECT, L_POLLING, L_CONFIG, L_L0, L_RECOVERY
  } lst_e;
  lst_e st_q;
  logic [15:0] tmo_q;

  assign state_o = st_q;
  assign link_up_o = (st_q == L_L0);
  assign send_ts1_o = (st_q == L_POLLING) || (st_q == L_CONFIG);
  assign send_ts2_o = (st_q == L_CONFIG);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q <= L_DETECT;
      tmo_q <= 16'd0;
      dl_down_o <= 1'b0;
    end else begin
      dl_down_o <= 1'b0;
      tmo_q <= tmo_q + 16'd1;
      case (st_q)
        L_DETECT: begin
          if (rx_present_i) begin
            st_q <= L_POLLING;
            tmo_q <= 16'd0;
          end
        end
        L_POLLING: begin
          if (ts1_seen_i) begin
            st_q <= L_CONFIG;
            tmo_q <= 16'd0;
          end else if (tmo_q >= TIMEOUT_BITS) begin
            st_q <= L_DETECT;
            tmo_q <= 16'd0;
          end
        end
        L_CONFIG: begin
          if (ts2_seen_i && ts_rate_ok_i) begin
            st_q <= L_L0;
            tmo_q <= 16'd0;
          end else if (tmo_q >= TIMEOUT_BITS) begin
            st_q <= L_DETECT;
            tmo_q <= 16'd0;
            dl_down_o <= 1'b1;
          end
        end
        L_L0: begin
          if (recovery_req_i) begin
            st_q <= L_RECOVERY;
            tmo_q <= 16'd0;
            dl_down_o <= 1'b1;
          end else if (hot_reset_i) begin
            st_q <= L_DETECT;
            tmo_q <= 16'd0;
            dl_down_o <= 1'b1;
          end
        end
        L_RECOVERY: begin
          if (ts2_seen_i) begin
            st_q <= L_CONFIG;
            tmo_q <= 16'd0;
          end else if (tmo_q >= TIMEOUT_BITS) begin
            st_q <= L_DETECT;
            tmo_q <= 16'd0;
          end
        end
        default: st_q <= L_DETECT;
      endcase
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
