// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Frame-level two-input byte-stream arbiter. Inputs must present sof on the
// first beat of every frame and eof on the final beat. Once a frame is
// selected the arbiter remains with that input until its eof handshake, so
// bytes from independent MAC transmitters can never interleave on the wire.
// The turn bit alternates priority when both inputs are waiting.

module g6lc_net_frame_mux (
  input  logic       clk_i,
  input  logic       rst_ni,

  input  logic       a_valid_i,
  output logic       a_ready_o,
  input  logic [7:0] a_data_i,
  input  logic       a_sof_i,
  input  logic       a_eof_i,

  input  logic       b_valid_i,
  output logic       b_ready_o,
  input  logic [7:0] b_data_i,
  input  logic       b_sof_i,
  input  logic       b_eof_i,

  output logic       m_valid_o,
  input  logic       m_ready_i,
  output logic [7:0] m_data_o,
  output logic       m_sof_o,
  output logic       m_eof_o
);

  typedef enum logic [1:0] {ST_IDLE, ST_A, ST_B} state_e;
  state_e state_q;
  logic turn_q;
  logic choose_a, choose_b;

  assign choose_a = state_q == ST_IDLE && a_valid_i && a_sof_i &&
                    (!(b_valid_i && b_sof_i) || !turn_q);
  assign choose_b = state_q == ST_IDLE && b_valid_i && b_sof_i && !choose_a;

  always_comb begin
    logic m_valid, m_sof, m_eof, a_ready, b_ready;
    logic [7:0] m_data;

    m_valid = 1'b0;
    m_data = 8'h00;
    m_sof = 1'b0;
    m_eof = 1'b0;
    a_ready = 1'b0;
    b_ready = 1'b0;

    if (state_q == ST_A || choose_a) begin
      m_valid = a_valid_i;
      m_data = a_data_i;
      m_sof = a_sof_i;
      m_eof = a_eof_i;
      a_ready = m_ready_i;
    end else if (state_q == ST_B || choose_b) begin
      m_valid = b_valid_i;
      m_data = b_data_i;
      m_sof = b_sof_i;
      m_eof = b_eof_i;
      b_ready = m_ready_i;
    end

    m_valid_o = m_valid;
    m_data_o = m_data;
    m_sof_o = m_sof;
    m_eof_o = m_eof;
    a_ready_o = a_ready;
    b_ready_o = b_ready;
  end

  wire a_fire = a_valid_i && a_ready_o;
  wire b_fire = b_valid_i && b_ready_o;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= ST_IDLE;
      turn_q <= 1'b0;
    end else begin
      unique case (state_q)
        ST_IDLE: begin
          if (choose_a && a_fire && !a_eof_i) state_q <= ST_A;
          else if (choose_b && b_fire && !b_eof_i) state_q <= ST_B;
          else if (choose_a && a_fire && a_eof_i) turn_q <= ~turn_q;
          else if (choose_b && b_fire && b_eof_i) turn_q <= ~turn_q;
        end
        ST_A: begin
          if (a_fire && a_eof_i) begin
            state_q <= ST_IDLE;
            turn_q <= ~turn_q;
          end
        end
        ST_B: begin
          if (b_fire && b_eof_i) begin
            state_q <= ST_IDLE;
            turn_q <= ~turn_q;
          end
        end
        default: state_q <= ST_IDLE;
      endcase
    end
  end

endmodule
