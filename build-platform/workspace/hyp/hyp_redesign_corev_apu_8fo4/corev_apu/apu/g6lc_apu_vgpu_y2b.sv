// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// y = 2 blend for x = 0..7. t = y - 1/2, so y = 2 is halfway between
// row 1 and row 2. Both taps sit in beat 0. x = 0 and x = 1 must
// reproduce the stored y = 1 samples from the row-1 texels. Round half
// up per byte. y other than 2, and x above 7, record nothing. TEX is
// not executed.

// Row2Blend (y2b): y = 2 blend for x = 0..7, row 1 and row 2.
module g6lc_apu_vgpu_y2b
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  apu_vgpu_bcp_t bcp_i,
  input  apu_vgpu_sbk_t sbk_i,
  input  apu_vgpu_tbn_t tbn_i,
  input  apu_vgpu_ss_t ss_i,
  input  apu_vgpu_lnr_t lnr_i,
  input  apu_vgpu_spx_t spx_i,
  input  apu_vgpu_vlr_t vlr_i,
  input  apu_vgpu_vbr_t vbr_i,
  input  apu_vgpu_vsx_t vsx_i,
  input  logic [15:0] x_i,
  input  logic [15:0] y_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_y2b_cpl_t cpl_o,
  output apu_vgpu_y2b_t y2b_o,
  output logic rd_valid_o,
  input  logic rd_ready_i,
  output logic [63:0] rd_addr_o,
  output logic [31:0] rd_len_o,
  input  logic rd_rsp_valid_i,
  output logic rd_rsp_ready_o,
  input  logic rd_rsp_ok_i,
  input  logic [63:0] rd_rsp_addr_i,
  input  logic [31:0] rd_rsp_len_i,
  input  logic [APU_VGPU_BEAT_BYTES*8-1:0] rd_rsp_data_i
);
  function automatic logic [31:0] lane(
    input logic [2:0] sel,
    input logic [255:0] data
  );
    unique case (sel)
      3'd0: lane = data[31:0];
      3'd1: lane = data[63:32];
      3'd2: lane = data[95:64];
      3'd3: lane = data[127:96];
      3'd4: lane = data[159:128];
      3'd5: lane = data[191:160];
      3'd6: lane = data[223:192];
      default: lane = data[255:224];
    endcase
  endfunction

  function automatic logic [7:0] avg(input logic [7:0] a, input logic [7:0] b);
    avg = 8'((9'(a) + 9'(b) + 9'd1) >> 1);
  endfunction

  function automatic logic [31:0] mix(input logic [31:0] a, input logic [31:0] b);
    mix = {avg(a[31:24], b[31:24]), avg(a[23:16], b[23:16]),
           avg(a[15:8], b[15:8]), avg(a[7:0], b[7:0])};
  endfunction

  function automatic logic [63:0] row_addr(input logic second);
    logic [63:0] row;
    row = 64'(APU_VGPU_SCAN_ROW_BYTES);
    row_addr = {32'h0, sbk_i.addr} + row + (second ? row : 64'd0);
  endfunction

  if (!Enable) begin : gen_off
    assign req_ready_o = 1'b0;
    assign cpl_valid_o = 1'b0;
    assign cpl_o = '0;
    assign y2b_o = '0;
    assign rd_valid_o = 1'b0;
    assign rd_addr_o = '0;
    assign rd_len_o = '0;
    assign rd_rsp_ready_o = 1'b0;
    logic unused_req;
    assign unused_req = clk_i | rst_ni | req_valid_i | cpl_ready_i | rd_ready_i |
                        rd_rsp_valid_i | rd_rsp_ok_i | (|bcp_i) | (|sbk_i) |
                        (|tbn_i) | (|ss_i) | (|lnr_i) | (|spx_i) | (|vlr_i) |
                        (|vbr_i) | (|vsx_i) | (|x_i) | (|y_i) | (|rd_rsp_addr_i) |
                        (|rd_rsp_len_i) | (|rd_rsp_data_i);
  end else begin : gen_on
    typedef enum logic [2:0] { Idle, Issue, WaitRsp, Commit, Done } state_e;
    state_e state_q;
    apu_vgpu_y2b_cpl_t cpl_q;
    apu_vgpu_y2b_t y2b_q;
    logic [2:0] x_q, t0_q, t1_q;
    logic row_q, r0_checked_q;
    logic [31:0] r_a_q, r_b_q, top_q;
    logic [63:0] addr_q;
    logic bad_q, armed_q;

    assign rd_valid_o     = (state_q == Issue);
    assign rd_addr_o      = addr_q;
    assign rd_len_o       = 32'(APU_VGPU_BEAT_BYTES);
    assign rd_rsp_ready_o = (state_q == WaitRsp);
    assign req_ready_o    = (state_q == Idle) && rst_ni;
    assign cpl_valid_o    = (state_q == Done);
    assign cpl_o          = cpl_valid_o ? cpl_q : apu_vgpu_y2b_cpl_t'('0);
    assign y2b_o          = y2b_q;

    wire [2:0] c1_t0  = (x_i == 16'd0) ? 3'd0 : (x_i[2:0] - 3'd1);
    wire [2:0] c1_t1  = x_i[2:0];
    wire idle_empty_w = ((!bcp_i.valid || !sbk_i.valid) || (!tbn_i.valid || !ss_i.valid)) || ((!lnr_i.valid || !spx_i.valid) || (!vlr_i.valid || (!vbr_i.valid || !vsx_i.valid)));
    wire idle_bad_w   = (((y_i != 16'd2 || x_i > 16'd7) || (bcp_i.beats != APU_VGPU_SCAN_BAND_BEATS || (bcp_i.bytes != APU_VGPU_SCAN_BAND_BYTES || bcp_i.word != lnr_i.origin))) || ((lnr_i.origin == lnr_i.neighbor || vlr_i.at0 == vlr_i.at1) || (vlr_i.at0 == lnr_i.origin || (vlr_i.at1 == lnr_i.neighbor || vbr_i.word == vlr_i.at0)))) || (((vsx_i.word == spx_i.word || sbk_i.resource_id != APU_VIRGL_RES_SCAN) || (sbk_i.length != APU_VGPU_SCAN_BYTES || (sbk_i.addr == 32'h0 || sbk_i.addr[1:0] != 2'b00))) || ((tbn_i.resource_id != APU_VIRGL_RES_SCAN || tbn_i.view != APU_VIRGL_SV_HANDLE) || (tbn_i.sampler != APU_VIRGL_SS_HANDLE || (ss_i.handle != APU_VIRGL_SS_HANDLE || ss_i.s0 != APU_VIRGL_SSTATE_S0))));
    wire rsp_bad_w    = !rd_rsp_ok_i ||
                        ((rd_rsp_addr_i[63:32] != addr_q[63:32]) || (rd_rsp_addr_i[31:0] != addr_q[31:0])) ||
                        (rd_rsp_len_i != 32'(APU_VGPU_BEAT_BYTES));
    wire [31:0] l0_w  = lane(t0_q, rd_rsp_data_i);
    wire [31:0] l1_w  = lane(t1_q, rd_rsp_data_i);
    wire [31:0] g_m0_a = r_a_q;
    wire [31:0] g_m0_b = r_b_q;
    logic [31:0] horiz_q_w;
    for (genvar gk = 0; gk < 4; gk++) begin : g_m0
      wire [9:0] s_w = {1'b0, g_m0_a[gk*8 +: 8], 1'b1} + {1'b0, g_m0_b[gk*8 +: 8], 1'b1};
      assign horiz_q_w[gk*8 +: 8] = s_w[9:2];
    end
    wire [31:0] r0_pin_lhs_w = (x_q == 3'd0) ? lnr_i.origin : lnr_i.neighbor;
    wire [31:0] g_m1_a = r0_pin_lhs_w;
    wire [31:0] g_m1_b = top_q;
    logic [31:0] r0_pin_mix_w;
    for (genvar gk = 0; gk < 4; gk++) begin : g_m1
      wire [9:0] s_w = {1'b0, g_m1_a[gk*8 +: 8], 1'b1} + {1'b0, g_m1_b[gk*8 +: 8], 1'b1};
      assign r0_pin_mix_w[gk*8 +: 8] = s_w[9:2];
    end
    wire r0_pin_bad_w = ((x_q == 3'd0) && (r0_pin_mix_w != vlr_i.at0)) ||
                        ((x_q == 3'd1) && (r0_pin_mix_w != vlr_i.at1));
    wire [31:0] g_m2_a = top_q;
    wire [31:0] g_m2_b = horiz_q_w;
    logic [31:0] y2b_got_w;
    for (genvar gk = 0; gk < 4; gk++) begin : g_m2
      wire [9:0] s_w = {1'b0, g_m2_a[gk*8 +: 8], 1'b1} + {1'b0, g_m2_b[gk*8 +: 8], 1'b1};
      assign y2b_got_w[gk*8 +: 8] = s_w[9:2];
    end
    wire commit_fail_w = bad_q || (r0_checked_q && r0_pin_bad_w);

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q      <= Idle;
        cpl_q        <= '0;
        y2b_q        <= '0;
        x_q          <= '0;
        t0_q         <= '0;
        t1_q         <= '0;
        row_q        <= 1'b0;
        r0_checked_q <= 1'b0;
        r_a_q        <= '0;
        r_b_q        <= '0;
        top_q        <= '0;
        addr_q       <= '0;
        bad_q        <= 1'b0;
        armed_q      <= 1'b0;
      end else unique case (state_q)
        Idle: if (req_valid_i) begin
          unique casez ({idle_empty_w, idle_bad_w})
            2'b1?: begin cpl_q.status <= APU_VGPU_Y2B_EMPTY; state_q <= Done; end
            2'b01: begin cpl_q.status <= APU_VGPU_Y2B_FAULT; state_q <= Done; end
            default: begin
              x_q          <= x_i[2:0];
              t0_q         <= c1_t0;
              t1_q         <= c1_t1;
              row_q        <= 1'b0;
              r0_checked_q <= 1'b0;
              top_q        <= '0;
              addr_q       <= {32'h0, sbk_i.addr} + 64'(APU_VGPU_SCAN_ROW_BYTES);
              bad_q        <= 1'b0;
              state_q      <= Issue;
            end
          endcase
        end
        Issue: begin
          if (row_q && !r0_checked_q) begin
            top_q        <= horiz_q_w;
            r0_checked_q <= 1'b1;
          end
          if (rd_ready_i) state_q <= WaitRsp;
        end
        WaitRsp: if (rd_rsp_valid_i) begin
          if (rsp_bad_w) begin
            bad_q   <= 1'b1;
            state_q <= Commit;
          end else begin
            r_a_q <= l0_w;
            r_b_q <= l1_w;
            if (!row_q) begin
              row_q   <= 1'b1;
              addr_q  <= {32'h0, sbk_i.addr} + 64'(2 * APU_VGPU_SCAN_ROW_BYTES);
              state_q <= Issue;
            end else begin
              state_q <= Commit;
            end
          end
        end
        Commit: begin
          if (commit_fail_w) begin
            cpl_q.status <= APU_VGPU_Y2B_FAULT;
          end else begin
            y2b_q.valid  <= 1'b1;
            y2b_q.x      <= x_q;
            y2b_q.word   <= y2b_got_w;
            cpl_q.status <= APU_VGPU_Y2B_OK;
          end
          state_q <= Done;
        end
        Done: begin
          if (!armed_q) armed_q <= 1'b1;
          else if (cpl_ready_i) begin
            armed_q <= 1'b0;
            state_q <= Idle;
          end
        end
        default: state_q <= Idle;
      endcase
    end

    `ifndef SYNTHESIS
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      cpl_valid_o && !cpl_ready_i |=> cpl_valid_o && $stable(cpl_o));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      cpl_valid_o |-> !req_ready_o);
    `endif
  end
endmodule

// Row2Blend (y2b) enable-0 fixture: y = 2 blend for x = 0..7, row 1 and row 2.
module g6lc_apu_vgpu_y2b_fixture
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  apu_vgpu_bcp_t bcp_i,
  input  apu_vgpu_sbk_t sbk_i,
  input  apu_vgpu_tbn_t tbn_i,
  input  apu_vgpu_ss_t ss_i,
  input  apu_vgpu_lnr_t lnr_i,
  input  apu_vgpu_spx_t spx_i,
  input  apu_vgpu_vlr_t vlr_i,
  input  apu_vgpu_vbr_t vbr_i,
  input  apu_vgpu_vsx_t vsx_i,
  input  logic [15:0] x_i,
  input  logic [15:0] y_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_y2b_cpl_t cpl_o,
  output apu_vgpu_y2b_t y2b_o,
  output logic rd_valid_o,
  input  logic rd_ready_i,
  output logic [63:0] rd_addr_o,
  output logic [31:0] rd_len_o,
  input  logic rd_rsp_valid_i,
  output logic rd_rsp_ready_o,
  input  logic rd_rsp_ok_i,
  input  logic [63:0] rd_rsp_addr_i,
  input  logic [31:0] rd_rsp_len_i,
  input  logic [APU_VGPU_BEAT_BYTES*8-1:0] rd_rsp_data_i
);
  g6lc_apu_vgpu_y2b #(.Enable(Enable)) i_dut (.*);
endmodule
