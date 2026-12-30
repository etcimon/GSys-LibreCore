// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Mesa vn_protocol vkCmdClearColorImage CS. Command type 119, TRANSFER_DST, zero color, one COLOR range.
// Enable=0 elaborates no datapath. Not wired into g6lc_apu_sys.

// VenusClearColor (vcl): Mesa vn_protocol vkCmdClearColorImage CS. Default-off. FeatureVirgl stays illegal.
// Interplay: VenusClearColor (vcl) --? VenusCreateImage (vxi) --? VenusBegin (vbg) --? GenHandle (gnh) --? ApuSys. Compact TRANSFER_DST zeros. See AGENTS-impl-interplays.md.
module g6lc_apu_vcl
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic cs_we_i,
  input  logic [4:0] cs_idx_i,
  input  logic [31:0] cs_wdata_i,
  output logic [31:0] cs_rdata_o,
  input  logic req_valid_i,
  output logic req_ready_o,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vcl_cpl_t cpl_o,
  output apu_vcl_t vcl_o
);
  if (!Enable) begin : gen_off
    assign cs_rdata_o = '0;
    assign req_ready_o = 1'b0;
    assign cpl_valid_o = 1'b0;
    assign cpl_o = '0;
    assign vcl_o = '0;
    logic unused;
    assign unused = clk_i | rst_ni | cs_we_i | req_valid_i | cpl_ready_i |
                    (|cs_idx_i) | (|cs_wdata_i);
  end else begin : gen_on
    typedef enum logic [1:0] { Idle, Done } state_e;
    state_e state_q;
    logic [31:0] cs_b0_q [4], cs_b1_q [4], cs_b2_q [4], cs_b3_q [4], cs_b4_q [4], cs_b5_q [4], cs_b6_q [4], cs_b7_q [4];
    apu_vcl_cpl_t cpl_q;
    apu_vcl_t rec_q;
    logic [31:0] cmd, flags;
    logic [63:0] cbuf, dst;
    logic [31:0] layout, c0, c1, c2, c3, nreg, asp, mip, levels, basea, layers;
    logic want_reply, decode_ok;
    always_comb begin
      unique case (cs_idx_i)
        5'd0: cs_rdata_o = cs_b0_q[0];
        5'd1: cs_rdata_o = cs_b0_q[1];
        5'd2: cs_rdata_o = cs_b0_q[2];
        5'd3: cs_rdata_o = cs_b0_q[3];
        5'd4: cs_rdata_o = cs_b1_q[0];
        5'd5: cs_rdata_o = cs_b1_q[1];
        5'd6: cs_rdata_o = cs_b1_q[2];
        5'd7: cs_rdata_o = cs_b1_q[3];
        5'd8: cs_rdata_o = cs_b2_q[0];
        5'd9: cs_rdata_o = cs_b2_q[1];
        5'd10: cs_rdata_o = cs_b2_q[2];
        5'd11: cs_rdata_o = cs_b2_q[3];
        5'd12: cs_rdata_o = cs_b3_q[0];
        5'd13: cs_rdata_o = cs_b3_q[1];
        5'd14: cs_rdata_o = cs_b3_q[2];
        5'd15: cs_rdata_o = cs_b3_q[3];
        5'd16: cs_rdata_o = cs_b4_q[0];
        5'd17: cs_rdata_o = cs_b4_q[1];
        5'd18: cs_rdata_o = cs_b4_q[2];
        5'd19: cs_rdata_o = cs_b4_q[3];
        5'd20: cs_rdata_o = cs_b5_q[0];
        5'd21: cs_rdata_o = cs_b5_q[1];
        5'd22: cs_rdata_o = cs_b5_q[2];
        5'd23: cs_rdata_o = cs_b5_q[3];
        5'd24: cs_rdata_o = cs_b6_q[0];
        5'd25: cs_rdata_o = cs_b6_q[1];
        5'd26: cs_rdata_o = cs_b6_q[2];
        5'd27: cs_rdata_o = cs_b6_q[3];
        5'd28: cs_rdata_o = cs_b7_q[0];
        5'd29: cs_rdata_o = cs_b7_q[1];
        5'd30: cs_rdata_o = cs_b7_q[2];
        default: cs_rdata_o = cs_b7_q[3];
      endcase
    end
    assign req_ready_o = state_q == Idle && rst_ni;
    assign cpl_valid_o = state_q == Done;
    assign cpl_o = cpl_valid_o ? cpl_q : apu_vcl_cpl_t'('0);
    assign vcl_o = rec_q;
    assign cmd = cs_b0_q[0];
    assign flags = cs_b0_q[1];
    assign cbuf = {cs_b0_q[3], cs_b0_q[2]};
    assign dst = {cs_b1_q[1], cs_b1_q[0]};
    assign layout = cs_b1_q[2];
    assign c0 = cs_b1_q[3];
    assign c1 = cs_b2_q[0];
    assign c2 = cs_b2_q[1];
    assign c3 = cs_b2_q[2];
    assign nreg = cs_b2_q[3];
    assign asp = cs_b3_q[0];
    assign mip = cs_b3_q[1];
    assign levels = cs_b3_q[2];
    assign basea = cs_b3_q[3];
    assign layers = cs_b4_q[0];
    assign want_reply = flags == APU_CCL_GENERATE_REPLY;
    logic dec_g0, dec_g1;
    assign dec_g0 = ((((cmd == APU_CCL_CMD_CCL) && ((flags == 32'd0) || (flags == APU_CCL_GENERATE_REPLY))) && ((cbuf[63:32] == 32'd0) && (cbuf[31:0] != 32'd0))) && (((dst[63:32] == 32'd0) && (dst[31:0] != 32'd0)) && ((layout == APU_CCI_DST_LAYOUT) && (c0 == 32'd0))));
    assign dec_g1 = ((((c1 == 32'd0) && (c2 == 32'd0)) && ((c3 == 32'd0) && (nreg == APU_CCI_COUNT))) && (((asp == APU_CCI_ASPECT) && (mip == 32'd0)) && ((levels == 32'd1) && ((basea == 32'd0) && (layers == 32'd1)))));
    logic [3:0]   dec_l1;
    logic [15:0]  dec_l2;
    logic [63:0]  dec_l3;
    for (genvar g1 = 0; g1 < 4; g1++) begin : gl1
      assign dec_l1[g1] = dec_g0 && dec_g1;
      for (genvar g2 = 0; g2 < 4; g2++) begin : gl2
        assign dec_l2[g1*4 + g2] = dec_l1[g1];
        for (genvar g3 = 0; g3 < 4; g3++) begin : gl3
          assign dec_l3[g1*16 + g2*4 + g3] = dec_l2[g1*4 + g2];
        end
      end
    end
    assign decode_ok = dec_l3[0];
    localparam int unsigned RECW = $bits(rec_q);
    apu_vcl_t rec_raw_s;
    assign rec_raw_s = '{valid: 1'b1, reply: want_reply, cmd_type: cmd, cmd_flags: flags, cbuf: cbuf, dst: dst};
    wire [RECW-1:0] rec_raw_w = rec_raw_s;
    wire [RECW-1:0] rec_masked_w;
    for (genvar gb = 0; gb < RECW; gb++) begin : g_rm
      assign rec_masked_w[gb] = rec_raw_w[gb] & dec_l3[2 + ((gb * 60) / RECW)];
    end
    wire [3:0] wr_rep_w;
    assign wr_rep_w[0] = dec_l3[1] && (flags == APU_CCL_GENERATE_REPLY);
    assign wr_rep_w[1] = dec_l3[1] && (flags == APU_CCL_GENERATE_REPLY);
    assign wr_rep_w[2] = dec_l3[1] && (flags == APU_CCL_GENERATE_REPLY);
    assign wr_rep_w[3] = dec_l3[1] && (flags == APU_CCL_GENERATE_REPLY);
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q <= Idle; cs_b0_q <= '{default: '0}; cs_b1_q <= '{default: '0}; cs_b2_q <= '{default: '0}; cs_b3_q <= '{default: '0}; cs_b4_q <= '{default: '0}; cs_b5_q <= '{default: '0}; cs_b6_q <= '{default: '0}; cs_b7_q <= '{default: '0}; cpl_q <= '0; rec_q <= '0;
      end else unique case (state_q)
        Idle: begin
          if (cs_we_i) begin
            if (cs_idx_i == 5'd0) cs_b0_q[0] <= cs_wdata_i;
            if (cs_idx_i == 5'd1) cs_b0_q[1] <= cs_wdata_i;
            if (cs_idx_i == 5'd2) cs_b0_q[2] <= cs_wdata_i;
            if (cs_idx_i == 5'd3) cs_b0_q[3] <= cs_wdata_i;
            if (cs_idx_i == 5'd4) cs_b1_q[0] <= cs_wdata_i;
            if (cs_idx_i == 5'd5) cs_b1_q[1] <= cs_wdata_i;
            if (cs_idx_i == 5'd6) cs_b1_q[2] <= cs_wdata_i;
            if (cs_idx_i == 5'd7) cs_b1_q[3] <= cs_wdata_i;
            if (cs_idx_i == 5'd8) cs_b2_q[0] <= cs_wdata_i;
            if (cs_idx_i == 5'd9) cs_b2_q[1] <= cs_wdata_i;
            if (cs_idx_i == 5'd10) cs_b2_q[2] <= cs_wdata_i;
            if (cs_idx_i == 5'd11) cs_b2_q[3] <= cs_wdata_i;
            if (cs_idx_i == 5'd12) cs_b3_q[0] <= cs_wdata_i;
            if (cs_idx_i == 5'd13) cs_b3_q[1] <= cs_wdata_i;
            if (cs_idx_i == 5'd14) cs_b3_q[2] <= cs_wdata_i;
            if (cs_idx_i == 5'd15) cs_b3_q[3] <= cs_wdata_i;
            if (cs_idx_i == 5'd16) cs_b4_q[0] <= cs_wdata_i;
            if (cs_idx_i == 5'd17) cs_b4_q[1] <= cs_wdata_i;
            if (cs_idx_i == 5'd18) cs_b4_q[2] <= cs_wdata_i;
            if (cs_idx_i == 5'd19) cs_b4_q[3] <= cs_wdata_i;
            if (cs_idx_i == 5'd20) cs_b5_q[0] <= cs_wdata_i;
            if (cs_idx_i == 5'd21) cs_b5_q[1] <= cs_wdata_i;
            if (cs_idx_i == 5'd22) cs_b5_q[2] <= cs_wdata_i;
            if (cs_idx_i == 5'd23) cs_b5_q[3] <= cs_wdata_i;
            if (cs_idx_i == 5'd24) cs_b6_q[0] <= cs_wdata_i;
            if (cs_idx_i == 5'd25) cs_b6_q[1] <= cs_wdata_i;
            if (cs_idx_i == 5'd26) cs_b6_q[2] <= cs_wdata_i;
            if (cs_idx_i == 5'd27) cs_b6_q[3] <= cs_wdata_i;
            if (cs_idx_i == 5'd28) cs_b7_q[0] <= cs_wdata_i;
            if (cs_idx_i == 5'd29) cs_b7_q[1] <= cs_wdata_i;
            if (cs_idx_i == 5'd30) cs_b7_q[2] <= cs_wdata_i;
            if (cs_idx_i == 5'd31) cs_b7_q[3] <= cs_wdata_i;
          end else if (req_valid_i) begin
            state_q <= Done;
            cpl_q   <= '{status: decode_ok ? APU_CCL_OK : APU_CCL_FAULT};
            rec_q   <= rec_masked_w;
            if (wr_rep_w[0]) cs_b2_q[2][15:0] <= cmd[15:0];
            if (wr_rep_w[1]) cs_b2_q[2][31:16] <= cmd[31:16];
            if (wr_rep_w[2]) cs_b2_q[3][15:0] <= 16'd0;
            if (wr_rep_w[3]) cs_b2_q[3][31:16] <= 16'd0;
          end
        end
        Done: if (cpl_ready_i) state_q <= Idle;
        default: state_q <= Idle;
      endcase
    end
    `ifndef SYNTHESIS
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      cpl_valid_o && !cpl_ready_i |=> cpl_valid_o && $stable(cpl_o));
    `endif
  end
endmodule
module g6lc_apu_vcl_fixture
  import g6lc_apu_pkg::*;
#(parameter bit Enable = 1'b0) (
  input logic clk_i, rst_ni, cs_we_i, req_valid_i, cpl_ready_i,
  input logic [4:0] cs_idx_i, input logic [31:0] cs_wdata_i,
  output logic [31:0] cs_rdata_o, output logic req_ready_o, cpl_valid_o,
  output apu_vcl_cpl_t cpl_o, output apu_vcl_t vcl_o
);
  g6lc_apu_vcl #(.Enable(Enable)) i_dut (.*);
endmodule
