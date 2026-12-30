// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Mesa vn_protocol vkGetPhysicalDeviceQueueFamilyProperties CS decoder.
// Command type 7, LP64 physicalDevice, pCount pointer, count 1,
// pProperties pointer, array_size 1. Void command. GENERATE_REPLY
// writes type. vkCreateInstance, vkEnumeratePhysicalDevices, a null
// physicalDevice, a high-half handle, a null count pointer, and a
// zero count fault. Enable=0 elaborates no datapath. Not wired into
// g6lc_apu_sys. FeatureVirgl stays illegal.

// VenusQueueFamily (vqf): Mesa vn_protocol vkGetPhysicalDeviceQueueFamilyProperties CS. Default-off. FeatureVirgl stays illegal.
// Interplay: VenusQueueFamily (vqf) --? VenusEnumeratePhys (vep) --? VenusCreateDevice (vcd) --? GenHandle (gnh) --? ApuSys. Stock encode. See AGENTS-impl-interplays.md.
module g6lc_apu_vqf
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic cs_we_i,
  input  logic [3:0] cs_idx_i,
  input  logic [31:0] cs_wdata_i,
  output logic [31:0] cs_rdata_o,
  input  logic req_valid_i,
  output logic req_ready_o,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vqf_cpl_t cpl_o,
  output apu_vqf_t vqf_o
);
  if (!Enable) begin : gen_off
    assign cs_rdata_o = '0;
    assign req_ready_o = 1'b0;
    assign cpl_valid_o = 1'b0;
    assign cpl_o = '0;
    assign vqf_o = '0;
    logic unused;
    assign unused = clk_i | rst_ni | cs_we_i | req_valid_i | cpl_ready_i |
                    (|cs_idx_i) | (|cs_wdata_i);
  end else begin : gen_on
    typedef enum logic [1:0] { Idle, Done } state_e;
    state_e state_q;
    logic [31:0] cs_b0_q [4], cs_b1_q [4], cs_b2_q [4], cs_b3_q [4];
    apu_vqf_cpl_t cpl_q;
    apu_vqf_t rec_q;
    logic [31:0] cmd, flags, nfam;
    logic [63:0] phys, pcount, pprop, asz;
    logic want_reply, decode_ok;

    always_comb begin

      unique case (cs_idx_i)

        4'd0: cs_rdata_o = cs_b0_q[0];

        4'd1: cs_rdata_o = cs_b0_q[1];

        4'd2: cs_rdata_o = cs_b0_q[2];

        4'd3: cs_rdata_o = cs_b0_q[3];

        4'd4: cs_rdata_o = cs_b1_q[0];

        4'd5: cs_rdata_o = cs_b1_q[1];

        4'd6: cs_rdata_o = cs_b1_q[2];

        4'd7: cs_rdata_o = cs_b1_q[3];

        4'd8: cs_rdata_o = cs_b2_q[0];

        4'd9: cs_rdata_o = cs_b2_q[1];

        4'd10: cs_rdata_o = cs_b2_q[2];

        4'd11: cs_rdata_o = cs_b2_q[3];

        4'd12: cs_rdata_o = cs_b3_q[0];

        4'd13: cs_rdata_o = cs_b3_q[1];

        4'd14: cs_rdata_o = cs_b3_q[2];

        default: cs_rdata_o = cs_b3_q[3];

      endcase

    end
    assign req_ready_o = state_q == Idle && rst_ni;
    assign cpl_valid_o = state_q == Done;
    assign cpl_o = cpl_valid_o ? cpl_q : apu_vqf_cpl_t'('0);
    assign vqf_o = rec_q;
    assign cmd = cs_b0_q[0];
    assign flags = cs_b0_q[1];
    assign phys = {cs_b0_q[3], cs_b0_q[2]};
    assign pcount = {cs_b1_q[1], cs_b1_q[0]};
    assign nfam = cs_b1_q[2];
    assign pprop = {cs_b2_q[0], cs_b1_q[3]};
    assign asz = {cs_b2_q[2], cs_b2_q[1]};
    assign want_reply = flags == APU_VQF_GENERATE_REPLY;
    logic dec_g0, dec_g1;
    assign dec_g0 = (((cmd == APU_VQF_CMD_QFAM) && ((flags == 32'd0) || (flags == APU_VQF_GENERATE_REPLY))) && ((phys[63:32] == 32'd0) && (phys[31:0] != 32'd0)));
    assign dec_g1 = (((pcount != 64'd0) && (nfam == APU_VQF_FAMILY_COUNT)) && ((pprop != 64'd0) && (asz == 64'd1)));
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
    apu_vqf_t rec_raw_s;
    assign rec_raw_s = '{
                valid:        1'b1,
                reply:        want_reply,
                cmd_type:     cmd,
                cmd_flags:    flags,
                phys_handle:  phys
              };
    wire [RECW-1:0] rec_raw_w = rec_raw_s;
    wire [RECW-1:0] rec_masked_w;
    for (genvar gb = 0; gb < RECW; gb++) begin : g_rm
      assign rec_masked_w[gb] = rec_raw_w[gb] & dec_l3[2 + ((gb * 60) / RECW)];
    end
    wire [3:0] wr_rep_w;
    assign wr_rep_w[0] = dec_l3[1] && (flags == APU_VQF_GENERATE_REPLY);
    assign wr_rep_w[1] = dec_l3[1] && (flags == APU_VQF_GENERATE_REPLY);
    assign wr_rep_w[2] = dec_l3[1] && (flags == APU_VQF_GENERATE_REPLY);
    assign wr_rep_w[3] = dec_l3[1] && (flags == APU_VQF_GENERATE_REPLY);

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q <= Idle;
        cs_b0_q <= '{default: '0}; cs_b1_q <= '{default: '0}; cs_b2_q <= '{default: '0}; cs_b3_q <= '{default: '0};
        cpl_q <= '0;
        rec_q <= '0;
      end else unique case (state_q)
        Idle: begin
          if (cs_we_i) begin
            if (cs_idx_i == 4'd0) cs_b0_q[0] <= cs_wdata_i;
            if (cs_idx_i == 4'd1) cs_b0_q[1] <= cs_wdata_i;
            if (cs_idx_i == 4'd2) cs_b0_q[2] <= cs_wdata_i;
            if (cs_idx_i == 4'd3) cs_b0_q[3] <= cs_wdata_i;
            if (cs_idx_i == 4'd4) cs_b1_q[0] <= cs_wdata_i;
            if (cs_idx_i == 4'd5) cs_b1_q[1] <= cs_wdata_i;
            if (cs_idx_i == 4'd6) cs_b1_q[2] <= cs_wdata_i;
            if (cs_idx_i == 4'd7) cs_b1_q[3] <= cs_wdata_i;
            if (cs_idx_i == 4'd8) cs_b2_q[0] <= cs_wdata_i;
            if (cs_idx_i == 4'd9) cs_b2_q[1] <= cs_wdata_i;
            if (cs_idx_i == 4'd10) cs_b2_q[2] <= cs_wdata_i;
            if (cs_idx_i == 4'd11) cs_b2_q[3] <= cs_wdata_i;
            if (cs_idx_i == 4'd12) cs_b3_q[0] <= cs_wdata_i;
            if (cs_idx_i == 4'd13) cs_b3_q[1] <= cs_wdata_i;
            if (cs_idx_i == 4'd14) cs_b3_q[2] <= cs_wdata_i;
            if (cs_idx_i == 4'd15) cs_b3_q[3] <= cs_wdata_i;
          end else if (req_valid_i) begin
            state_q <= Done;
            cpl_q   <= '{status: decode_ok ? APU_VQF_OK : APU_VQF_FAULT};
            rec_q   <= rec_masked_w;
            if (wr_rep_w[0]) cs_b3_q[0][15:0] <= cmd[15:0];
            if (wr_rep_w[1]) cs_b3_q[0][31:16] <= cmd[31:16];
            if (wr_rep_w[2]) cs_b3_q[1][15:0] <= 16'd0;
            if (wr_rep_w[3]) cs_b3_q[1][31:16] <= 16'd0;
          end
        end
        Done: if (cpl_ready_i) state_q <= Idle;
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

// VenusQueueFamily (vqf) enable-0 fixture: Mesa vn_protocol vkGetPhysicalDeviceQueueFamilyProperties CS.
module g6lc_apu_vqf_fixture
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic cs_we_i,
  input  logic [3:0] cs_idx_i,
  input  logic [31:0] cs_wdata_i,
  output logic [31:0] cs_rdata_o,
  input  logic req_valid_i,
  output logic req_ready_o,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vqf_cpl_t cpl_o,
  output apu_vqf_t vqf_o
);
  g6lc_apu_vqf #(.Enable(Enable)) i_dut (.*);
endmodule
