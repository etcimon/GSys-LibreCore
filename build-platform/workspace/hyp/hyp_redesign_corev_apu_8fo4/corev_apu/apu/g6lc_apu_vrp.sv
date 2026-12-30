// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Mesa vn_protocol vkCreateRenderPass CS. Command type 82, sType 38, one color attachment.
// Enable=0 elaborates no datapath. Not wired into g6lc_apu_sys.

// VenusRenderPass (vrp): Mesa vn_protocol vkCreateRenderPass CS. Default-off. FeatureVirgl stays illegal.
// Interplay: VenusRenderPass (vrp) --? VenusCreateDevice (vcd) --? GenHandle (gnh) --? ApuSys. Stock encode. See AGENTS-impl-interplays.md.
module g6lc_apu_vrp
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
  output apu_vrp_cpl_t cpl_o,
  output apu_vrp_t vrp_o
);
  if (!Enable) begin : gen_off
    assign cs_rdata_o = '0;
    assign req_ready_o = 1'b0;
    assign cpl_valid_o = 1'b0;
    assign cpl_o = '0;
    assign vrp_o = '0;
    logic unused;
    assign unused = clk_i | rst_ni | cs_we_i | req_valid_i | cpl_ready_i |
                    (|cs_idx_i) | (|cs_wdata_i);
  end else begin : gen_on
    typedef enum logic [1:0] { Idle, Done } state_e;
    state_e state_q;
    logic [31:0] cs_b0_q [4], cs_b1_q [4], cs_b2_q [4], cs_b3_q [4], cs_b4_q [4], cs_b5_q [4];
    apu_vrp_cpl_t cpl_q;
    apu_vrp_t rec_q;
    logic [31:0] cmd, flags;
    logic [31:0] stype, rflags, natt, fmt, samples, nsub, bpoint, ndep;
    logic [63:0] dev, pinfo, pnext, allocp, guest;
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
        default: cs_rdata_o = 32'h0;
      endcase
    end
    assign req_ready_o = state_q == Idle && rst_ni;
    assign cpl_valid_o = state_q == Done;
    assign cpl_o = cpl_valid_o ? cpl_q : apu_vrp_cpl_t'('0);
    assign vrp_o = rec_q;
    assign cmd = cs_b0_q[0];
    assign flags = cs_b0_q[1];
    assign dev = {cs_b0_q[3], cs_b0_q[2]};
    assign pinfo = {cs_b1_q[1], cs_b1_q[0]};
    assign stype = cs_b1_q[2];
    assign pnext = {cs_b2_q[0], cs_b1_q[3]};
    assign rflags = cs_b2_q[1];
    assign natt = cs_b2_q[2];
    assign fmt = cs_b2_q[3];
    assign samples = cs_b3_q[0];
    assign nsub = cs_b3_q[1];
    assign bpoint = cs_b3_q[2];
    assign ndep = cs_b3_q[3];
    assign allocp = {cs_b4_q[1], cs_b4_q[0]};
    assign guest = {cs_b4_q[3], cs_b4_q[2]};
    assign want_reply = flags == APU_VRP_GENERATE_REPLY;
    logic dec_g0, dec_g1;
    assign dec_g0 = ((((cmd == APU_VRP_CMD_RPASS) && ((flags == 32'd0) || (flags == APU_VRP_GENERATE_REPLY))) && ((dev[63:32] == 32'd0) && (dev[31:0] != 32'd0))) && (((pinfo != 64'd0) && (stype == APU_VRP_STYPE)) && ((pnext == 64'd0) && (rflags == 32'd0))));
    assign dec_g1 = ((((natt == 32'd1) && (fmt == APU_VXI_FORMAT)) && ((samples == 32'd1) && (nsub == 32'd1))) && (((bpoint == 32'd0) && (ndep == 32'd0)) && ((allocp == 64'd0) && ((guest[63:32] == 32'd0) && (guest[31:0] != 32'd0)))));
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
    apu_vrp_t rec_raw_s;
    assign rec_raw_s = '{valid: 1'b1, reply: want_reply, cmd_type: cmd, cmd_flags: flags, device: dev, guest: guest};
    wire [RECW-1:0] rec_raw_w = rec_raw_s;
    wire [RECW-1:0] rec_masked_w;
    for (genvar gb = 0; gb < RECW; gb++) begin : g_rm
      assign rec_masked_w[gb] = rec_raw_w[gb] & dec_l3[2 + ((gb * 60) / RECW)];
    end
    wire [3:0] wr_rep_w;
    assign wr_rep_w[0] = dec_l3[1] && (flags == APU_VRP_GENERATE_REPLY);
    assign wr_rep_w[1] = dec_l3[1] && (flags == APU_VRP_GENERATE_REPLY);
    assign wr_rep_w[2] = dec_l3[1] && (flags == APU_VRP_GENERATE_REPLY);
    assign wr_rep_w[3] = dec_l3[1] && (flags == APU_VRP_GENERATE_REPLY);
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q <= Idle; cs_b0_q <= '{default: '0}; cs_b1_q <= '{default: '0}; cs_b2_q <= '{default: '0}; cs_b3_q <= '{default: '0}; cs_b4_q <= '{default: '0}; cs_b5_q <= '{default: '0}; cpl_q <= '0; rec_q <= '0;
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
          end else if (req_valid_i) begin
            state_q <= Done;
            cpl_q   <= '{status: decode_ok ? APU_VRP_OK : APU_VRP_FAULT};
            rec_q   <= rec_masked_w;
            if (wr_rep_w[0]) cs_b5_q[0][15:0] <= cmd[15:0];
            if (wr_rep_w[1]) cs_b5_q[0][31:16] <= cmd[31:16];
            if (wr_rep_w[2]) cs_b5_q[1][15:0] <= 16'd0;
            if (wr_rep_w[3]) cs_b5_q[1][31:16] <= 16'd0;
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
module g6lc_apu_vrp_fixture
  import g6lc_apu_pkg::*;
#(parameter bit Enable = 1'b0) (
  input logic clk_i, rst_ni, cs_we_i, req_valid_i, cpl_ready_i,
  input logic [4:0] cs_idx_i, input logic [31:0] cs_wdata_i,
  output logic [31:0] cs_rdata_o, output logic req_ready_o, cpl_valid_o,
  output apu_vrp_cpl_t cpl_o, output apu_vrp_t vrp_o
);
  g6lc_apu_vrp #(.Enable(Enable)) i_dut (.*);
endmodule
