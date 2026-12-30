// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// One sample of the 64 by 64 ceiling from the copied band.
// s = x - 1/2 and t = y - 1/2. x = 0 clamps to texel 0. y = 0 clamps
// to row 0. Otherwise the sample blends texel x-1 with x, and row y-1
// with y, round half up per byte. A beat holds eight texels. Points
// already stored must match those words. The image is not stored.
// x or y above 63 records nothing. TEX is not executed.

// CeilingSampler (smp): Any 64 by 64 ceiling sample from the copied band.
module g6lc_apu_vgpu_smp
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
  input  apu_vgpu_y2r_t y2r_i,
  input  logic [15:0] x_i,
  input  logic [15:0] y_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_smp_cpl_t cpl_o,
  output apu_vgpu_smp_t smp_o,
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

  // row * 2560 = (row << 11) + (row << 9). beat * 32 = beat << 5.
  function automatic logic [63:0] pix_addr(
    input logic [5:0] row,
    input logic [2:0] beat
  );
    pix_addr = {32'h0, sbk_i.addr}
             + (64'(row) << 11)
             + (64'(row) << 9)
             + (64'(beat) << 5);
  endfunction

  if (!Enable) begin : gen_off
    assign req_ready_o = 1'b0;
    assign cpl_valid_o = 1'b0;
    assign cpl_o = '0;
    assign smp_o = '0;
    assign rd_valid_o = 1'b0;
    assign rd_addr_o = '0;
    assign rd_len_o = '0;
    assign rd_rsp_ready_o = 1'b0;
    logic unused_req;
    assign unused_req = clk_i | rst_ni | req_valid_i | cpl_ready_i | rd_ready_i |
                        rd_rsp_valid_i | rd_rsp_ok_i | (|bcp_i) | (|sbk_i) |
                        (|tbn_i) | (|ss_i) | (|lnr_i) | (|spx_i) | (|vlr_i) |
                        (|vbr_i) | (|vsx_i) | (|y2r_i) | (|x_i) | (|y_i) |
                        (|rd_rsp_addr_i) | (|rd_rsp_len_i) | (|rd_rsp_data_i);
  end else begin : gen_on
    typedef enum logic [2:0] { Idle, Issue, WaitRsp, MixH, MixV, Commit, Done } state_e;
    state_e state_q;
    apu_vgpu_smp_cpl_t cpl_q;
    apu_vgpu_smp_t smp_q;
    logic [5:0] x_q, y_q, ta_q, tb_q;
    logic [8:0] ya_r5_q, yb_r5_q;
    logic row_q, beat_q, need_x_q, need_y_q;
    logic [31:0] a_q, b_q, top_q, horiz_q, got_q;
    logic [63:0] addr_q;
    logic bad_q, armed_q;

    assign rd_valid_o     = (state_q == Issue);
    assign rd_addr_o      = addr_q;
    assign rd_len_o       = 32'(APU_VGPU_BEAT_BYTES);
    assign rd_rsp_ready_o = (state_q == WaitRsp);
    assign req_ready_o    = (state_q == Idle) && rst_ni;
    assign cpl_valid_o    = (state_q == Done);
    assign cpl_o          = cpl_valid_o ? cpl_q : apu_vgpu_smp_cpl_t'('0);
    assign smp_o          = smp_q;

    wire [5:0] c1_ta  = (x_i == 16'd0) ? 6'd0 : (x_i[5:0] - 6'd1);
    wire [5:0] c1_tb  = x_i[5:0];
    wire [5:0] c1_ya  = (y_i == 16'd0) ? 6'd0 : (y_i[5:0] - 6'd1);
    wire [5:0] c1_yb  = y_i[5:0];
    wire [8:0] c1_ya_r5 = {3'b000, c1_ya} + {1'b0, c1_ya, 2'b00};
    wire [8:0] c1_yb_r5 = {3'b000, c1_yb} + {1'b0, c1_yb, 2'b00};
    wire [63:0] addr_init_w = {32'h0, sbk_i.addr} + {46'd0, c1_ya_r5, 1'b0, c1_ta[5:3], 5'd0};
    wire [8:0] cur_r5_w     = row_q ? yb_r5_q : ya_r5_q;
    wire [63:0] addr_tb_w   = {32'h0, sbk_i.addr} + {46'd0, cur_r5_w, 1'b0, tb_q[5:3], 5'd0};
    wire [63:0] addr_yb_w   = {32'h0, sbk_i.addr} + {46'd0, yb_r5_q, 1'b0, ta_q[5:3], 5'd0};

    wire idle_empty_w = ((!bcp_i.valid || !sbk_i.valid) || (!tbn_i.valid || (!ss_i.valid || !lnr_i.valid))) || ((!spx_i.valid || !vlr_i.valid) || (!vbr_i.valid || (!vsx_i.valid || !y2r_i.valid)));
    wire idle_bad_w   = (((y_i > 16'd63 || x_i > 16'd63) || (bcp_i.beats != APU_VGPU_SCAN_BAND_BEATS || (bcp_i.bytes != APU_VGPU_SCAN_BAND_BYTES || bcp_i.word != lnr_i.origin))) || ((lnr_i.origin == lnr_i.neighbor || (vlr_i.at0 == vlr_i.at1 || vlr_i.at0 == lnr_i.origin)) || (vlr_i.at1 == lnr_i.neighbor || (vbr_i.word == vlr_i.at0 || vsx_i.word == spx_i.word)))) || (((y2r_i.at0 == y2r_i.at1 || y2r_i.at0 == vlr_i.at0) || (sbk_i.resource_id != APU_VIRGL_RES_SCAN || (sbk_i.length != APU_VGPU_SCAN_BYTES || sbk_i.addr == 32'h0))) || ((sbk_i.addr[1:0] != 2'b00 || (tbn_i.resource_id != APU_VIRGL_RES_SCAN || tbn_i.view != APU_VIRGL_SV_HANDLE)) || (tbn_i.sampler != APU_VIRGL_SS_HANDLE || (ss_i.handle != APU_VIRGL_SS_HANDLE || ss_i.s0 != APU_VIRGL_SSTATE_S0))));
    wire rsp_bad_w    = !rd_rsp_ok_i ||
                        ((rd_rsp_addr_i[63:32] != addr_q[63:32]) || (rd_rsp_addr_i[31:0] != addr_q[31:0])) ||
                        (rd_rsp_len_i != 32'(APU_VGPU_BEAT_BYTES));
    wire [2:0] beat_now_w = beat_q ? tb_q[5:3] : ta_q[5:3];
    wire [31:0] la_w  = lane(ta_q[2:0], rd_rsp_data_i);
    wire [31:0] lb_w  = lane(tb_q[2:0], rd_rsp_data_i);
    wire wr_a_w       = !rsp_bad_w && (beat_now_w == ta_q[5:3]);
    wire wr_b_w       = !rsp_bad_w && (beat_now_w == tb_q[5:3]);
    wire [1:0] next_bt_en_w;
    assign next_bt_en_w[0] = !rsp_bad_w && need_x_q && !beat_q;
    assign next_bt_en_w[1] = !rsp_bad_w && need_x_q && !beat_q;
    wire row1_go_w    = need_y_q && !row_q;

    wire [31:0] g_m0_a = a_q;
    wire [31:0] g_m0_b = b_q;
    logic [31:0] ab_mix_w;
    for (genvar gk = 0; gk < 4; gk++) begin : g_m0
      wire [9:0] s_w = {1'b0, g_m0_a[gk*8 +: 8], 1'b1} + {1'b0, g_m0_b[gk*8 +: 8], 1'b1};
      assign ab_mix_w[gk*8 +: 8] = s_w[9:2];
    end
    wire [31:0] g_m1_a = top_q;
    wire [31:0] g_m1_b = horiz_q;
    logic [31:0] vh_mix_w;
    for (genvar gk = 0; gk < 4; gk++) begin : g_m1
      wire [9:0] s_w = {1'b0, g_m1_a[gk*8 +: 8], 1'b1} + {1'b0, g_m1_b[gk*8 +: 8], 1'b1};
      assign vh_mix_w[gk*8 +: 8] = s_w[9:2];
    end

    wire p0_bad = (y_q == 6'd0) && (((x_q == 6'd0) && (got_q != lnr_i.origin))   ||
                                    ((x_q == 6'd1) && (got_q != lnr_i.neighbor)) ||
                                    ((x_q == 6'd8) && (got_q != spx_i.word)));
    wire p1_bad = (y_q == 6'd1) && (((x_q == 6'd0) && (got_q != vlr_i.at0))  ||
                                    ((x_q == 6'd1) && (got_q != vlr_i.at1))  ||
                                    ((x_q == 6'd2) && (got_q != vbr_i.word)) ||
                                    ((x_q == 6'd8) && (got_q != vsx_i.word)));
    wire p2_bad = (y_q == 6'd2) && (((x_q == 6'd0) && (got_q != y2r_i.at0)) ||
                                    ((x_q == 6'd1) && (got_q != y2r_i.at1)));
    wire commit_fail_w = bad_q || p0_bad || p1_bad || p2_bad;

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q  <= Idle;
        cpl_q    <= '0;
        smp_q    <= '0;
        x_q      <= '0;
        y_q      <= '0;
        ta_q     <= '0;
        tb_q     <= '0;
        ya_r5_q  <= '0;
        yb_r5_q  <= '0;
        row_q    <= 1'b0;
        beat_q   <= 1'b0;
        need_x_q <= 1'b0;
        need_y_q <= 1'b0;
        a_q      <= '0;
        b_q      <= '0;
        top_q    <= '0;
        horiz_q  <= '0;
        got_q    <= '0;
        addr_q   <= '0;
        bad_q    <= 1'b0;
        armed_q  <= 1'b0;
      end else unique case (state_q)
        Idle: if (req_valid_i) begin
          unique casez ({idle_empty_w, idle_bad_w})
            2'b1?: begin cpl_q.status <= APU_VGPU_SMP_EMPTY; state_q <= Done; end
            2'b01: begin cpl_q.status <= APU_VGPU_SMP_FAULT; state_q <= Done; end
            default: begin
              x_q      <= x_i[5:0];
              y_q      <= y_i[5:0];
              ta_q     <= c1_ta;
              tb_q     <= c1_tb;
              ya_r5_q  <= c1_ya_r5;
              yb_r5_q  <= c1_yb_r5;
              row_q    <= 1'b0;
              beat_q   <= 1'b0;
              need_x_q <= (c1_ta[5:3] != c1_tb[5:3]);
              need_y_q <= (y_i != 16'd0);
              a_q      <= '0;
              b_q      <= '0;
              top_q    <= '0;
              addr_q   <= addr_init_w;
              bad_q    <= 1'b0;
              state_q  <= Issue;
            end
          endcase
        end
        Issue: if (rd_ready_i) state_q <= WaitRsp;
        WaitRsp: if (rd_rsp_valid_i) begin
          if (wr_a_w) a_q <= la_w;
          if (wr_b_w) b_q <= lb_w;
          if (next_bt_en_w[0]) addr_q[31:0]  <= addr_tb_w[31:0];
          if (next_bt_en_w[1]) addr_q[63:32] <= addr_tb_w[63:32];
          if (rsp_bad_w) begin
            bad_q   <= 1'b1;
            state_q <= Commit;
          end else if (next_bt_en_w[0]) begin
            beat_q  <= 1'b1;
            state_q <= Issue;
          end else begin
            state_q <= MixH;
          end
        end
        MixH: begin
          horiz_q <= ab_mix_w;
          if (row1_go_w) begin
            top_q   <= ab_mix_w;
            a_q     <= '0;
            b_q     <= '0;
            row_q   <= 1'b1;
            beat_q  <= 1'b0;
            addr_q  <= addr_yb_w;
            state_q <= Issue;
          end else begin
            state_q <= MixV;
          end
        end
        MixV: begin
          got_q   <= need_y_q ? vh_mix_w : horiz_q;
          state_q <= Commit;
        end
        Commit: begin
          if (commit_fail_w) begin
            cpl_q.status <= APU_VGPU_SMP_FAULT;
          end else begin
            smp_q.valid  <= 1'b1;
            smp_q.x      <= x_q;
            smp_q.y      <= y_q;
            smp_q.word   <= got_q;
            cpl_q.status <= APU_VGPU_SMP_OK;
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

// CeilingSampler (smp) enable-0 fixture: Any 64 by 64 ceiling sample from the copied band.
module g6lc_apu_vgpu_smp_fixture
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
  input  apu_vgpu_y2r_t y2r_i,
  input  logic [15:0] x_i,
  input  logic [15:0] y_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_smp_cpl_t cpl_o,
  output apu_vgpu_smp_t smp_o,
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
  g6lc_apu_vgpu_smp #(.Enable(Enable)) i_dut (.*);
endmodule
