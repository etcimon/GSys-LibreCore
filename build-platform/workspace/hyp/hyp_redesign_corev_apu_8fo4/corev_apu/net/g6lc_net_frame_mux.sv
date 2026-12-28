// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Frame-level two-input byte-stream arbiter.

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
  logic   turn_q;

  // A38 + Boolean absorption: parallel mutually-exclusive `sel_a` / `sel_b`
  // (zero `choose_a -> choose_b` chaining, independent continuous assigns per port!).
  wire is_idle   = (state_q == ST_IDLE);
  wire a_req_sof = a_valid_i && a_sof_i;
  wire b_req_sof = b_valid_i && b_sof_i;
  wire choose_a  = is_idle && a_req_sof && (!b_req_sof || !turn_q);
  wire choose_b  = is_idle && b_req_sof && (!a_req_sof ||  turn_q);
  wire sel_a     = (state_q == ST_A) || choose_a;
  wire sel_b     = (state_q == ST_B) || choose_b;

  assign m_valid_o = (sel_a && a_valid_i) || (sel_b && b_valid_i);
  assign m_sof_o   = (sel_a && a_sof_i)   || (sel_b && b_sof_i);
  assign m_eof_o   = (sel_a && a_eof_i)   || (sel_b && b_eof_i);
  assign a_ready_o = sel_a && m_ready_i;
  assign b_ready_o = sel_b && m_ready_i;

  logic sa_d, sb_d;
  assign sa_d     = sel_a;
  assign sb_d     = sel_b;
  assign m_data_o = ({8{sa_d}} & a_data_i) | ({8{sb_d}} & b_data_i);

  wire a_fire_eof = sel_a && a_valid_i && m_ready_i &&  a_eof_i;
  wire b_fire_eof = sel_b && b_valid_i && m_ready_i &&  b_eof_i;
  wire a_lock_in  = choose_a && m_ready_i && !a_eof_i;
  wire b_lock_in  = choose_b && m_ready_i && !b_eof_i;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_state
    if (!rst_ni) begin
      state_q <= ST_IDLE;
      turn_q  <= 1'b0;
    end else begin
      if (a_fire_eof || b_fire_eof) turn_q <= ~turn_q;
      unique case (state_q)
        ST_IDLE: if (a_lock_in) state_q <= ST_A;
                 else if (b_lock_in) state_q <= ST_B;
        ST_A:    if (a_fire_eof) state_q <= ST_IDLE;
        ST_B:    if (b_fire_eof) state_q <= ST_IDLE;
        default: state_q <= ST_IDLE;
      endcase
    end
  end

endmodule
