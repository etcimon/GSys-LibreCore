// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// Row-0 blend for x = 0..15. s = x - 1/2. x = 8 spans beat 0 and beat
// 1: texel 7 then texel 8. Same half blend, round half up per byte.
// x = 0 and x = 1 must match the recorded origin and neighbor. y other
// than 0, and x above 15, record nothing. TEX is not executed.

// SpanBlend (spn): Blend that spans the first two beats.
module g6lc_apu_vgpu_spn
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
  input  logic [15:0] x_i,
  input  logic [15:0] y_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_spn_cpl_t cpl_o,
  output apu_vgpu_spn_t spn_o,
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

  if (!Enable) begin : gen_off
    assign req_ready_o = 1'b0;
    assign cpl_valid_o = 1'b0;
    assign cpl_o = '0;
    assign spn_o = '0;
    assign rd_valid_o = 1'b0;
    assign rd_addr_o = '0;
    assign rd_len_o = '0;
    assign rd_rsp_ready_o = 1'b0;
    logic unused_req;
    assign unused_req = clk_i | rst_ni | req_valid_i | cpl_ready_i | rd_ready_i |
                        rd_rsp_valid_i | rd_rsp_ok_i | (|bcp_i) | (|sbk_i) |
                        (|tbn_i) | (|ss_i) | (|lnr_i) | (|x_i) | (|y_i) |
                        (|rd_rsp_addr_i) | (|rd_rsp_len_i) | (|rd_rsp_data_i);
  end else begin : gen_on
    typedef enum logic [2:0] { Idle, Issue, WaitRsp, Commit, Done } state_e;
    state_e state_q;
    apu_vgpu_spn_cpl_t cpl_q;
    apu_vgpu_spn_t spn_q;
    logic [3:0] x_q, t0_q, t1_q;
    logic beat_q, need_two_q, got_two_q;
    logic [31:0] a_q;
    logic [63:0] addr_q;
    logic bad_q, armed_q;

    assign rd_valid_o     = (state_q == Issue);
    // Keep the live issue address, including carry beyond the 32-bit base.
    wire [63:0] next_addr = {32'b0, sbk_i.addr} + 64'd32;
    assign rd_addr_o[63:33] = '0;
    assign rd_addr_o[32] = beat_q && (&sbk_i.addr[31:5]);
    for (genvar i = 6; i < 32; i++) begin : gen_beat_carry
      assign rd_addr_o[i] = sbk_i.addr[i] ^ (beat_q && (&sbk_i.addr[i-1:5]));
    end
    assign rd_addr_o[5] = sbk_i.addr[5] ^ beat_q;
    assign rd_addr_o[4:0] = sbk_i.addr[4:0];
    assign rd_len_o       = 32'(APU_VGPU_BEAT_BYTES);
    assign rd_rsp_ready_o = (state_q == WaitRsp);
    assign req_ready_o    = (state_q == Idle) && rst_ni;
    assign cpl_valid_o    = (state_q == Done);
    assign cpl_o          = cpl_valid_o ? cpl_q : apu_vgpu_spn_cpl_t'('0);
    assign spn_o          = spn_q;

    wire [3:0] c1_t0 = (x_i[3:0] == 4'd0) ? 4'd0 : (x_i[3:0] - 4'd1);
    wire [3:0] c1_t1 = x_i[3:0];
    wire idle_empty_w = (!bcp_i.valid || !sbk_i.valid) || (!tbn_i.valid || (!ss_i.valid || !lnr_i.valid));
    wire idle_bad_w   = ((y_i != 16'd0 || (x_i > 16'd15 || bcp_i.beats != APU_VGPU_SCAN_BAND_BEATS)) || ((bcp_i.bytes != APU_VGPU_SCAN_BAND_BYTES || bcp_i.word != lnr_i.origin) || (sbk_i.resource_id != APU_VIRGL_RES_SCAN || sbk_i.length != APU_VGPU_SCAN_BYTES))) || ((sbk_i.addr == 32'h0 || (sbk_i.addr[1:0] != 2'b00 || tbn_i.resource_id != APU_VIRGL_RES_SCAN)) || ((tbn_i.view != APU_VIRGL_SV_HANDLE || tbn_i.sampler != APU_VIRGL_SS_HANDLE) || (ss_i.handle != APU_VIRGL_SS_HANDLE || ss_i.s0 != APU_VIRGL_SSTATE_S0)));
    wire rsp_bad_w    = !rd_rsp_ok_i ||
                        ((rd_rsp_addr_i[63:32] != addr_q[63:32]) || (rd_rsp_addr_i[31:0] != addr_q[31:0])) ||
                        (rd_rsp_len_i != 32'(APU_VGPU_BEAT_BYTES));
    wire [31:0] l0_w  = lane(t0_q[2:0], rd_rsp_data_i);
    wire [31:0] l1_w  = lane(t1_q[2:0], rd_rsp_data_i);
    // Only the first sample can come from a preceding beat.
    wire [31:0] g_m0_a = got_two_q ? a_q : l0_w;
    wire [31:0] g_m0_b = l1_w;
    logic [31:0] spn_got_w;
    for (genvar gk = 0; gk < 4; gk++) begin : g_m0
      wire [9:0] s_w = {1'b0, g_m0_a[gk*8 +: 8], 1'b1} + {1'b0, g_m0_b[gk*8 +: 8], 1'b1};
      assign spn_got_w[gk*8 +: 8] = s_w[9:2];
    end
    wire pin_bad_w    = ((x_q == 4'd0) && (spn_got_w != lnr_i.origin)) ||
                        ((x_q == 4'd1) && (spn_got_w != lnr_i.neighbor));

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q    <= Idle;
        cpl_q      <= '0;
        spn_q      <= '0;
        x_q        <= '0;
        t0_q       <= '0;
        t1_q       <= '0;
        beat_q     <= 1'b0;
        need_two_q <= 1'b0;
        got_two_q  <= 1'b0;
        a_q        <= '0;
        addr_q     <= '0;
        bad_q      <= 1'b0;
        armed_q    <= 1'b0;
      end else unique case (state_q)
        Idle: if (req_valid_i) begin
          unique casez ({idle_empty_w, idle_bad_w})
            2'b1?: begin cpl_q.status <= APU_VGPU_SPN_EMPTY; state_q <= Done; end
            2'b01: begin cpl_q.status <= APU_VGPU_SPN_FAULT; state_q <= Done; end
            default: begin
              x_q        <= x_i[3:0];
              t0_q       <= c1_t0;
              t1_q       <= c1_t1;
              beat_q     <= c1_t0[3];
              need_two_q <= (c1_t0[3] != c1_t1[3]);
              got_two_q  <= 1'b0;
              a_q        <= '0;
              addr_q     <= c1_t0[3] ? next_addr : {32'h0, sbk_i.addr};
              bad_q      <= 1'b0;
              state_q    <= Issue;
            end
          endcase
        end
        Issue: if (rd_ready_i) state_q <= WaitRsp;
        WaitRsp: if (rd_rsp_valid_i) begin
          if (rsp_bad_w) begin
            bad_q   <= 1'b1;
            state_q <= Commit;
          end else begin
            if (need_two_q && !got_two_q) begin
              a_q       <= l0_w;
              got_two_q <= 1'b1;
              beat_q    <= t1_q[3];
              addr_q    <= next_addr;
              state_q   <= Issue;
            end else begin
              if (pin_bad_w) bad_q <= 1'b1;
              else spn_q <= '{valid: 1'b1, x: x_q, word: spn_got_w};
              state_q <= Commit;
            end
          end
        end
        Commit: begin
          if (bad_q) begin
            cpl_q.status <= APU_VGPU_SPN_FAULT;
          end else begin
            cpl_q.status <= APU_VGPU_SPN_OK;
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

// SpanBlend (spn) enable-0 fixture: Blend that spans the first two beats.
module g6lc_apu_vgpu_spn_fixture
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
  input  logic [15:0] x_i,
  input  logic [15:0] y_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_spn_cpl_t cpl_o,
  output apu_vgpu_spn_t spn_o,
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
  g6lc_apu_vgpu_spn #(.Enable(Enable)) i_dut (.*);
endmodule
