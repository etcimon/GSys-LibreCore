// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// DisplayPort AUX channel: native DPCD single-byte read/write master plus
// hot-plug-detect debounce and short-pulse IRQ, per VESA DP 1.4 section
// 2.7.7.
//
// Request framing (byte-level PHY seam):
//   Native read  (1 byte): TX { {cmd=9,addr[19:16]}, addr[15:8], addr[7:0],
//                                 len-1=0 }  -> 4 bytes; RX byte0 =
//                                 {rsp_cmd[3:0],4'h0}, byte1 = rdata on ACK.
//   Native write (1 byte): TX { {cmd=8,addr[19:16]}, addr[15:8], addr[7:0],
//                                 len-1=0, wdata }  -> 5 bytes; RX byte0 =
//                                 {rsp_cmd[3:0],4'h0}.
// DP_AUX_DEFER replies and reply timeouts are retried automatically up to
// MaxRetries; NACK is final. hpd_i is active-low: hpd_connected_o is the
// debounced level and hpd_irq_o pulses one cycle on a short low pulse
// detected while already connected. DpEn=0 ties outputs off.

module g6lc_dp_aux #(
    parameter bit               DpEn          = 1'b0,
    parameter int unsigned      TimeoutCycles = 256,
    parameter int unsigned      MaxRetries    = 7
) (
    input  logic            clk_i,
    input  logic            rst_ni,
    // Command seam (DPCD transaction request/response)
    input  logic            cmd_valid_i,
    output logic            cmd_ready_o,
    input  logic            cmd_write_i,   // 1 = write, 0 = read
    input  logic [19:0]     cmd_addr_i,
    input  logic [7:0]      cmd_wdata_i,
    output logic            rsp_valid_o,
    output logic            rsp_ok_o,
    output logic [3:0]      rsp_status_o,  // DP_AUX_ACK/NACK/DEFER
    output logic [7:0]      rsp_rdata_o,
    // AUX byte PHY seam
    output logic            aux_tx_valid_o,
    input  logic            aux_tx_ready_i,
    output logic [7:0]      aux_tx_data_o,
    output logic            aux_tx_last_o,
    input  logic            aux_rx_valid_i,
    input  logic [7:0]      aux_rx_data_i,
    input  logic            aux_rx_last_i,
    // Hot-plug detect (active-low) + IRQ
    input  logic            hpd_i,
    output logic            hpd_connected_o,
    output logic            hpd_irq_o
);
  import g6lc_dp_pkg::*;

  if (!DpEn) begin : gen_off
    assign cmd_ready_o    = 1'b0;
    assign rsp_valid_o    = 1'b0;
    assign rsp_ok_o       = 1'b0;
    assign rsp_status_o   = '0;
    assign rsp_rdata_o    = '0;
    assign aux_tx_valid_o = 1'b0;
    assign aux_tx_data_o  = '0;
    assign aux_tx_last_o  = 1'b0;
    assign hpd_connected_o= 1'b0;
    assign hpd_irq_o      = 1'b0;
    logic unused;
    assign unused = clk_i | rst_ni | cmd_valid_i | cmd_write_i |
                    (|cmd_addr_i) | (|cmd_wdata_i) | aux_tx_ready_i |
                    aux_rx_valid_i | (|aux_rx_data_i) | aux_rx_last_i |
                    hpd_i;
  end else begin : gen_on

    // ---------------------------------------------------------------
    // AUX transaction FSM
    // ---------------------------------------------------------------
    typedef enum logic [2:0] {
      A_IDLE, A_TX, A_RX, A_DONE
    } aux_state_e;

    aux_state_e        state_q;
    logic [2:0]        tx_idx_q;
    logic [1:0]        rx_idx_q;
    logic [3:0]        rsp_cmd_q;
    logic [7:0]        rsp_rdata_q;
    logic [7:0]        retries_rem_q;
    logic [15:0]       timeout_rem_q;
    // Command latch
    logic              cmd_write_q;
    logic [19:0]       cmd_addr_q;
    logic [7:0]        cmd_wdata_q;
    // Response latch
    logic              rsp_ok_q;
    logic [3:0]        rsp_status_q;

    localparam logic [1:0] RX_BYTE0 = 2'd0;

    // Request byte for the current TX index (flat 1-level unique case).
    logic [7:0] tx_byte_w;
    always_comb begin
      unique case (tx_idx_q)
        3'd0:    tx_byte_w = {cmd_write_q ? DP_AUX_NATIVE_WRITE : DP_AUX_NATIVE_READ,
                              cmd_addr_q[19:16]};
        3'd1:    tx_byte_w = cmd_addr_q[15:8];
        3'd2:    tx_byte_w = cmd_addr_q[7:0];
        3'd3:    tx_byte_w = 8'h00;
        default: tx_byte_w = cmd_write_q ? cmd_wdata_q : 8'h00;
      endcase
    end

    wire tx_is_last_w = cmd_write_q ? (tx_idx_q == 3'd4) : (tx_idx_q == 3'd3);

    assign cmd_ready_o    = (state_q == A_IDLE);
    assign aux_tx_valid_o = (state_q == A_TX);
    assign aux_tx_data_o  = tx_byte_w;
    assign aux_tx_last_o  = (state_q == A_TX) & tx_is_last_w;

    assign rsp_valid_o  = (state_q == A_DONE);
    assign rsp_ok_o     = rsp_ok_q;
    assign rsp_status_o = rsp_status_q;
    assign rsp_rdata_o  = rsp_rdata_q;

    wire tx_beat   = (state_q == A_TX) & aux_tx_ready_i;
    wire rx_beat   = aux_rx_valid_i;
    wire rx_finish = aux_rx_valid_i & aux_rx_last_i;
    wire [3:0] rx_cmd_eff = (rx_idx_q == RX_BYTE0) ? aux_rx_data_i[7:4]
                                                   : rsp_cmd_q;
    // Zero-detect countdown (1 FO4 equality instead of 16-bit >= comparator).
    wire timeout_exp_w = (timeout_rem_q == 16'd0);
    wire has_retries_w = (retries_rem_q != 8'd0);

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q       <= A_IDLE;
        tx_idx_q      <= '0;
        rx_idx_q      <= '0;
        rsp_cmd_q     <= '0;
        rsp_rdata_q   <= '0;
        retries_rem_q <= '0;
        timeout_rem_q <= 16'(TimeoutCycles);
        cmd_write_q   <= 1'b0;
        cmd_addr_q    <= '0;
        cmd_wdata_q   <= '0;
        rsp_ok_q      <= 1'b0;
        rsp_status_q  <= '0;
      end else begin
        unique case (state_q)
          A_IDLE: begin
            timeout_rem_q <= 16'(TimeoutCycles);
            rx_idx_q      <= '0;
            if (cmd_valid_i) begin
              cmd_write_q   <= cmd_write_i;
              cmd_addr_q    <= cmd_addr_i;
              cmd_wdata_q   <= cmd_wdata_i;
              tx_idx_q      <= '0;
              retries_rem_q <= 8'(MaxRetries - 1);
              state_q       <= A_TX;
            end
          end

          A_TX: begin
            if (tx_beat) begin
              if (tx_is_last_w) begin
                tx_idx_q      <= '0;
                rx_idx_q      <= '0;
                rsp_cmd_q     <= '0;
                rsp_rdata_q   <= '0;
                timeout_rem_q <= 16'(TimeoutCycles);
                state_q       <= A_RX;
              end else begin
                tx_idx_q <= tx_idx_q + 3'd1;
              end
            end
          end

          A_RX: begin
            if (rx_beat) begin
              timeout_rem_q <= 16'(TimeoutCycles);
              if (rx_idx_q == RX_BYTE0) rsp_cmd_q   <= aux_rx_data_i[7:4];
              else                      rsp_rdata_q <= aux_rx_data_i;
              rx_idx_q <= rx_idx_q + 2'd1;
            end else if (!timeout_exp_w) begin
              timeout_rem_q <= timeout_rem_q - 16'd1;
            end
            if (rx_finish) begin
              if (rx_idx_q == RX_BYTE0) rsp_cmd_q <= aux_rx_data_i[7:4];
              unique case (rx_cmd_eff)
                DP_AUX_ACK: begin
                  rsp_ok_q     <= 1'b1;
                  rsp_status_q <= DP_AUX_ACK;
                  state_q      <= A_DONE;
                end
                DP_AUX_NACK: begin
                  rsp_ok_q     <= 1'b0;
                  rsp_status_q <= DP_AUX_NACK;
                  state_q      <= A_DONE;
                end
                DP_AUX_DEFER: begin
                  if (has_retries_w) begin
                    retries_rem_q <= retries_rem_q - 8'd1;
                    tx_idx_q      <= '0;
                    rx_idx_q      <= '0;
                    state_q       <= A_TX;
                  end else begin
                    rsp_ok_q     <= 1'b0;
                    rsp_status_q <= DP_AUX_DEFER;
                    state_q      <= A_DONE;
                  end
                end
                default: begin
                  rsp_ok_q     <= 1'b0;
                  rsp_status_q <= rx_cmd_eff;
                  state_q      <= A_DONE;
                end
              endcase
            end else if (timeout_exp_w) begin
              if (has_retries_w) begin
                retries_rem_q <= retries_rem_q - 8'd1;
                tx_idx_q      <= '0;
                rx_idx_q      <= '0;
                timeout_rem_q <= 16'(TimeoutCycles);
                state_q       <= A_TX;
              end else begin
                rsp_ok_q     <= 1'b0;
                rsp_status_q <= DP_AUX_DEFER;
                state_q      <= A_DONE;
              end
            end
          end

          A_DONE: state_q <= A_IDLE;
          default: state_q <= A_IDLE;
        endcase
      end
    end

    // ---------------------------------------------------------------
    // H-PT1 Domain A: HPD 8-cycle shift-register debounce (<= 5.0 FO4)
    // H-PT1 Domain B: Short-pulse IRQ window with pre-decoded irq_exp_q (<= 7.0 FO4)
    // ---------------------------------------------------------------
    localparam int unsigned HPD_IRQ_WIN = 48;

    logic        hpd_conn_q;
    logic [7:0]  hpd_sr_q;
    logic        hpd_prev_q;
    logic        irq_pend_q, irq_exp_q;
    logic [5:0]  irq_win_q;

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        hpd_sr_q   <= 8'h55;
        hpd_conn_q <= 1'b0;
        hpd_prev_q <= 1'b1;
      end else begin
        hpd_prev_q <= hpd_i;
        hpd_sr_q   <= {hpd_sr_q[6:0], hpd_i};
        if (&{hpd_sr_q, hpd_i})       hpd_conn_q <= 1'b1;
        else if (~|{hpd_sr_q, hpd_i}) hpd_conn_q <= 1'b0;
      end
    end

    wire irq_arm_w = hpd_conn_q & ~hpd_i & hpd_prev_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        irq_pend_q <= 1'b0;
        irq_exp_q  <= 1'b0;
        irq_win_q  <= '0;
        hpd_irq_o  <= 1'b0;
      end else begin
        hpd_irq_o <= irq_pend_q & ~irq_arm_w & hpd_i;
        if (irq_arm_w) begin
          irq_pend_q <= 1'b1;
          irq_exp_q  <= 1'b0;
          irq_win_q  <= HPD_IRQ_WIN[5:0];
        end else if (irq_pend_q) begin
          if (hpd_i | irq_exp_q) begin
            irq_pend_q <= 1'b0;
            irq_exp_q  <= 1'b0;
          end else begin
            irq_win_q <= irq_win_q - 6'd1;
            irq_exp_q <= (irq_win_q == 6'd1);
          end
        end
      end
    end

    assign hpd_connected_o = hpd_conn_q;

  end
endmodule
