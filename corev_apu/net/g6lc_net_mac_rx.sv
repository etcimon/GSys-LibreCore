// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Streaming byte-wide Ethernet receive frame checker. Input is a byte stream
// including preamble and SFD. Output is the frame without preamble/SFD/FCS.
// The final byte carries error status. The implementation uses a four-byte
// trailing window so payload bytes are emitted only after they are known not
// to be part of the received FCS.

module g6lc_net_mac_rx #(
    parameter integer MaxFrameBytes = 1518
) (
    input  logic       clk_i,
    input  logic       rst_ni,

    input  logic       s_valid_i,
    output logic       s_ready_o,
    input  logic [7:0] s_data_i,
    input  logic       s_last_i,

    output logic       m_valid_o,
    input  logic       m_ready_i,
    output logic [7:0] m_data_o,
    output logic       m_last_o,
    output logic       m_error_o,
    output logic [15:0] m_len_o
);

  typedef enum logic [1:0] {ST_SEARCH, ST_PREAMBLE, ST_CAPTURE} state_e;

  state_e state_q;
  logic [7:0] win0_q, win1_q, win2_q, win3_q;
  logic [15:0] total_q;
  logic [15:0] out_len_q;
  logic [31:0] crc_q;

  function automatic logic [31:0] next_crc8(input logic [31:0] crc,
                                            input logic [7:0] data);
    logic [31:0] c;
    logic fb;
    begin
      c = crc;
      for (int i = 0; i < 8; i++) begin
        fb = c[0] ^ data[i];
        c  = {1'b0, c[31:1]};
        if (fb) c = c ^ 32'hEDB8_8320;
      end
      return c;
    end
  endfunction

  logic emit;
  logic [31:0] crc_next;
  logic [31:0] rx_fcs;
  logic [15:0] total_next;
  logic crc_bad, len_bad;

  assign total_next = total_q + 16'd1;
  assign emit       = (state_q == ST_CAPTURE) && s_valid_i && (total_next >= 16'd5);
  assign crc_next   = next_crc8(crc_q, win0_q);
  assign rx_fcs     = {s_data_i, win3_q, win2_q, win1_q};
  assign crc_bad    = (rx_fcs != ~crc_next);
  assign len_bad    = ((total_next - 16'd4) < 16'd60) ||
                      ((total_next - 16'd4) > MaxFrameBytes[15:0]);

  assign m_valid_o = emit;
  assign m_data_o  = win0_q;
  assign m_last_o  = emit && s_last_i;
  assign m_error_o = crc_bad || len_bad;
  assign m_len_o   = out_len_q + (emit ? 16'd1 : 16'd0);
  assign s_ready_o = (state_q != ST_CAPTURE) || !emit || m_ready_i;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q   <= ST_SEARCH;
      win0_q    <= 8'h00;
      win1_q    <= 8'h00;
      win2_q    <= 8'h00;
      win3_q    <= 8'h00;
      total_q   <= 16'd0;
      out_len_q <= 16'd0;
      crc_q     <= 32'hFFFF_FFFF;
    end else if (s_valid_i && s_ready_o) begin
      unique case (state_q)
        ST_SEARCH: begin
          if (s_data_i == 8'h55) state_q <= ST_PREAMBLE;
        end
        ST_PREAMBLE: begin
          if (s_data_i == 8'hD5) begin
            state_q   <= ST_CAPTURE;
            total_q   <= 16'd0;
            out_len_q <= 16'd0;
            crc_q     <= 32'hFFFF_FFFF;
          end else if (s_data_i != 8'h55) begin
            state_q <= ST_SEARCH;
          end
        end
        ST_CAPTURE: begin
          if (emit) begin
            crc_q     <= crc_next;
            out_len_q <= out_len_q + 16'd1;
          end
          win0_q <= win1_q;
          win1_q <= win2_q;
          win2_q <= win3_q;
          win3_q <= s_data_i;
          total_q <= total_next;
          if (s_last_i) state_q <= ST_SEARCH;
        end
        default: state_q <= ST_SEARCH;
      endcase
    end
  end

endmodule
