// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// Untrusted word-port bound for a reserved-media layout. The trusted
// maintenance port bypasses this guard; it is not selectable by user traffic.
// Flush ownership is independent and must be drained by the enclosing owner.
module g6lc_storamic_store_guard (
  input logic clk_i, rst_ni,
  input logic enable_i,
  input logic [63:0] capacity_bytes_i,
  output logic idle_o, refuse_event_o,
  output logic [2:0] phase_o,
  input logic st_req_i,
  output logic st_gnt_o,
  input logic st_we_i,
  input logic [63:0] st_addr_i, st_wdata_i,
  input logic [7:0] st_be_i,
  output logic st_rvalid_o,
  output logic [63:0] st_rdata_o,
  output logic st_error_o,
  output logic down_req_o,
  input logic down_gnt_i,
  output logic down_we_o,
  output logic [63:0] down_addr_o, down_wdata_o,
  output logic [7:0] down_be_o,
  input logic down_rvalid_i,
  input logic [63:0] down_rdata_i,
  input logic down_error_i
);
  typedef enum logic [2:0] {GIdle, GCheckHi, GCheckLo, GOffer, GWait, GResponse} state_e;

  // H-PT1 lifecycle domain split: narrow FSM vs cold captured request vs response payload.
  state_e      state_q, state_d;
  logic        enabled_q, write_word_q, error_q, error_d, refuse_q, refuse_d;
  logic [63:0] addr_q, data_q, response_data_q;
  logic [60:0] words_q;
  logic [7:0]  be_q;

  wire gnt_w = (state_q == GIdle) && st_req_i && !down_rvalid_i;
  assign idle_o         = (state_q == GIdle) && !st_req_i;
  assign st_gnt_o       = gnt_w;
  assign st_rvalid_o    = (state_q == GResponse);
  assign st_rdata_o     = response_data_q;
  assign st_error_o     = error_q;
  assign down_req_o     = (state_q == GOffer);
  assign down_we_o      = write_word_q;
  assign down_addr_o    = addr_q;
  assign down_wdata_o   = data_q;
  assign down_be_o      = be_q;
  assign refuse_event_o = refuse_q;
  assign phase_o        = state_q;

  // Split 32-bit GCheckHi and 29-bit GCheckLo compares into 16-bit hi/lo halves (<6 FO4).
  wire hi_top_gt = (addr_q[63:48] >  words_q[60:45]);
  wire hi_top_eq = (addr_q[63:48] == words_q[60:45]);
  wire hi_bot_gt = (addr_q[47:32] >  words_q[44:29]);
  wire hi_bot_eq = (addr_q[47:32] == words_q[44:29]);
  wire hi_gt_w   = hi_top_gt || (hi_top_eq && hi_bot_gt);
  wire hi_eq_w   = hi_top_eq && hi_bot_eq;

  wire lo_top_lt = (addr_q[31:18] <  words_q[28:15]);
  wire lo_top_eq = (addr_q[31:18] == words_q[28:15]);
  wire lo_bot_lt = (addr_q[17:3]  <  words_q[14:0]);
  wire lo_lt_w   = lo_top_lt || (lo_top_eq && lo_bot_lt);

  always_comb begin : p_fsm
    state_d  = state_q;
    error_d  = error_q;
    refuse_d = 1'b0;
    unique case (state_q)
      GIdle: if (gnt_w) begin
        error_d = 1'b0;
        state_d = GCheckHi;
      end
      GCheckHi: begin
        if (!enabled_q || (addr_q[2:0] != 3'b000) || hi_gt_w) begin
          error_d = 1'b1; refuse_d = 1'b1; state_d = GResponse;
        end else if (!hi_eq_w) begin
          state_d = GOffer;
        end else begin
          state_d = GCheckLo;
        end
      end
      GCheckLo: begin
        if (lo_lt_w) state_d = GOffer;
        else begin error_d = 1'b1; refuse_d = 1'b1; state_d = GResponse; end
      end
      GOffer:    if (down_gnt_i)    state_d = GWait;
      GWait:     if (down_rvalid_i) begin error_d = down_error_i; state_d = GResponse; end
      GResponse: state_d = GIdle;
      default:   begin error_d = 1'b1; refuse_d = 1'b1; state_d = GResponse; end
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ctrl_ff
    if (!rst_ni) begin
      state_q  <= GIdle;
      error_q  <= 1'b0;
      refuse_q <= 1'b0;
    end else begin
      state_q  <= state_d;
      error_q  <= error_d;
      refuse_q <= refuse_d;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_req_meta_ff
    if (!rst_ni) begin
      enabled_q    <= 1'b0;
      write_word_q <= 1'b0;
      be_q         <= '0;
    end else if (gnt_w) begin
      enabled_q    <= enable_i;
      write_word_q <= st_we_i;
      be_q         <= st_be_i;
    end
  end

  for (genvar b = 0; b < 8; b++) begin : gen_req_bytes
    logic g_b, clr_b, cap_b;
    assign g_b   = gnt_w;
    assign clr_b = gnt_w || ((state_q == GWait) && down_rvalid_i && down_error_i);
    assign cap_b = (state_q == GWait) && down_rvalid_i && !down_error_i;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ad_b
      if (!rst_ni) begin
        addr_q[b*8 +: 8] <= '0;
        data_q[b*8 +: 8] <= '0;
      end else if (g_b) begin
        addr_q[b*8 +: 8] <= st_addr_i[b*8 +: 8];
        data_q[b*8 +: 8] <= st_wdata_i[b*8 +: 8];
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rsp_b
      if (!rst_ni)    response_data_q[b*8 +: 8] <= '0;
      else if (clr_b) response_data_q[b*8 +: 8] <= '0;
      else if (cap_b) response_data_q[b*8 +: 8] <= down_rdata_i[b*8 +: 8];
    end
  end

  for (genvar b = 0; b < 8; b++) begin : gen_words_bytes
    localparam int unsigned LO = b * 8;
    localparam int unsigned HI = ((LO + 7) < 61) ? (LO + 7) : 60;
    logic g_b;
    assign g_b = gnt_w;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_wd_b
      if (!rst_ni)  words_q[HI:LO] <= '0;
      else if (g_b) words_q[HI:LO] <= capacity_bytes_i[HI+3:LO+3];
    end
  end
endmodule
