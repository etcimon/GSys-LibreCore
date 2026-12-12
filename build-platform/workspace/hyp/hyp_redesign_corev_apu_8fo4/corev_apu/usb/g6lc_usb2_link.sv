// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// USB 2.0 port link state machine (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Precomputes A134 deb_hit_q / rst_hit_q companion flags (0-FO4 flops) to
// eliminate 32-bit comparators from the FSM, and splits 3 domains (H-PT1/A134).

module g6lc_usb2_link #(
    parameter integer RESET_BITS = 32'd5000,
    parameter integer DEBOUNCE_BITS = 32'd1000
) (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic test_en_i,

    input  logic connected_i,
    input  logic ls_mode_i,

    input  logic port_reset_i,
    input  logic port_enable_i,
    input  logic suspend_i,
    input  logic resume_i,

    output logic connected_o,
    output logic enabled_o,
    output logic reset_active_o,
    output logic suspended_o,
    output logic ls_o,
    output logic state_change_o
);

  localparam logic [31:0] DEB_M1 = DEBOUNCE_BITS[31:0] - 32'd1;
  localparam logic [31:0] RST_M1 = RESET_BITS[31:0] - 32'd1;

  typedef enum logic [2:0] {
    PORT_DISCONNECTED, PORT_DEBOUNCE, PORT_ATTACHED, PORT_RESET,
    PORT_ENABLED, PORT_SUSPENDED
  } port_state_e;

  port_state_e state_q, state_n;
  logic [31:0] cnt_q;
  logic        deb_hit_q, rst_hit_q;
  logic        ls_q;
  logic        cnt_clr_w, cnt_inc_w, chg_n, cap_ls_w;

  assign connected_o    = (state_q != PORT_DISCONNECTED);
  assign enabled_o      = (state_q == PORT_ENABLED);
  assign reset_active_o = (state_q == PORT_RESET);
  assign suspended_o    = (state_q == PORT_SUSPENDED);
  assign ls_o           = ls_q;

  always_comb begin
    state_n   = state_q;
    cnt_clr_w = 1'b0;
    cnt_inc_w = 1'b0;
    chg_n     = 1'b0;
    cap_ls_w  = 1'b0;
    case (state_q)
      PORT_DISCONNECTED: begin
        if (connected_i) begin
          state_n   = PORT_DEBOUNCE;
          cnt_clr_w = 1'b1;
          chg_n     = 1'b1;
          cap_ls_w  = 1'b1;
        end
      end
      PORT_DEBOUNCE: begin
        if (!connected_i) begin
          state_n = PORT_DISCONNECTED;
          chg_n   = 1'b1;
        end else if (deb_hit_q) begin
          state_n = PORT_ATTACHED;
          chg_n   = 1'b1;
        end else begin
          cnt_inc_w = 1'b1;
        end
      end
      PORT_ATTACHED: begin
        if (!connected_i) begin
          state_n = PORT_DISCONNECTED;
          chg_n   = 1'b1;
        end else if (port_reset_i) begin
          state_n   = PORT_RESET;
          cnt_clr_w = 1'b1;
          chg_n     = 1'b1;
        end
      end
      PORT_RESET: begin
        if (!connected_i) begin
          state_n = PORT_DISCONNECTED;
          chg_n   = 1'b1;
        end else if (rst_hit_q) begin
          if (port_enable_i) state_n = PORT_ENABLED;
          else               state_n = PORT_ATTACHED;
          chg_n   = 1'b1;
        end else begin
          cnt_inc_w = 1'b1;
        end
      end
      PORT_ENABLED: begin
        if (!connected_i) begin
          state_n = PORT_DISCONNECTED;
          chg_n   = 1'b1;
        end else if (suspend_i) begin
          state_n = PORT_SUSPENDED;
          chg_n   = 1'b1;
        end
      end
      PORT_SUSPENDED: begin
        if (!connected_i) begin
          state_n = PORT_DISCONNECTED;
          chg_n   = 1'b1;
        end else if (resume_i) begin
          state_n = PORT_ENABLED;
          chg_n   = 1'b1;
        end
      end
      default: state_n = PORT_DISCONNECTED;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni) begin
      state_q        <= PORT_DISCONNECTED;
      state_change_o <= 1'b0;
      ls_q           <= 1'b0;
    end else begin
      state_q        <= state_n;
      state_change_o <= chg_n;
      if (cap_ls_w) ls_q <= ls_mode_i;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_cnt
    if (!rst_ni) begin
      cnt_q     <= 32'd0;
      deb_hit_q <= (DEBOUNCE_BITS == 0);
      rst_hit_q <= (RESET_BITS == 0);
    end else if (cnt_clr_w) begin
      cnt_q     <= 32'd0;
      deb_hit_q <= (DEBOUNCE_BITS == 0);
      rst_hit_q <= (RESET_BITS == 0);
    end else if (cnt_inc_w) begin
      cnt_q     <= cnt_q + 32'd1;
      if (cnt_q == DEB_M1) deb_hit_q <= 1'b1;
      if (cnt_q == RST_M1) rst_hit_q <= 1'b1;
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
