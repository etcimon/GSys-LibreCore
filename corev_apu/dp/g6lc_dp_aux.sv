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
    logic [7:0]        retry_cnt_q;
    logic [15:0]       timeout_cnt_q;
    // Command latch
    logic              cmd_write_q;
    logic [19:0]       cmd_addr_q;
    logic [7:0]        cmd_wdata_q;
    // Response latch
    logic              rsp_ok_q;
    logic [3:0]        rsp_status_q;

    localparam int unsigned REQ_LEN_READ  = 4;
    localparam int unsigned REQ_LEN_WRITE = 5;
    localparam int unsigned RX_BYTE0      = 0;

    // Request byte for the current TX index (combinational).
    function automatic logic [7:0] req_byte(input int unsigned idx);
      if (!cmd_write_q) begin
        case (idx)
          0:       return {DP_AUX_NATIVE_READ, cmd_addr_q[19:16]};
          1:       return cmd_addr_q[15:8];
          2:       return cmd_addr_q[7:0];
          default: return 8'h00;             // len-1 = 0 (one byte)
        endcase
      end else begin
        case (idx)
          0:       return {DP_AUX_NATIVE_WRITE, cmd_addr_q[19:16]};
          1:       return cmd_addr_q[15:8];
          2:       return cmd_addr_q[7:0];
          3:       return 8'h00;             // len-1 = 0 (one byte)
          default: return cmd_wdata_q;
        endcase
      end
    endfunction

    wire int unsigned req_len = cmd_write_q ? REQ_LEN_WRITE : REQ_LEN_READ;

    assign cmd_ready_o    = (state_q == A_IDLE);
    assign aux_tx_valid_o = (state_q == A_TX);
    assign aux_tx_data_o  = req_byte(tx_idx_q);
    assign aux_tx_last_o  = (state_q == A_TX) &&
                            (tx_idx_q == req_len - 1);

    assign rsp_valid_o  = (state_q == A_DONE);
    assign rsp_ok_o     = rsp_ok_q;
    assign rsp_status_o = rsp_status_q;
    assign rsp_rdata_o  = rsp_rdata_q;

    wire tx_beat   = aux_tx_valid_o && aux_tx_ready_i;
    wire rx_beat   = aux_rx_valid_i;
    wire rx_finish = rx_beat && aux_rx_last_i;
    // Reply command for the byte stream in flight: byte 0 carries it; a
    // second byte (read data) reuses the value latched on byte 0. Reading
    // the live aux_rx_data_i here avoids the NBA race on rsp_cmd_q.
    wire [3:0] rx_cmd_eff = (rx_idx_q == RX_BYTE0) ? aux_rx_data_i[7:4]
                                                 : rsp_cmd_q;

    // RX timeout -> resend while retries last (DEFER replies are handled
    // by the rx_finish decode below, not here).
    wire do_retry = (state_q == A_RX) && (timeout_cnt_q >= TimeoutCycles);

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q       <= A_IDLE;
        tx_idx_q      <= '0;
        rx_idx_q      <= '0;
        rsp_cmd_q     <= '0;
        rsp_rdata_q   <= '0;
        retry_cnt_q   <= '0;
        timeout_cnt_q <= '0;
        cmd_write_q   <= 1'b0;
        cmd_addr_q    <= '0;
        cmd_wdata_q   <= '0;
        rsp_ok_q      <= 1'b0;
        rsp_status_q  <= '0;
      end else begin
        case (state_q)
          A_IDLE: begin
            timeout_cnt_q <= '0;
            rx_idx_q      <= '0;
            if (cmd_valid_i && cmd_ready_o) begin
              cmd_write_q <= cmd_write_i;
              cmd_addr_q  <= cmd_addr_i;
              cmd_wdata_q <= cmd_wdata_i;
              tx_idx_q    <= '0;
              retry_cnt_q <= '0;
              state_q     <= A_TX;
            end
          end

          A_TX: begin
            if (tx_beat) begin
              if (tx_idx_q == req_len - 1) begin
                tx_idx_q      <= '0;
                rx_idx_q      <= '0;
                rsp_cmd_q     <= '0;
                rsp_rdata_q   <= '0;
                timeout_cnt_q <= '0;
                state_q       <= A_RX;
              end else begin
                tx_idx_q <= tx_idx_q + 3'd1;
              end
            end
          end

          A_RX: begin
            if (rx_beat) begin
              timeout_cnt_q <= '0;
              if (rx_idx_q == RX_BYTE0) rsp_cmd_q <= aux_rx_data_i[7:4];
              else                      rsp_rdata_q <= aux_rx_data_i;
              rx_idx_q <= rx_idx_q + 2'd1;
            end else begin
              timeout_cnt_q <= timeout_cnt_q + 16'd1;
            end
            if (rx_finish) begin
              // Latch the reply command when this is the status byte so a
              // following data byte (read ACK) sees it via rsp_cmd_q.
              if (rx_idx_q == RX_BYTE0) rsp_cmd_q <= aux_rx_data_i[7:4];
              case (rx_cmd_eff)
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
                  if (retry_cnt_q < (MaxRetries - 1)) begin
                    retry_cnt_q <= retry_cnt_q + 8'd1;
                    tx_idx_q    <= '0;
                    rx_idx_q    <= '0;
                    state_q     <= A_TX;
                  end else begin
                    rsp_ok_q     <= 1'b0;
                    rsp_status_q <= DP_AUX_DEFER;
                    state_q      <= A_DONE;
                  end
                end
                default: begin
                  // Unknown reply command: treat as a failed transaction.
                  rsp_ok_q     <= 1'b0;
                  rsp_status_q <= rx_cmd_eff;
                  state_q      <= A_DONE;
                end
              endcase
            end else if (do_retry) begin
              // RX timeout: resend while retries last.
              if (retry_cnt_q < (MaxRetries - 1)) begin
                retry_cnt_q <= retry_cnt_q + 8'd1;
                tx_idx_q    <= '0;
                rx_idx_q    <= '0;
                timeout_cnt_q <= '0;
                state_q     <= A_TX;
              end else begin
                rsp_ok_q     <= 1'b0;
                rsp_status_q <= DP_AUX_DEFER;
                state_q      <= A_DONE;
              end
            end
          end

          A_DONE: begin
            if (state_q == A_DONE) state_q <= A_IDLE;
          end

          default: state_q <= A_IDLE;
        endcase
      end
    end

    // ---------------------------------------------------------------
    // HPD debounce (active-low) + short-pulse IRQ
    // ---------------------------------------------------------------
    localparam int unsigned HPD_DEBOUNCE = 8;
    localparam int unsigned HPD_IRQ_WIN  = 48;

    logic        hpd_conn_q;
    logic [7:0]  hp_lo_cnt_q, hp_hi_cnt_q;
    logic        hpd_prev_q;
    logic        irq_pend_q;
    logic [5:0]  irq_win_q;

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        hp_lo_cnt_q  <= '0;
        hp_hi_cnt_q  <= '0;
        hpd_conn_q   <= 1'b0;
        hpd_prev_q   <= 1'b1;
        irq_pend_q   <= 1'b0;
        irq_win_q    <= '0;
        hpd_irq_o    <= 1'b0;
      end else begin
        hpd_prev_q <= hpd_i;
        hpd_irq_o  <= 1'b0;
        if (hpd_i == 1'b0) begin
          if (hp_lo_cnt_q != 8'hFF) hp_lo_cnt_q <= hp_lo_cnt_q + 8'd1;
          hp_hi_cnt_q <= '0;
        end else begin
          if (hp_hi_cnt_q != 8'hFF) hp_hi_cnt_q <= hp_hi_cnt_q + 8'd1;
          hp_lo_cnt_q <= '0;
        end
        // HPD idles high while a display is connected; the sink pulls the
        // line low to signal. Sustained low is a disconnect.
        if (!hpd_conn_q && (hp_hi_cnt_q >= HPD_DEBOUNCE)) hpd_conn_q <= 1'b1;
        else if (hpd_conn_q && (hp_lo_cnt_q >= HPD_DEBOUNCE)) hpd_conn_q <= 1'b0;

        // Short low pulse while connected -> one-cycle IRQ on release.
        if (hpd_conn_q && (hpd_i == 1'b0) && (hpd_prev_q == 1'b1)) begin
          irq_pend_q <= 1'b1;
          irq_win_q  <= HPD_IRQ_WIN[5:0];
        end else if (irq_pend_q) begin
          if (hpd_i == 1'b1) begin
            hpd_irq_o  <= 1'b1;
            irq_pend_q <= 1'b0;
          end else if (irq_win_q == 6'd0) begin
            irq_pend_q <= 1'b0;   // pulse ran long: a disconnect, not IRQ
          end else begin
            irq_win_q <= irq_win_q - 6'd1;
          end
        end
      end
    end

    assign hpd_connected_o = hpd_conn_q;

  end
endmodule
