// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// USB 2.0 port link state machine, digital core. Tracks the port through
// disconnected / attached / reset / enabled / suspended states with the
// reset and timing counters parameterized in bit-clock units. Speed
// classification input comes from the PHY seam (the chirp sequence and
// line-state analog behavior are board/PHY concerns); this leaf owns the
// digital sequencing: when to assert reset, how long, when the port may
// transmit packets, and the detach/suspend transitions. The register
// interface is a small synchronous CSR surface suitable for the xHCI
// PORTSC leaf to wrap.

module g6lc_usb2_link #(
    // reset duration in bit clocks: full/high speed reset is nominally
    // 10-20 ms; the bench uses a small count, integration uses real ones.
    parameter integer RESET_BITS = 32'd5000,
    // attach debounce: line must stay connected this many bit clocks.
    parameter integer DEBOUNCE_BITS = 32'd1000
) (
    input  logic       clk_i,
    input  logic       rst_ni,
    input  logic       test_en_i,

    // PHY-seam inputs (digital interpretations of line state)
    input  logic       connected_i,   // device pull-up detected
    input  logic       ls_mode_i,     // low-speed wiring detected at attach

    // CSR-style controls
    input  logic       port_reset_i,  // pulse: begin reset sequencing
    input  logic       port_enable_i, // allow enable after reset
    input  logic       suspend_i,     // request suspend
    input  logic       resume_i,      // request resume from suspend

    // status
    output logic       connected_o,
    output logic       enabled_o,     // packets may flow
    output logic       reset_active_o,// reset signaling being driven
    output logic       suspended_o,
    output logic       ls_o,          // latched low-speed indication
    output logic       state_change_o // pulse on any state transition (for PORTSC change bits)
);

  typedef enum logic [2:0] {
    PORT_DISCONNECTED, PORT_DEBOUNCE, PORT_ATTACHED, PORT_RESET,
    PORT_ENABLED, PORT_SUSPENDED
  } port_state_e;

  port_state_e state_q;
  logic [31:0] cnt_q;

  assign connected_o    = (state_q != PORT_DISCONNECTED);
  assign enabled_o      = (state_q == PORT_ENABLED);
  assign reset_active_o = (state_q == PORT_RESET);
  assign suspended_o    = (state_q == PORT_SUSPENDED);
  assign ls_o           = ls_q;

  logic ls_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= PORT_DISCONNECTED;
      cnt_q <= 32'd0;
      ls_q <= 1'b0;
      state_change_o <= 1'b0;
    end else begin
      state_change_o <= 1'b0;
      case (state_q)
        PORT_DISCONNECTED: begin
          if (connected_i) begin
            state_q <= PORT_DEBOUNCE;
            cnt_q <= 32'd0;
            state_change_o <= 1'b1;
            ls_q <= ls_mode_i;
          end
        end

        PORT_DEBOUNCE: begin
          if (!connected_i) begin
            state_q <= PORT_DISCONNECTED;
            state_change_o <= 1'b1;
          end else if (cnt_q >= DEBOUNCE_BITS) begin
            state_q <= PORT_ATTACHED;
            state_change_o <= 1'b1;
          end else begin
            cnt_q <= cnt_q + 32'd1;
          end
        end

        PORT_ATTACHED: begin
          if (!connected_i) begin
            state_q <= PORT_DISCONNECTED;
            state_change_o <= 1'b1;
          end else if (port_reset_i) begin
            state_q <= PORT_RESET;
            cnt_q <= 32'd0;
            state_change_o <= 1'b1;
          end
        end

        PORT_RESET: begin
          if (!connected_i) begin
            state_q <= PORT_DISCONNECTED;
            state_change_o <= 1'b1;
          end else if (cnt_q >= RESET_BITS) begin
            if (port_enable_i) begin
              state_q <= PORT_ENABLED;
            end else begin
              state_q <= PORT_ATTACHED;
            end
            state_change_o <= 1'b1;
          end else begin
            cnt_q <= cnt_q + 32'd1;
          end
        end

        PORT_ENABLED: begin
          if (!connected_i) begin
            state_q <= PORT_DISCONNECTED;
            state_change_o <= 1'b1;
          end else if (suspend_i) begin
            state_q <= PORT_SUSPENDED;
            state_change_o <= 1'b1;
          end
        end

        PORT_SUSPENDED: begin
          if (!connected_i) begin
            state_q <= PORT_DISCONNECTED;
            state_change_o <= 1'b1;
          end else if (resume_i) begin
            state_q <= PORT_ENABLED;
            state_change_o <= 1'b1;
          end
        end

        default: state_q <= PORT_DISCONNECTED;
      endcase
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
