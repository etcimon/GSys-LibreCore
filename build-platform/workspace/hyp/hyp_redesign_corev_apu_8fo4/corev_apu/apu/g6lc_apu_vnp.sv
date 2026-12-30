// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Mesa vn_ring_layout (head 0, tail 64, status 128, buffer 192,
// buffer_size 512) feeds vn_protocol vkCreateShaderModule into
// SpirvSubset. A later request with the committed module dispatches
// new inputs. Enable=0 elaborates no datapath. Not wired into
// g6lc_apu_sys. FeatureVirgl stays illegal.

// VenusPath (vnp): vn_ring buffer feeds vnenc into SpirvSubset. Default-off. FeatureVirgl stays illegal.
// Interplay: VenusPath (vnp) --> VenusEncode (vnenc) --> SpirvSubset (spirv) --? VenusRing (vnring) --? ApuSys. See AGENTS-impl-interplays.md.
module g6lc_apu_vnp
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic shm_we_i,
  input  logic [7:0] shm_idx_i,
  input  logic [31:0] shm_wdata_i,
  output logic [31:0] shm_rdata_o,
  input  logic req_valid_i,
  output logic req_ready_o,
  input  logic [31:0] in_a_i,
  input  logic [31:0] in_b_i,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vnp_cpl_t cpl_o,
  output apu_vnp_t vnp_o,
  output logic irq_o,
  output logic [31:0] result_o
);
  if (!Enable) begin : gen_off
    assign shm_rdata_o = '0;
    assign req_ready_o = 1'b0;
    assign cpl_valid_o = 1'b0;
    assign cpl_o = '0;
    assign vnp_o = '0;
    assign irq_o = 1'b0;
    assign result_o = '0;
    logic unused;
    assign unused = clk_i | rst_ni | shm_we_i | req_valid_i | cpl_ready_i |
                    (|shm_idx_i) | (|shm_wdata_i) | (|in_a_i) | (|in_b_i);
  end else begin : gen_on
    typedef enum logic [3:0] {
      Idle, Copy, FireEnc, WaitEnc, Load, Commit, Kick, WaitEx, Done, Fault
    } state_e;
    state_e state_q;
    logic [31:0] shm_head_q, shm_tail_q, shm_stat_q;
    logic loaded_q;
    logic [7:0] copy_q, load_q, dw_q, n_q;
    logic [31:0] in_a_q, in_b_q, result_q;
    logic [63:0] mod_q;
    apu_vnp_cpl_t cpl_q;
    apu_vnp_t rec_q;
    logic [31:0] head, tail, delta;
    logic enc_we, enc_req, enc_rdy, enc_cpl, enc_ack;
    logic [7:0] enc_idx;
    logic [31:0] enc_wdata, enc_rdata;
    apu_vnenc_cpl_t enc_c;
    apu_vnenc_t enc_rec;
    logic spv_we, spv_commit, spv_start, spv_idle, spv_busy, spv_done;
    logic spv_fault, spv_irq;
    logic [6:0] spv_idx;
    logic [31:0] spv_wdata, spv_res;
    logic [7:0] spv_len;

    // 3-level fanout-4 tree on `shm_idx_i` / `shm_we_i` so input fanout <= 4 (`0.0 FO4` load!)
    logic [3:0][7:0]  idx_l1;
    logic [15:0][7:0] idx_l2;
    logic [63:0][7:0] idx_l3;
    logic [3:0]       we_l1;
    logic [15:0]      we_l2;
    logic [63:0]      we_l3;
    wire shm_wr_idle_w = (state_q == Idle) && shm_we_i;
    for (genvar g1 = 0; g1 < 4; g1++) begin : g_ix1
      assign idx_l1[g1] = shm_idx_i;
      assign we_l1[g1]  = shm_wr_idle_w;
      for (genvar g2 = 0; g2 < 4; g2++) begin : g_ix2
        assign idx_l2[g1*4 + g2] = idx_l1[g1];
        assign we_l2[g1*4 + g2]  = we_l1[g1];
        for (genvar g3 = 0; g3 < 4; g3++) begin : g_ix3
          assign idx_l3[g1*16 + g2*4 + g3] = idx_l2[g1*4 + g2];
          assign we_l3[g1*16 + g2*4 + g3]  = we_l2[g1*4 + g2];
        end
      end
    end

    for (genvar gb = 0; gb < 64; gb++) begin : g_bk
      logic [31:0] mem_q [4];
      wire bk_hit = we_l3[gb] && (idx_l3[gb][7:2] == 6'(gb));
      for (genvar gw = 0; gw < 4; gw++) begin : g_wd
        wire wd_en = bk_hit && (idx_l3[gb][1:0] == 2'(gw));
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) mem_q[gw] <= '0;
          else if (wd_en) mem_q[gw] <= shm_wdata_i;
        end
      end
    end

    // Two-stage 16x16 combinational read mux (`<= 10 FO4` total!)
    logic [15:0][31:0] grp_rdata_w;
      always_comb begin
        unique case (idx_l2[0][3:0])
          4'd0: grp_rdata_w[0] = shm_head_q;
          4'd1: grp_rdata_w[0] = g_bk[0].mem_q[1];
          4'd2: grp_rdata_w[0] = g_bk[0].mem_q[2];
          4'd3: grp_rdata_w[0] = g_bk[0].mem_q[3];
          4'd4: grp_rdata_w[0] = g_bk[1].mem_q[0];
          4'd5: grp_rdata_w[0] = g_bk[1].mem_q[1];
          4'd6: grp_rdata_w[0] = g_bk[1].mem_q[2];
          4'd7: grp_rdata_w[0] = g_bk[1].mem_q[3];
          4'd8: grp_rdata_w[0] = g_bk[2].mem_q[0];
          4'd9: grp_rdata_w[0] = g_bk[2].mem_q[1];
          4'd10: grp_rdata_w[0] = g_bk[2].mem_q[2];
          4'd11: grp_rdata_w[0] = g_bk[2].mem_q[3];
          4'd12: grp_rdata_w[0] = g_bk[3].mem_q[0];
          4'd13: grp_rdata_w[0] = g_bk[3].mem_q[1];
          4'd14: grp_rdata_w[0] = g_bk[3].mem_q[2];
          default: grp_rdata_w[0] = g_bk[3].mem_q[3];
        endcase
      end
      always_comb begin
        unique case (idx_l2[1][3:0])
          4'd0: grp_rdata_w[1] = shm_tail_q;
          4'd1: grp_rdata_w[1] = g_bk[4].mem_q[1];
          4'd2: grp_rdata_w[1] = g_bk[4].mem_q[2];
          4'd3: grp_rdata_w[1] = g_bk[4].mem_q[3];
          4'd4: grp_rdata_w[1] = g_bk[5].mem_q[0];
          4'd5: grp_rdata_w[1] = g_bk[5].mem_q[1];
          4'd6: grp_rdata_w[1] = g_bk[5].mem_q[2];
          4'd7: grp_rdata_w[1] = g_bk[5].mem_q[3];
          4'd8: grp_rdata_w[1] = g_bk[6].mem_q[0];
          4'd9: grp_rdata_w[1] = g_bk[6].mem_q[1];
          4'd10: grp_rdata_w[1] = g_bk[6].mem_q[2];
          4'd11: grp_rdata_w[1] = g_bk[6].mem_q[3];
          4'd12: grp_rdata_w[1] = g_bk[7].mem_q[0];
          4'd13: grp_rdata_w[1] = g_bk[7].mem_q[1];
          4'd14: grp_rdata_w[1] = g_bk[7].mem_q[2];
          default: grp_rdata_w[1] = g_bk[7].mem_q[3];
        endcase
      end
      always_comb begin
        unique case (idx_l2[2][3:0])
          4'd0: grp_rdata_w[2] = shm_stat_q;
          4'd1: grp_rdata_w[2] = g_bk[8].mem_q[1];
          4'd2: grp_rdata_w[2] = g_bk[8].mem_q[2];
          4'd3: grp_rdata_w[2] = g_bk[8].mem_q[3];
          4'd4: grp_rdata_w[2] = g_bk[9].mem_q[0];
          4'd5: grp_rdata_w[2] = g_bk[9].mem_q[1];
          4'd6: grp_rdata_w[2] = g_bk[9].mem_q[2];
          4'd7: grp_rdata_w[2] = g_bk[9].mem_q[3];
          4'd8: grp_rdata_w[2] = g_bk[10].mem_q[0];
          4'd9: grp_rdata_w[2] = g_bk[10].mem_q[1];
          4'd10: grp_rdata_w[2] = g_bk[10].mem_q[2];
          4'd11: grp_rdata_w[2] = g_bk[10].mem_q[3];
          4'd12: grp_rdata_w[2] = g_bk[11].mem_q[0];
          4'd13: grp_rdata_w[2] = g_bk[11].mem_q[1];
          4'd14: grp_rdata_w[2] = g_bk[11].mem_q[2];
          default: grp_rdata_w[2] = g_bk[11].mem_q[3];
        endcase
      end
      always_comb begin
        unique case (idx_l2[3][3:0])
          4'd0: grp_rdata_w[3] = g_bk[12].mem_q[0];
          4'd1: grp_rdata_w[3] = g_bk[12].mem_q[1];
          4'd2: grp_rdata_w[3] = g_bk[12].mem_q[2];
          4'd3: grp_rdata_w[3] = g_bk[12].mem_q[3];
          4'd4: grp_rdata_w[3] = g_bk[13].mem_q[0];
          4'd5: grp_rdata_w[3] = g_bk[13].mem_q[1];
          4'd6: grp_rdata_w[3] = g_bk[13].mem_q[2];
          4'd7: grp_rdata_w[3] = g_bk[13].mem_q[3];
          4'd8: grp_rdata_w[3] = g_bk[14].mem_q[0];
          4'd9: grp_rdata_w[3] = g_bk[14].mem_q[1];
          4'd10: grp_rdata_w[3] = g_bk[14].mem_q[2];
          4'd11: grp_rdata_w[3] = g_bk[14].mem_q[3];
          4'd12: grp_rdata_w[3] = g_bk[15].mem_q[0];
          4'd13: grp_rdata_w[3] = g_bk[15].mem_q[1];
          4'd14: grp_rdata_w[3] = g_bk[15].mem_q[2];
          default: grp_rdata_w[3] = g_bk[15].mem_q[3];
        endcase
      end
      always_comb begin
        unique case (idx_l2[4][3:0])
          4'd0: grp_rdata_w[4] = g_bk[16].mem_q[0];
          4'd1: grp_rdata_w[4] = g_bk[16].mem_q[1];
          4'd2: grp_rdata_w[4] = g_bk[16].mem_q[2];
          4'd3: grp_rdata_w[4] = g_bk[16].mem_q[3];
          4'd4: grp_rdata_w[4] = g_bk[17].mem_q[0];
          4'd5: grp_rdata_w[4] = g_bk[17].mem_q[1];
          4'd6: grp_rdata_w[4] = g_bk[17].mem_q[2];
          4'd7: grp_rdata_w[4] = g_bk[17].mem_q[3];
          4'd8: grp_rdata_w[4] = g_bk[18].mem_q[0];
          4'd9: grp_rdata_w[4] = g_bk[18].mem_q[1];
          4'd10: grp_rdata_w[4] = g_bk[18].mem_q[2];
          4'd11: grp_rdata_w[4] = g_bk[18].mem_q[3];
          4'd12: grp_rdata_w[4] = g_bk[19].mem_q[0];
          4'd13: grp_rdata_w[4] = g_bk[19].mem_q[1];
          4'd14: grp_rdata_w[4] = g_bk[19].mem_q[2];
          default: grp_rdata_w[4] = g_bk[19].mem_q[3];
        endcase
      end
      always_comb begin
        unique case (idx_l2[5][3:0])
          4'd0: grp_rdata_w[5] = g_bk[20].mem_q[0];
          4'd1: grp_rdata_w[5] = g_bk[20].mem_q[1];
          4'd2: grp_rdata_w[5] = g_bk[20].mem_q[2];
          4'd3: grp_rdata_w[5] = g_bk[20].mem_q[3];
          4'd4: grp_rdata_w[5] = g_bk[21].mem_q[0];
          4'd5: grp_rdata_w[5] = g_bk[21].mem_q[1];
          4'd6: grp_rdata_w[5] = g_bk[21].mem_q[2];
          4'd7: grp_rdata_w[5] = g_bk[21].mem_q[3];
          4'd8: grp_rdata_w[5] = g_bk[22].mem_q[0];
          4'd9: grp_rdata_w[5] = g_bk[22].mem_q[1];
          4'd10: grp_rdata_w[5] = g_bk[22].mem_q[2];
          4'd11: grp_rdata_w[5] = g_bk[22].mem_q[3];
          4'd12: grp_rdata_w[5] = g_bk[23].mem_q[0];
          4'd13: grp_rdata_w[5] = g_bk[23].mem_q[1];
          4'd14: grp_rdata_w[5] = g_bk[23].mem_q[2];
          default: grp_rdata_w[5] = g_bk[23].mem_q[3];
        endcase
      end
      always_comb begin
        unique case (idx_l2[6][3:0])
          4'd0: grp_rdata_w[6] = g_bk[24].mem_q[0];
          4'd1: grp_rdata_w[6] = g_bk[24].mem_q[1];
          4'd2: grp_rdata_w[6] = g_bk[24].mem_q[2];
          4'd3: grp_rdata_w[6] = g_bk[24].mem_q[3];
          4'd4: grp_rdata_w[6] = g_bk[25].mem_q[0];
          4'd5: grp_rdata_w[6] = g_bk[25].mem_q[1];
          4'd6: grp_rdata_w[6] = g_bk[25].mem_q[2];
          4'd7: grp_rdata_w[6] = g_bk[25].mem_q[3];
          4'd8: grp_rdata_w[6] = g_bk[26].mem_q[0];
          4'd9: grp_rdata_w[6] = g_bk[26].mem_q[1];
          4'd10: grp_rdata_w[6] = g_bk[26].mem_q[2];
          4'd11: grp_rdata_w[6] = g_bk[26].mem_q[3];
          4'd12: grp_rdata_w[6] = g_bk[27].mem_q[0];
          4'd13: grp_rdata_w[6] = g_bk[27].mem_q[1];
          4'd14: grp_rdata_w[6] = g_bk[27].mem_q[2];
          default: grp_rdata_w[6] = g_bk[27].mem_q[3];
        endcase
      end
      always_comb begin
        unique case (idx_l2[7][3:0])
          4'd0: grp_rdata_w[7] = g_bk[28].mem_q[0];
          4'd1: grp_rdata_w[7] = g_bk[28].mem_q[1];
          4'd2: grp_rdata_w[7] = g_bk[28].mem_q[2];
          4'd3: grp_rdata_w[7] = g_bk[28].mem_q[3];
          4'd4: grp_rdata_w[7] = g_bk[29].mem_q[0];
          4'd5: grp_rdata_w[7] = g_bk[29].mem_q[1];
          4'd6: grp_rdata_w[7] = g_bk[29].mem_q[2];
          4'd7: grp_rdata_w[7] = g_bk[29].mem_q[3];
          4'd8: grp_rdata_w[7] = g_bk[30].mem_q[0];
          4'd9: grp_rdata_w[7] = g_bk[30].mem_q[1];
          4'd10: grp_rdata_w[7] = g_bk[30].mem_q[2];
          4'd11: grp_rdata_w[7] = g_bk[30].mem_q[3];
          4'd12: grp_rdata_w[7] = g_bk[31].mem_q[0];
          4'd13: grp_rdata_w[7] = g_bk[31].mem_q[1];
          4'd14: grp_rdata_w[7] = g_bk[31].mem_q[2];
          default: grp_rdata_w[7] = g_bk[31].mem_q[3];
        endcase
      end
      always_comb begin
        unique case (idx_l2[8][3:0])
          4'd0: grp_rdata_w[8] = g_bk[32].mem_q[0];
          4'd1: grp_rdata_w[8] = g_bk[32].mem_q[1];
          4'd2: grp_rdata_w[8] = g_bk[32].mem_q[2];
          4'd3: grp_rdata_w[8] = g_bk[32].mem_q[3];
          4'd4: grp_rdata_w[8] = g_bk[33].mem_q[0];
          4'd5: grp_rdata_w[8] = g_bk[33].mem_q[1];
          4'd6: grp_rdata_w[8] = g_bk[33].mem_q[2];
          4'd7: grp_rdata_w[8] = g_bk[33].mem_q[3];
          4'd8: grp_rdata_w[8] = g_bk[34].mem_q[0];
          4'd9: grp_rdata_w[8] = g_bk[34].mem_q[1];
          4'd10: grp_rdata_w[8] = g_bk[34].mem_q[2];
          4'd11: grp_rdata_w[8] = g_bk[34].mem_q[3];
          4'd12: grp_rdata_w[8] = g_bk[35].mem_q[0];
          4'd13: grp_rdata_w[8] = g_bk[35].mem_q[1];
          4'd14: grp_rdata_w[8] = g_bk[35].mem_q[2];
          default: grp_rdata_w[8] = g_bk[35].mem_q[3];
        endcase
      end
      always_comb begin
        unique case (idx_l2[9][3:0])
          4'd0: grp_rdata_w[9] = g_bk[36].mem_q[0];
          4'd1: grp_rdata_w[9] = g_bk[36].mem_q[1];
          4'd2: grp_rdata_w[9] = g_bk[36].mem_q[2];
          4'd3: grp_rdata_w[9] = g_bk[36].mem_q[3];
          4'd4: grp_rdata_w[9] = g_bk[37].mem_q[0];
          4'd5: grp_rdata_w[9] = g_bk[37].mem_q[1];
          4'd6: grp_rdata_w[9] = g_bk[37].mem_q[2];
          4'd7: grp_rdata_w[9] = g_bk[37].mem_q[3];
          4'd8: grp_rdata_w[9] = g_bk[38].mem_q[0];
          4'd9: grp_rdata_w[9] = g_bk[38].mem_q[1];
          4'd10: grp_rdata_w[9] = g_bk[38].mem_q[2];
          4'd11: grp_rdata_w[9] = g_bk[38].mem_q[3];
          4'd12: grp_rdata_w[9] = g_bk[39].mem_q[0];
          4'd13: grp_rdata_w[9] = g_bk[39].mem_q[1];
          4'd14: grp_rdata_w[9] = g_bk[39].mem_q[2];
          default: grp_rdata_w[9] = g_bk[39].mem_q[3];
        endcase
      end
      always_comb begin
        unique case (idx_l2[10][3:0])
          4'd0: grp_rdata_w[10] = g_bk[40].mem_q[0];
          4'd1: grp_rdata_w[10] = g_bk[40].mem_q[1];
          4'd2: grp_rdata_w[10] = g_bk[40].mem_q[2];
          4'd3: grp_rdata_w[10] = g_bk[40].mem_q[3];
          4'd4: grp_rdata_w[10] = g_bk[41].mem_q[0];
          4'd5: grp_rdata_w[10] = g_bk[41].mem_q[1];
          4'd6: grp_rdata_w[10] = g_bk[41].mem_q[2];
          4'd7: grp_rdata_w[10] = g_bk[41].mem_q[3];
          4'd8: grp_rdata_w[10] = g_bk[42].mem_q[0];
          4'd9: grp_rdata_w[10] = g_bk[42].mem_q[1];
          4'd10: grp_rdata_w[10] = g_bk[42].mem_q[2];
          4'd11: grp_rdata_w[10] = g_bk[42].mem_q[3];
          4'd12: grp_rdata_w[10] = g_bk[43].mem_q[0];
          4'd13: grp_rdata_w[10] = g_bk[43].mem_q[1];
          4'd14: grp_rdata_w[10] = g_bk[43].mem_q[2];
          default: grp_rdata_w[10] = g_bk[43].mem_q[3];
        endcase
      end
      always_comb begin
        unique case (idx_l2[11][3:0])
          4'd0: grp_rdata_w[11] = g_bk[44].mem_q[0];
          4'd1: grp_rdata_w[11] = g_bk[44].mem_q[1];
          4'd2: grp_rdata_w[11] = g_bk[44].mem_q[2];
          4'd3: grp_rdata_w[11] = g_bk[44].mem_q[3];
          4'd4: grp_rdata_w[11] = g_bk[45].mem_q[0];
          4'd5: grp_rdata_w[11] = g_bk[45].mem_q[1];
          4'd6: grp_rdata_w[11] = g_bk[45].mem_q[2];
          4'd7: grp_rdata_w[11] = g_bk[45].mem_q[3];
          4'd8: grp_rdata_w[11] = g_bk[46].mem_q[0];
          4'd9: grp_rdata_w[11] = g_bk[46].mem_q[1];
          4'd10: grp_rdata_w[11] = g_bk[46].mem_q[2];
          4'd11: grp_rdata_w[11] = g_bk[46].mem_q[3];
          4'd12: grp_rdata_w[11] = g_bk[47].mem_q[0];
          4'd13: grp_rdata_w[11] = g_bk[47].mem_q[1];
          4'd14: grp_rdata_w[11] = g_bk[47].mem_q[2];
          default: grp_rdata_w[11] = g_bk[47].mem_q[3];
        endcase
      end
      always_comb begin
        unique case (idx_l2[12][3:0])
          4'd0: grp_rdata_w[12] = g_bk[48].mem_q[0];
          4'd1: grp_rdata_w[12] = g_bk[48].mem_q[1];
          4'd2: grp_rdata_w[12] = g_bk[48].mem_q[2];
          4'd3: grp_rdata_w[12] = g_bk[48].mem_q[3];
          4'd4: grp_rdata_w[12] = g_bk[49].mem_q[0];
          4'd5: grp_rdata_w[12] = g_bk[49].mem_q[1];
          4'd6: grp_rdata_w[12] = g_bk[49].mem_q[2];
          4'd7: grp_rdata_w[12] = g_bk[49].mem_q[3];
          4'd8: grp_rdata_w[12] = g_bk[50].mem_q[0];
          4'd9: grp_rdata_w[12] = g_bk[50].mem_q[1];
          4'd10: grp_rdata_w[12] = g_bk[50].mem_q[2];
          4'd11: grp_rdata_w[12] = g_bk[50].mem_q[3];
          4'd12: grp_rdata_w[12] = g_bk[51].mem_q[0];
          4'd13: grp_rdata_w[12] = g_bk[51].mem_q[1];
          4'd14: grp_rdata_w[12] = g_bk[51].mem_q[2];
          default: grp_rdata_w[12] = g_bk[51].mem_q[3];
        endcase
      end
      always_comb begin
        unique case (idx_l2[13][3:0])
          4'd0: grp_rdata_w[13] = g_bk[52].mem_q[0];
          4'd1: grp_rdata_w[13] = g_bk[52].mem_q[1];
          4'd2: grp_rdata_w[13] = g_bk[52].mem_q[2];
          4'd3: grp_rdata_w[13] = g_bk[52].mem_q[3];
          4'd4: grp_rdata_w[13] = g_bk[53].mem_q[0];
          4'd5: grp_rdata_w[13] = g_bk[53].mem_q[1];
          4'd6: grp_rdata_w[13] = g_bk[53].mem_q[2];
          4'd7: grp_rdata_w[13] = g_bk[53].mem_q[3];
          4'd8: grp_rdata_w[13] = g_bk[54].mem_q[0];
          4'd9: grp_rdata_w[13] = g_bk[54].mem_q[1];
          4'd10: grp_rdata_w[13] = g_bk[54].mem_q[2];
          4'd11: grp_rdata_w[13] = g_bk[54].mem_q[3];
          4'd12: grp_rdata_w[13] = g_bk[55].mem_q[0];
          4'd13: grp_rdata_w[13] = g_bk[55].mem_q[1];
          4'd14: grp_rdata_w[13] = g_bk[55].mem_q[2];
          default: grp_rdata_w[13] = g_bk[55].mem_q[3];
        endcase
      end
      always_comb begin
        unique case (idx_l2[14][3:0])
          4'd0: grp_rdata_w[14] = g_bk[56].mem_q[0];
          4'd1: grp_rdata_w[14] = g_bk[56].mem_q[1];
          4'd2: grp_rdata_w[14] = g_bk[56].mem_q[2];
          4'd3: grp_rdata_w[14] = g_bk[56].mem_q[3];
          4'd4: grp_rdata_w[14] = g_bk[57].mem_q[0];
          4'd5: grp_rdata_w[14] = g_bk[57].mem_q[1];
          4'd6: grp_rdata_w[14] = g_bk[57].mem_q[2];
          4'd7: grp_rdata_w[14] = g_bk[57].mem_q[3];
          4'd8: grp_rdata_w[14] = g_bk[58].mem_q[0];
          4'd9: grp_rdata_w[14] = g_bk[58].mem_q[1];
          4'd10: grp_rdata_w[14] = g_bk[58].mem_q[2];
          4'd11: grp_rdata_w[14] = g_bk[58].mem_q[3];
          4'd12: grp_rdata_w[14] = g_bk[59].mem_q[0];
          4'd13: grp_rdata_w[14] = g_bk[59].mem_q[1];
          4'd14: grp_rdata_w[14] = g_bk[59].mem_q[2];
          default: grp_rdata_w[14] = g_bk[59].mem_q[3];
        endcase
      end
      always_comb begin
        unique case (idx_l2[15][3:0])
          4'd0: grp_rdata_w[15] = g_bk[60].mem_q[0];
          4'd1: grp_rdata_w[15] = g_bk[60].mem_q[1];
          4'd2: grp_rdata_w[15] = g_bk[60].mem_q[2];
          4'd3: grp_rdata_w[15] = g_bk[60].mem_q[3];
          4'd4: grp_rdata_w[15] = g_bk[61].mem_q[0];
          4'd5: grp_rdata_w[15] = g_bk[61].mem_q[1];
          4'd6: grp_rdata_w[15] = g_bk[61].mem_q[2];
          4'd7: grp_rdata_w[15] = g_bk[61].mem_q[3];
          4'd8: grp_rdata_w[15] = g_bk[62].mem_q[0];
          4'd9: grp_rdata_w[15] = g_bk[62].mem_q[1];
          4'd10: grp_rdata_w[15] = g_bk[62].mem_q[2];
          4'd11: grp_rdata_w[15] = g_bk[62].mem_q[3];
          4'd12: grp_rdata_w[15] = g_bk[63].mem_q[0];
          4'd13: grp_rdata_w[15] = g_bk[63].mem_q[1];
          4'd14: grp_rdata_w[15] = g_bk[63].mem_q[2];
          default: grp_rdata_w[15] = g_bk[63].mem_q[3];
        endcase
      end
    always_comb begin
      unique case (idx_l1[0][7:4])
        4'd0: shm_rdata_o = grp_rdata_w[0];
        4'd1: shm_rdata_o = grp_rdata_w[1];
        4'd2: shm_rdata_o = grp_rdata_w[2];
        4'd3: shm_rdata_o = grp_rdata_w[3];
        4'd4: shm_rdata_o = grp_rdata_w[4];
        4'd5: shm_rdata_o = grp_rdata_w[5];
        4'd6: shm_rdata_o = grp_rdata_w[6];
        4'd7: shm_rdata_o = grp_rdata_w[7];
        4'd8: shm_rdata_o = grp_rdata_w[8];
        4'd9: shm_rdata_o = grp_rdata_w[9];
        4'd10: shm_rdata_o = grp_rdata_w[10];
        4'd11: shm_rdata_o = grp_rdata_w[11];
        4'd12: shm_rdata_o = grp_rdata_w[12];
        4'd13: shm_rdata_o = grp_rdata_w[13];
        4'd14: shm_rdata_o = grp_rdata_w[14];
        default: shm_rdata_o = grp_rdata_w[15];
      endcase
    end

    assign req_ready_o = (state_q == Idle) && rst_ni;
    assign cpl_valid_o = (state_q == Done) || (state_q == Fault);
    assign cpl_o       = cpl_valid_o ? cpl_q : apu_vnp_cpl_t'('0);
    assign vnp_o       = rec_q;
    assign irq_o       = (state_q == Done) && rec_q.valid;
    assign result_o    = result_q;
    assign head        = shm_head_q;
    assign tail        = shm_tail_q;
    assign delta       = 32'd0;
    assign enc_ack     = (state_q == WaitEnc);
    assign spv_idx     = load_q[6:0];
    assign spv_len     = n_q;
    assign spv_we      = (state_q == Load);
    assign spv_commit  = (state_q == Commit);
    assign spv_start   = (state_q == Kick);
    assign enc_we      = (state_q == Copy);
    assign enc_idx     = copy_q;
    assign enc_req     = (state_q == FireEnc);

    always_comb begin
      unique case (spv_idx)
        7'd0: spv_wdata = g_bk[15].mem_q[2];
        7'd1: spv_wdata = g_bk[15].mem_q[3];
        7'd2: spv_wdata = g_bk[16].mem_q[0];
        7'd3: spv_wdata = g_bk[16].mem_q[1];
        7'd4: spv_wdata = g_bk[16].mem_q[2];
        7'd5: spv_wdata = g_bk[16].mem_q[3];
        7'd6: spv_wdata = g_bk[17].mem_q[0];
        7'd7: spv_wdata = g_bk[17].mem_q[1];
        7'd8: spv_wdata = g_bk[17].mem_q[2];
        7'd9: spv_wdata = g_bk[17].mem_q[3];
        7'd10: spv_wdata = g_bk[18].mem_q[0];
        7'd11: spv_wdata = g_bk[18].mem_q[1];
        7'd12: spv_wdata = g_bk[18].mem_q[2];
        7'd13: spv_wdata = g_bk[18].mem_q[3];
        7'd14: spv_wdata = g_bk[19].mem_q[0];
        7'd15: spv_wdata = g_bk[19].mem_q[1];
        7'd16: spv_wdata = g_bk[19].mem_q[2];
        7'd17: spv_wdata = g_bk[19].mem_q[3];
        7'd18: spv_wdata = g_bk[20].mem_q[0];
        7'd19: spv_wdata = g_bk[20].mem_q[1];
        7'd20: spv_wdata = g_bk[20].mem_q[2];
        7'd21: spv_wdata = g_bk[20].mem_q[3];
        7'd22: spv_wdata = g_bk[21].mem_q[0];
        7'd23: spv_wdata = g_bk[21].mem_q[1];
        7'd24: spv_wdata = g_bk[21].mem_q[2];
        7'd25: spv_wdata = g_bk[21].mem_q[3];
        7'd26: spv_wdata = g_bk[22].mem_q[0];
        7'd27: spv_wdata = g_bk[22].mem_q[1];
        7'd28: spv_wdata = g_bk[22].mem_q[2];
        7'd29: spv_wdata = g_bk[22].mem_q[3];
        7'd30: spv_wdata = g_bk[23].mem_q[0];
        7'd31: spv_wdata = g_bk[23].mem_q[1];
        7'd32: spv_wdata = g_bk[23].mem_q[2];
        7'd33: spv_wdata = g_bk[23].mem_q[3];
        7'd34: spv_wdata = g_bk[24].mem_q[0];
        7'd35: spv_wdata = g_bk[24].mem_q[1];
        7'd36: spv_wdata = g_bk[24].mem_q[2];
        7'd37: spv_wdata = g_bk[24].mem_q[3];
        7'd38: spv_wdata = g_bk[25].mem_q[0];
        7'd39: spv_wdata = g_bk[25].mem_q[1];
        7'd40: spv_wdata = g_bk[25].mem_q[2];
        7'd41: spv_wdata = g_bk[25].mem_q[3];
        7'd42: spv_wdata = g_bk[26].mem_q[0];
        7'd43: spv_wdata = g_bk[26].mem_q[1];
        7'd44: spv_wdata = g_bk[26].mem_q[2];
        7'd45: spv_wdata = g_bk[26].mem_q[3];
        7'd46: spv_wdata = g_bk[27].mem_q[0];
        7'd47: spv_wdata = g_bk[27].mem_q[1];
        7'd48: spv_wdata = g_bk[27].mem_q[2];
        7'd49: spv_wdata = g_bk[27].mem_q[3];
        7'd50: spv_wdata = g_bk[28].mem_q[0];
        7'd51: spv_wdata = g_bk[28].mem_q[1];
        7'd52: spv_wdata = g_bk[28].mem_q[2];
        7'd53: spv_wdata = g_bk[28].mem_q[3];
        7'd54: spv_wdata = g_bk[29].mem_q[0];
        7'd55: spv_wdata = g_bk[29].mem_q[1];
        7'd56: spv_wdata = g_bk[29].mem_q[2];
        7'd57: spv_wdata = g_bk[29].mem_q[3];
        7'd58: spv_wdata = g_bk[30].mem_q[0];
        7'd59: spv_wdata = g_bk[30].mem_q[1];
        7'd60: spv_wdata = g_bk[30].mem_q[2];
        7'd61: spv_wdata = g_bk[30].mem_q[3];
        7'd62: spv_wdata = g_bk[31].mem_q[0];
        7'd63: spv_wdata = g_bk[31].mem_q[1];
        7'd64: spv_wdata = g_bk[31].mem_q[2];
        7'd65: spv_wdata = g_bk[31].mem_q[3];
        7'd66: spv_wdata = g_bk[32].mem_q[0];
        7'd67: spv_wdata = g_bk[32].mem_q[1];
        7'd68: spv_wdata = g_bk[32].mem_q[2];
        7'd69: spv_wdata = g_bk[32].mem_q[3];
        7'd70: spv_wdata = g_bk[33].mem_q[0];
        7'd71: spv_wdata = g_bk[33].mem_q[1];
        7'd72: spv_wdata = g_bk[33].mem_q[2];
        7'd73: spv_wdata = g_bk[33].mem_q[3];
        7'd74: spv_wdata = g_bk[34].mem_q[0];
        7'd75: spv_wdata = g_bk[34].mem_q[1];
        7'd76: spv_wdata = g_bk[34].mem_q[2];
        7'd77: spv_wdata = g_bk[34].mem_q[3];
        7'd78: spv_wdata = g_bk[35].mem_q[0];
        7'd79: spv_wdata = g_bk[35].mem_q[1];
        7'd80: spv_wdata = g_bk[35].mem_q[2];
        7'd81: spv_wdata = g_bk[35].mem_q[3];
        7'd82: spv_wdata = g_bk[36].mem_q[0];
        7'd83: spv_wdata = g_bk[36].mem_q[1];
        7'd84: spv_wdata = g_bk[36].mem_q[2];
        7'd85: spv_wdata = g_bk[36].mem_q[3];
        7'd86: spv_wdata = g_bk[37].mem_q[0];
        7'd87: spv_wdata = g_bk[37].mem_q[1];
        7'd88: spv_wdata = g_bk[37].mem_q[2];
        7'd89: spv_wdata = g_bk[37].mem_q[3];
        7'd90: spv_wdata = g_bk[38].mem_q[0];
        7'd91: spv_wdata = g_bk[38].mem_q[1];
        7'd92: spv_wdata = g_bk[38].mem_q[2];
        7'd93: spv_wdata = g_bk[38].mem_q[3];
        7'd94: spv_wdata = g_bk[39].mem_q[0];
        7'd95: spv_wdata = g_bk[39].mem_q[1];
        7'd96: spv_wdata = g_bk[39].mem_q[2];
        7'd97: spv_wdata = g_bk[39].mem_q[3];
        7'd98: spv_wdata = g_bk[40].mem_q[0];
        7'd99: spv_wdata = g_bk[40].mem_q[1];
        7'd100: spv_wdata = g_bk[40].mem_q[2];
        7'd101: spv_wdata = g_bk[40].mem_q[3];
        7'd102: spv_wdata = g_bk[41].mem_q[0];
        7'd103: spv_wdata = g_bk[41].mem_q[1];
        7'd104: spv_wdata = g_bk[41].mem_q[2];
        7'd105: spv_wdata = g_bk[41].mem_q[3];
        7'd106: spv_wdata = g_bk[42].mem_q[0];
        7'd107: spv_wdata = g_bk[42].mem_q[1];
        7'd108: spv_wdata = g_bk[42].mem_q[2];
        7'd109: spv_wdata = g_bk[42].mem_q[3];
        7'd110: spv_wdata = g_bk[43].mem_q[0];
        7'd111: spv_wdata = g_bk[43].mem_q[1];
        7'd112: spv_wdata = g_bk[43].mem_q[2];
        7'd113: spv_wdata = g_bk[43].mem_q[3];
        7'd114: spv_wdata = g_bk[44].mem_q[0];
        7'd115: spv_wdata = g_bk[44].mem_q[1];
        7'd116: spv_wdata = g_bk[44].mem_q[2];
        7'd117: spv_wdata = g_bk[44].mem_q[3];
        7'd118: spv_wdata = g_bk[45].mem_q[0];
        7'd119: spv_wdata = g_bk[45].mem_q[1];
        7'd120: spv_wdata = g_bk[45].mem_q[2];
        7'd121: spv_wdata = g_bk[45].mem_q[3];
        7'd122: spv_wdata = g_bk[46].mem_q[0];
        7'd123: spv_wdata = g_bk[46].mem_q[1];
        7'd124: spv_wdata = g_bk[46].mem_q[2];
        7'd125: spv_wdata = g_bk[46].mem_q[3];
        7'd126: spv_wdata = g_bk[47].mem_q[0];
        default: spv_wdata = g_bk[47].mem_q[1];
      endcase
      unique case (copy_q)
        8'd0: enc_wdata = g_bk[12].mem_q[0];
        8'd1: enc_wdata = g_bk[12].mem_q[1];
        8'd2: enc_wdata = g_bk[12].mem_q[2];
        8'd3: enc_wdata = g_bk[12].mem_q[3];
        8'd4: enc_wdata = g_bk[13].mem_q[0];
        8'd5: enc_wdata = g_bk[13].mem_q[1];
        8'd6: enc_wdata = g_bk[13].mem_q[2];
        8'd7: enc_wdata = g_bk[13].mem_q[3];
        8'd8: enc_wdata = g_bk[14].mem_q[0];
        8'd9: enc_wdata = g_bk[14].mem_q[1];
        8'd10: enc_wdata = g_bk[14].mem_q[2];
        8'd11: enc_wdata = g_bk[14].mem_q[3];
        8'd12: enc_wdata = g_bk[15].mem_q[0];
        8'd13: enc_wdata = g_bk[15].mem_q[1];
        8'd14: enc_wdata = g_bk[15].mem_q[2];
        8'd15: enc_wdata = g_bk[15].mem_q[3];
        8'd16: enc_wdata = g_bk[16].mem_q[0];
        8'd17: enc_wdata = g_bk[16].mem_q[1];
        8'd18: enc_wdata = g_bk[16].mem_q[2];
        8'd19: enc_wdata = g_bk[16].mem_q[3];
        8'd20: enc_wdata = g_bk[17].mem_q[0];
        8'd21: enc_wdata = g_bk[17].mem_q[1];
        8'd22: enc_wdata = g_bk[17].mem_q[2];
        8'd23: enc_wdata = g_bk[17].mem_q[3];
        8'd24: enc_wdata = g_bk[18].mem_q[0];
        8'd25: enc_wdata = g_bk[18].mem_q[1];
        8'd26: enc_wdata = g_bk[18].mem_q[2];
        8'd27: enc_wdata = g_bk[18].mem_q[3];
        8'd28: enc_wdata = g_bk[19].mem_q[0];
        8'd29: enc_wdata = g_bk[19].mem_q[1];
        8'd30: enc_wdata = g_bk[19].mem_q[2];
        8'd31: enc_wdata = g_bk[19].mem_q[3];
        8'd32: enc_wdata = g_bk[20].mem_q[0];
        8'd33: enc_wdata = g_bk[20].mem_q[1];
        8'd34: enc_wdata = g_bk[20].mem_q[2];
        8'd35: enc_wdata = g_bk[20].mem_q[3];
        8'd36: enc_wdata = g_bk[21].mem_q[0];
        8'd37: enc_wdata = g_bk[21].mem_q[1];
        8'd38: enc_wdata = g_bk[21].mem_q[2];
        8'd39: enc_wdata = g_bk[21].mem_q[3];
        8'd40: enc_wdata = g_bk[22].mem_q[0];
        8'd41: enc_wdata = g_bk[22].mem_q[1];
        8'd42: enc_wdata = g_bk[22].mem_q[2];
        8'd43: enc_wdata = g_bk[22].mem_q[3];
        8'd44: enc_wdata = g_bk[23].mem_q[0];
        8'd45: enc_wdata = g_bk[23].mem_q[1];
        8'd46: enc_wdata = g_bk[23].mem_q[2];
        8'd47: enc_wdata = g_bk[23].mem_q[3];
        8'd48: enc_wdata = g_bk[24].mem_q[0];
        8'd49: enc_wdata = g_bk[24].mem_q[1];
        8'd50: enc_wdata = g_bk[24].mem_q[2];
        8'd51: enc_wdata = g_bk[24].mem_q[3];
        8'd52: enc_wdata = g_bk[25].mem_q[0];
        8'd53: enc_wdata = g_bk[25].mem_q[1];
        8'd54: enc_wdata = g_bk[25].mem_q[2];
        8'd55: enc_wdata = g_bk[25].mem_q[3];
        8'd56: enc_wdata = g_bk[26].mem_q[0];
        8'd57: enc_wdata = g_bk[26].mem_q[1];
        8'd58: enc_wdata = g_bk[26].mem_q[2];
        8'd59: enc_wdata = g_bk[26].mem_q[3];
        8'd60: enc_wdata = g_bk[27].mem_q[0];
        8'd61: enc_wdata = g_bk[27].mem_q[1];
        8'd62: enc_wdata = g_bk[27].mem_q[2];
        8'd63: enc_wdata = g_bk[27].mem_q[3];
        8'd64: enc_wdata = g_bk[28].mem_q[0];
        8'd65: enc_wdata = g_bk[28].mem_q[1];
        8'd66: enc_wdata = g_bk[28].mem_q[2];
        8'd67: enc_wdata = g_bk[28].mem_q[3];
        8'd68: enc_wdata = g_bk[29].mem_q[0];
        8'd69: enc_wdata = g_bk[29].mem_q[1];
        8'd70: enc_wdata = g_bk[29].mem_q[2];
        8'd71: enc_wdata = g_bk[29].mem_q[3];
        8'd72: enc_wdata = g_bk[30].mem_q[0];
        8'd73: enc_wdata = g_bk[30].mem_q[1];
        8'd74: enc_wdata = g_bk[30].mem_q[2];
        8'd75: enc_wdata = g_bk[30].mem_q[3];
        8'd76: enc_wdata = g_bk[31].mem_q[0];
        8'd77: enc_wdata = g_bk[31].mem_q[1];
        8'd78: enc_wdata = g_bk[31].mem_q[2];
        8'd79: enc_wdata = g_bk[31].mem_q[3];
        8'd80: enc_wdata = g_bk[32].mem_q[0];
        8'd81: enc_wdata = g_bk[32].mem_q[1];
        8'd82: enc_wdata = g_bk[32].mem_q[2];
        8'd83: enc_wdata = g_bk[32].mem_q[3];
        8'd84: enc_wdata = g_bk[33].mem_q[0];
        8'd85: enc_wdata = g_bk[33].mem_q[1];
        8'd86: enc_wdata = g_bk[33].mem_q[2];
        8'd87: enc_wdata = g_bk[33].mem_q[3];
        8'd88: enc_wdata = g_bk[34].mem_q[0];
        8'd89: enc_wdata = g_bk[34].mem_q[1];
        8'd90: enc_wdata = g_bk[34].mem_q[2];
        8'd91: enc_wdata = g_bk[34].mem_q[3];
        8'd92: enc_wdata = g_bk[35].mem_q[0];
        8'd93: enc_wdata = g_bk[35].mem_q[1];
        8'd94: enc_wdata = g_bk[35].mem_q[2];
        8'd95: enc_wdata = g_bk[35].mem_q[3];
        8'd96: enc_wdata = g_bk[36].mem_q[0];
        8'd97: enc_wdata = g_bk[36].mem_q[1];
        8'd98: enc_wdata = g_bk[36].mem_q[2];
        8'd99: enc_wdata = g_bk[36].mem_q[3];
        8'd100: enc_wdata = g_bk[37].mem_q[0];
        8'd101: enc_wdata = g_bk[37].mem_q[1];
        8'd102: enc_wdata = g_bk[37].mem_q[2];
        8'd103: enc_wdata = g_bk[37].mem_q[3];
        8'd104: enc_wdata = g_bk[38].mem_q[0];
        8'd105: enc_wdata = g_bk[38].mem_q[1];
        8'd106: enc_wdata = g_bk[38].mem_q[2];
        8'd107: enc_wdata = g_bk[38].mem_q[3];
        8'd108: enc_wdata = g_bk[39].mem_q[0];
        8'd109: enc_wdata = g_bk[39].mem_q[1];
        8'd110: enc_wdata = g_bk[39].mem_q[2];
        8'd111: enc_wdata = g_bk[39].mem_q[3];
        8'd112: enc_wdata = g_bk[40].mem_q[0];
        8'd113: enc_wdata = g_bk[40].mem_q[1];
        8'd114: enc_wdata = g_bk[40].mem_q[2];
        8'd115: enc_wdata = g_bk[40].mem_q[3];
        8'd116: enc_wdata = g_bk[41].mem_q[0];
        8'd117: enc_wdata = g_bk[41].mem_q[1];
        8'd118: enc_wdata = g_bk[41].mem_q[2];
        8'd119: enc_wdata = g_bk[41].mem_q[3];
        8'd120: enc_wdata = g_bk[42].mem_q[0];
        8'd121: enc_wdata = g_bk[42].mem_q[1];
        8'd122: enc_wdata = g_bk[42].mem_q[2];
        8'd123: enc_wdata = g_bk[42].mem_q[3];
        8'd124: enc_wdata = g_bk[43].mem_q[0];
        8'd125: enc_wdata = g_bk[43].mem_q[1];
        8'd126: enc_wdata = g_bk[43].mem_q[2];
        8'd127: enc_wdata = g_bk[43].mem_q[3];
        8'd128: enc_wdata = g_bk[44].mem_q[0];
        8'd129: enc_wdata = g_bk[44].mem_q[1];
        8'd130: enc_wdata = g_bk[44].mem_q[2];
        8'd131: enc_wdata = g_bk[44].mem_q[3];
        8'd132: enc_wdata = g_bk[45].mem_q[0];
        8'd133: enc_wdata = g_bk[45].mem_q[1];
        8'd134: enc_wdata = g_bk[45].mem_q[2];
        8'd135: enc_wdata = g_bk[45].mem_q[3];
        8'd136: enc_wdata = g_bk[46].mem_q[0];
        8'd137: enc_wdata = g_bk[46].mem_q[1];
        8'd138: enc_wdata = g_bk[46].mem_q[2];
        8'd139: enc_wdata = g_bk[46].mem_q[3];
        8'd140: enc_wdata = g_bk[47].mem_q[0];
        8'd141: enc_wdata = g_bk[47].mem_q[1];
        8'd142: enc_wdata = g_bk[47].mem_q[2];
        8'd143: enc_wdata = g_bk[47].mem_q[3];
        8'd144: enc_wdata = g_bk[48].mem_q[0];
        8'd145: enc_wdata = g_bk[48].mem_q[1];
        8'd146: enc_wdata = g_bk[48].mem_q[2];
        8'd147: enc_wdata = g_bk[48].mem_q[3];
        8'd148: enc_wdata = g_bk[49].mem_q[0];
        8'd149: enc_wdata = g_bk[49].mem_q[1];
        8'd150: enc_wdata = g_bk[49].mem_q[2];
        8'd151: enc_wdata = g_bk[49].mem_q[3];
        8'd152: enc_wdata = g_bk[50].mem_q[0];
        8'd153: enc_wdata = g_bk[50].mem_q[1];
        8'd154: enc_wdata = g_bk[50].mem_q[2];
        8'd155: enc_wdata = g_bk[50].mem_q[3];
        8'd156: enc_wdata = g_bk[51].mem_q[0];
        8'd157: enc_wdata = g_bk[51].mem_q[1];
        8'd158: enc_wdata = g_bk[51].mem_q[2];
        8'd159: enc_wdata = g_bk[51].mem_q[3];
        8'd160: enc_wdata = g_bk[52].mem_q[0];
        8'd161: enc_wdata = g_bk[52].mem_q[1];
        8'd162: enc_wdata = g_bk[52].mem_q[2];
        8'd163: enc_wdata = g_bk[52].mem_q[3];
        8'd164: enc_wdata = g_bk[53].mem_q[0];
        8'd165: enc_wdata = g_bk[53].mem_q[1];
        8'd166: enc_wdata = g_bk[53].mem_q[2];
        8'd167: enc_wdata = g_bk[53].mem_q[3];
        8'd168: enc_wdata = g_bk[54].mem_q[0];
        8'd169: enc_wdata = g_bk[54].mem_q[1];
        8'd170: enc_wdata = g_bk[54].mem_q[2];
        8'd171: enc_wdata = g_bk[54].mem_q[3];
        8'd172: enc_wdata = g_bk[55].mem_q[0];
        8'd173: enc_wdata = g_bk[55].mem_q[1];
        8'd174: enc_wdata = g_bk[55].mem_q[2];
        8'd175: enc_wdata = g_bk[55].mem_q[3];
        8'd176: enc_wdata = g_bk[56].mem_q[0];
        8'd177: enc_wdata = g_bk[56].mem_q[1];
        8'd178: enc_wdata = g_bk[56].mem_q[2];
        8'd179: enc_wdata = g_bk[56].mem_q[3];
        8'd180: enc_wdata = g_bk[57].mem_q[0];
        8'd181: enc_wdata = g_bk[57].mem_q[1];
        8'd182: enc_wdata = g_bk[57].mem_q[2];
        8'd183: enc_wdata = g_bk[57].mem_q[3];
        8'd184: enc_wdata = g_bk[58].mem_q[0];
        8'd185: enc_wdata = g_bk[58].mem_q[1];
        8'd186: enc_wdata = g_bk[58].mem_q[2];
        8'd187: enc_wdata = g_bk[58].mem_q[3];
        8'd188: enc_wdata = g_bk[59].mem_q[0];
        8'd189: enc_wdata = g_bk[59].mem_q[1];
        8'd190: enc_wdata = g_bk[59].mem_q[2];
        8'd191: enc_wdata = g_bk[59].mem_q[3];
        8'd192: enc_wdata = g_bk[60].mem_q[0];
        8'd193: enc_wdata = g_bk[60].mem_q[1];
        8'd194: enc_wdata = g_bk[60].mem_q[2];
        8'd195: enc_wdata = g_bk[60].mem_q[3];
        8'd196: enc_wdata = g_bk[61].mem_q[0];
        8'd197: enc_wdata = g_bk[61].mem_q[1];
        8'd198: enc_wdata = g_bk[61].mem_q[2];
        8'd199: enc_wdata = g_bk[61].mem_q[3];
        8'd200: enc_wdata = g_bk[62].mem_q[0];
        8'd201: enc_wdata = g_bk[62].mem_q[1];
        8'd202: enc_wdata = g_bk[62].mem_q[2];
        8'd203: enc_wdata = g_bk[62].mem_q[3];
        8'd204: enc_wdata = g_bk[63].mem_q[0];
        8'd205: enc_wdata = g_bk[63].mem_q[1];
        8'd206: enc_wdata = g_bk[63].mem_q[2];
        default: enc_wdata = g_bk[63].mem_q[3];
      endcase
    end

    g6lc_apu_vnenc #(.Enable(1'b1)) i_enc (
      .clk_i, .rst_ni, .cs_we_i(enc_we), .cs_idx_i(enc_idx),
      .cs_wdata_i(enc_wdata), .cs_rdata_o(enc_rdata),
      .req_valid_i(enc_req), .req_ready_o(enc_rdy),
      .cpl_valid_o(enc_cpl), .cpl_ready_i(enc_ack), .cpl_o(enc_c),
      .vnenc_o(enc_rec)
    );
    g6lc_apu_spirv #(.Enable(1'b1)) i_spv (
      .clk_i, .rst_ni, .prog_we_i(spv_we), .prog_idx_i(spv_idx),
      .prog_wdata_i(spv_wdata), .prog_len_i(spv_len), .commit_i(spv_commit),
      .start_i(spv_start), .in_a_i(in_a_q), .in_b_i(in_b_q),
      .idle_o(spv_idle), .busy_o(spv_busy), .done_o(spv_done),
      .fault_o(spv_fault), .irq_o(spv_irq), .result_o(spv_res)
    );

    wire vnp_bad_hdr_w = (head[1:0] != 2'b00) || (tail != 32'd0) || (|head[31:10]) || (head[9] && (|head[8:0]));
    wire vnp_zero_w    = (head == 32'd0);
    wire vnp_bad_len_w = (head[31:2] == 30'd0) || (head[31:2] > 30'(APU_VNENC_WORDS));
    wire vnp_enc_bad_w = (enc_c.status != APU_VNENC_OK) || !enc_rec.valid || (enc_rec.first_word != APU_SPIRV_MAGIC);
    wire wr_hd_w = shm_wr_idle_w && (idx_l1[1] == 8'd0);
    wire wr_tl_w = shm_wr_idle_w && (idx_l1[2] == 8'd16);
    wire wr_st_w = shm_wr_idle_w && (idx_l1[3] == 8'd32);
    wire copy_done_w = ((copy_q + 8'd1) == dw_q);
    wire load_done_w = ((load_q + 8'd1) == n_q);

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q    <= Idle;
        shm_head_q <= '0;
        shm_tail_q <= '0;
        shm_stat_q <= '0;
        loaded_q   <= 1'b0;
        copy_q     <= '0;
        load_q     <= '0;
        dw_q       <= '0;
        n_q        <= '0;
        in_a_q     <= '0;
        in_b_q     <= '0;
        result_q   <= '0;
        mod_q      <= '0;
        cpl_q      <= '0;
        rec_q      <= '0;
      end else begin
        if (wr_hd_w) shm_head_q <= shm_wdata_i;
        if (wr_tl_w) shm_tail_q <= shm_wdata_i;
        if (wr_st_w) shm_stat_q <= shm_wdata_i;
        unique case (state_q)
          Idle: if (!shm_we_i && req_valid_i) begin
            in_a_q <= in_a_i;
            in_b_q <= in_b_i;
            if (loaded_q) begin
              state_q <= Kick;
            end else begin
              rec_q <= '0;
              unique casez ({vnp_bad_hdr_w, vnp_zero_w, vnp_bad_len_w})
                3'b1??: begin cpl_q.status <= APU_VNP_FAULT; state_q <= Fault; end
                3'b01?: begin shm_stat_q <= APU_VNRING_STATUS_IDLE; cpl_q.status <= APU_VNP_OK; state_q <= Done; end
                3'b001: begin cpl_q.status <= APU_VNP_FAULT; state_q <= Fault; end
                default: begin dw_q <= head[9:2]; copy_q <= '0; state_q <= Copy; end
              endcase
            end
          end
          Copy: begin
            if (copy_done_w) state_q <= FireEnc;
            else copy_q <= copy_q + 8'd1;
          end
          FireEnc: if (enc_rdy) state_q <= WaitEnc;
          WaitEnc: if (enc_cpl) begin
            if (vnp_enc_bad_w) begin
              cpl_q.status <= APU_VNP_FAULT;
              state_q      <= Fault;
            end else begin
              n_q     <= enc_rec.code_words[7:0];
              mod_q   <= enc_rec.module_id;
              load_q  <= '0;
              state_q <= Load;
            end
          end
          Load: begin
            if (load_done_w) state_q <= Commit;
            else load_q <= load_q + 8'd1;
          end
          Commit: state_q <= Kick;
          Kick:   state_q <= WaitEx;
          WaitEx: begin
            if (spv_fault) begin
              cpl_q.status <= APU_VNP_FAULT;
              state_q      <= Fault;
            end else if (spv_irq) begin
              loaded_q       <= 1'b1;
              result_q       <= spv_res;
              shm_tail_q     <= head;
              shm_stat_q     <= APU_VNRING_STATUS_IDLE;
              rec_q.valid    <= 1'b1;
              rec_q.loaded   <= 1'b1;
              rec_q.module_id <= mod_q;
              rec_q.code_words <= {24'd0, n_q};
              rec_q.result   <= spv_res;
              cpl_q.status   <= APU_VNP_OK;
              state_q        <= Done;
            end
          end
          Done:  if (cpl_ready_i) state_q <= Idle;
          Fault: if (cpl_ready_i) state_q <= Idle;
          default: state_q <= Idle;
        endcase
      end
    end

    `ifndef SYNTHESIS
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      cpl_valid_o && !cpl_ready_i |=> cpl_valid_o && $stable(cpl_o));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      cpl_valid_o |-> !req_ready_o);
    `endif
  end
endmodule

// VenusPath (vnp) enable-0 fixture: vn_ring buffer into SpirvSubset.
module g6lc_apu_vnp_fixture
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic shm_we_i,
  input  logic [7:0] shm_idx_i,
  input  logic [31:0] shm_wdata_i,
  output logic [31:0] shm_rdata_o,
  input  logic req_valid_i,
  output logic req_ready_o,
  input  logic [31:0] in_a_i,
  input  logic [31:0] in_b_i,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vnp_cpl_t cpl_o,
  output apu_vnp_t vnp_o,
  output logic irq_o,
  output logic [31:0] result_o
);
  g6lc_apu_vnp #(.Enable(Enable)) i_dut (.*);
endmodule
