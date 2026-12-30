// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// Read one ceiling sample after the corner texel is stored.
// (0,0) is that texel. Every other sample inside the ceiling stays
// the clear word. This is not g6lc_apu_vgpu_frd.

// CeilingOriginRead (pxq): One ceiling read after that corner.
module g6lc_apu_vgpu_pxq
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  apu_vgpu_pxc_t pxc_i,
  input  logic [15:0] x_i,
  input  logic [15:0] y_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_pxq_cpl_t cpl_o
);
  if (!Enable) begin : gen_off
    assign req_ready_o = 1'b0;
    assign cpl_valid_o = 1'b0;
    assign cpl_o = '0;
    logic unused_req;
    assign unused_req = clk_i | rst_ni | req_valid_i | cpl_ready_i |
                        (|pxc_i) | (|x_i) | (|y_i);
  end else begin : gen_on
    typedef enum logic { Idle, Done } state_e;
    state_e state_q;
    apu_vgpu_pxq_cpl_t cpl_q;
    logic armed_q;

    assign req_ready_o = state_q == Idle && rst_ni;
    assign cpl_valid_o = state_q == Done;
    assign cpl_o = cpl_valid_o ? cpl_q : apu_vgpu_pxq_cpl_t'('0);

    logic [13:0] c1_row;
    assign c1_row = {y_i[5:0], 8'b0};
    logic [13:0] c1_col;
    assign c1_col = {6'b0, x_i[5:0], 2'b0};
    logic [13:0] c1_addr;
    assign c1_addr = c1_row + c1_col;

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q <= Idle;
        cpl_q <= '0;
        armed_q <= 1'b0;
      end else unique case (state_q)
        Idle: if (req_valid_i) begin
          unique casez ({(!pxc_i.valid), (x_i > 16'd63 || y_i > 16'd63), (x_i == 16'd0 && y_i == 16'd0)})
            3'b1??: begin
            cpl_q <= '{status: APU_VGPU_PXQ_EMPTY, replaced: 1'b0,
                       word: '0, addr: '0};
          end
            3'b01?: begin
            cpl_q <= '{status: APU_VGPU_PXQ_FAULT, replaced: 1'b0,
                       word: '0, addr: '0};
          end
            3'b001: begin
            cpl_q <= '{status: APU_VGPU_PXQ_OK, replaced: 1'b1,
                       word: pxc_i.word, addr: c1_addr};
          end
            default: begin
            cpl_q <= '{status: APU_VGPU_PXQ_OK, replaced: 1'b0,
                       word: APU_VGPU_CLEAR_WORD, addr: c1_addr};
          end
          endcase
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
      cpl_valid_o && cpl_o.status == APU_VGPU_PXQ_OK && cpl_o.replaced |->
        cpl_o.addr == 14'd0 && cpl_o.word == pxc_i.word);
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      cpl_valid_o && cpl_o.status == APU_VGPU_PXQ_OK && !cpl_o.replaced |->
        cpl_o.word == APU_VGPU_CLEAR_WORD);
    `endif
  end
endmodule

// CeilingOriginRead (pxq) enable-0 fixture: One ceiling read after that corner.
module g6lc_apu_vgpu_pxq_fixture
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  apu_vgpu_pxc_t pxc_i,
  input  logic [15:0] x_i,
  input  logic [15:0] y_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_pxq_cpl_t cpl_o
);
  g6lc_apu_vgpu_pxq #(.Enable(Enable)) i_dut (.*);
endmodule
