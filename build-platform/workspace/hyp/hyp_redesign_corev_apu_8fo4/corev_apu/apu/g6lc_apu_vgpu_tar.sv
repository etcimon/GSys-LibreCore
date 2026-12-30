// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// Read the guest ack at 64'h880C0010 and the cleared status at
// 64'h880C0000. The ack low word stays 32'h1. The status low word
// is 32'h0. The scene ack at 64'h8800E510 records nothing. This is
// later than g6lc_apu_vgpu_taw. This is not g6lc_apu_vgpu_var.
// The image is not kept. TEX is not the compiler opcode. This is
// not Mesa glReadPixels.

// TransferAckRead (tar): Guest read of that ack and the cleared status.
module g6lc_apu_vgpu_tar
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  apu_vgpu_taw_t taw_i,
  input  apu_vgpu_tix_t tix_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_tar_cpl_t cpl_o,
  output apu_vgpu_tar_t tar_o,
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
  if (!Enable) begin : gen_off
    assign req_ready_o = 1'b0;
    assign cpl_valid_o = 1'b0;
    assign cpl_o = '0;
    assign tar_o = '0;
    assign rd_valid_o = 1'b0;
    assign rd_addr_o = '0;
    assign rd_len_o = '0;
    assign rd_rsp_ready_o = 1'b0;
    logic unused_req;
    assign unused_req = clk_i | rst_ni | req_valid_i | cpl_ready_i | rd_ready_i |
                        rd_rsp_valid_i | rd_rsp_ok_i | (|taw_i) | (|tix_i) |
                        (|rd_rsp_addr_i) | (|rd_rsp_len_i) | (|rd_rsp_data_i);
  end else begin : gen_on
    typedef enum logic [2:0] { Idle, Issue, WaitRsp, Commit, Done } state_e;
    state_e state_q;
    apu_vgpu_tar_cpl_t cpl_q;
    apu_vgpu_tar_t tar_q;
    logic beat_q;
    logic [31:0] ack_q, remain_q;
    logic [63:0] addr_q;
    logic bad_q, armed_q;

    assign rd_valid_o = state_q == Issue;
    assign rd_addr_o = addr_q;
    assign rd_len_o = 32'd4;
    assign rd_rsp_ready_o = state_q == WaitRsp;
    assign req_ready_o = state_q == Idle && rst_ni;
    assign cpl_valid_o = state_q == Done;
    assign cpl_o = cpl_valid_o ? cpl_q : apu_vgpu_tar_cpl_t'('0);
    assign tar_o = tar_q;

    logic c1_bad_bus;
    logic [31:0] c1_want;
    always_comb begin
      c1_bad_bus = '0;
      c1_want = '0;
          c1_want = beat_q == 1'b0 ? APU_VGPU_TIW_REASON : APU_VGPU_VAW_CLEAR;
          c1_bad_bus = !rd_rsp_ok_i || ((rd_rsp_addr_i[63:32] != addr_q[63:32]) || (rd_rsp_addr_i[31:0] != addr_q[31:0])) ||
                    rd_rsp_len_i != 32'd4 || rd_rsp_data_i[31:0] != c1_want;
    end

    wire ff_g1_w = (bad_q || beat_q != 1'b1) || (ack_q != APU_VGPU_TIW_REASON || (remain_q != APU_VGPU_VAW_CLEAR || ack_q == remain_q));
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q <= Idle;
        cpl_q <= '0;
        tar_q <= '0;
        beat_q <= 1'b0;
        ack_q <= '0;
        remain_q <= '0;
        addr_q <= '0;
        bad_q <= 1'b0;
        armed_q <= 1'b0;
      end else unique case (state_q)
        Idle: if (req_valid_i) begin
          unique casez ({(tar_q.valid), (!taw_i.valid || !tix_i.valid), (((taw_i.ack != APU_VGPU_TIW_REASON || taw_i.remain != APU_VGPU_VAW_CLEAR) || (taw_i.used_idx != APU_VGPU_TUW_IDXV || taw_i.used_idx == 16'd1)) || ((taw_i.ack_addr != APU_VGPU_TAW_ADDR || taw_i.ack_addr == APU_VGPU_VAW_ADDR) || (taw_i.status_addr != APU_VGPU_TIW_ADDR || (taw_i.status_addr == APU_VGPU_VIW_ADDR || tix_i.used_idx != APU_VGPU_TUW_IDXV))))})
            3'b1??: begin
            cpl_q.status <= APU_VGPU_TAR_FAULT;
            state_q <= Done;
          end
            3'b01?: begin
            cpl_q.status <= APU_VGPU_TAR_EMPTY;
            state_q <= Done;
          end
            3'b001: begin
            cpl_q.status <= APU_VGPU_TAR_FAULT;
            state_q <= Done;
          end
            default: begin
            beat_q <= 1'b0;
            ack_q <= '0;
            remain_q <= '0;
            bad_q <= 1'b0;
            addr_q <= APU_VGPU_TAW_ADDR;
            state_q <= Issue;
          end
          endcase
        end
        Issue: if (rd_ready_i) state_q <= WaitRsp;
        WaitRsp: if (rd_rsp_valid_i) begin
          unique casez ({(c1_bad_bus), (beat_q == 1'b0)})
            2'b1?: begin
            bad_q <= 1'b1;
            state_q <= Commit;
          end
            2'b01: begin
            ack_q <= rd_rsp_data_i[31:0];
            beat_q <= 1'b1;
            addr_q <= APU_VGPU_TIW_ADDR;
            state_q <= Issue;
          end
            default: begin
            remain_q <= rd_rsp_data_i[31:0];
            state_q <= Commit;
          end
          endcase
        end
        Commit: begin
          if (ff_g1_w)
            cpl_q.status <= APU_VGPU_TAR_FAULT;
          else begin
            tar_q.valid <= 1'b1;
            tar_q.ack <= ack_q;
            tar_q.remain <= remain_q;
            tar_q.used_idx <= taw_i.used_idx;
            tar_q.ack_addr <= APU_VGPU_TAW_ADDR;
            tar_q.status_addr <= APU_VGPU_TIW_ADDR;
            cpl_q.status <= APU_VGPU_TAR_OK;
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
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      cpl_valid_o && !cpl_ready_i |=> $stable(tar_o));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      cpl_valid_o && cpl_o.status == APU_VGPU_TAR_OK |->
        tar_o.valid && tar_o.ack == APU_VGPU_TIW_REASON &&
        tar_o.remain == APU_VGPU_VAW_CLEAR &&
        tar_o.used_idx == APU_VGPU_TUW_IDXV &&
        tar_o.ack_addr != APU_VGPU_VAW_ADDR);
    `endif
  end
endmodule

// TransferAckRead (tar) enable-0 fixture: Guest read of that ack and the cleared status.
module g6lc_apu_vgpu_tar_fixture
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  apu_vgpu_taw_t taw_i,
  input  apu_vgpu_tix_t tix_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_tar_cpl_t cpl_o,
  output apu_vgpu_tar_t tar_o,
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
  g6lc_apu_vgpu_tar #(.Enable(Enable)) i_dut (.*);
endmodule
