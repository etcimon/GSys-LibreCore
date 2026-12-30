// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// One read of a stored clear-color corner. (0,0), (63,0), (0,63), and
// (63,63) return the word. Another sample inside the ceiling is a miss.
// A sample outside the ceiling records a fault. This does not walk a
// triangle.

// ClearCornerRead (pxr): Read of one stored corner.
module g6lc_apu_vgpu_pxr
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  apu_vgpu_pix_t pix_i,
  input  logic [15:0] x_i,
  input  logic [15:0] y_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_pxr_cpl_t cpl_o
);
  if (!Enable) begin : gen_off
    assign req_ready_o = 1'b0;
    assign cpl_valid_o = 1'b0;
    assign cpl_o = '0;
    logic unused_req;
    assign unused_req = clk_i | rst_ni | req_valid_i | cpl_ready_i |
                        (|pix_i) | (|x_i) | (|y_i);
  end else begin : gen_on
    typedef enum logic { Idle, Done } state_e;
    state_e state_q;
    apu_vgpu_pxr_cpl_t cpl_q;
    logic armed_q;

    assign req_ready_o = (state_q == Idle) && rst_ni;
    assign cpl_valid_o = (state_q == Done);
    assign cpl_o = cpl_valid_o ? cpl_q : apu_vgpu_pxr_cpl_t'('0);

    wire px_in_box = (x_i[15:6] == 10'd0) && (y_i[15:6] == 10'd0);
    wire px_x0  = (x_i[5:0] == 6'd0);
    wire px_x63 = (x_i[5:0] == 6'd63);
    wire px_y0  = (y_i[5:0] == 6'd0);
    wire px_y63 = (y_i[5:0] == 6'd63);
    wire px_hit = pix_i.valid && px_in_box && (px_x0 || px_x63) && (px_y0 || px_y63);
    wire [3:0] px_hit_rep;
    for (genvar gr = 0; gr < 4; gr++) begin : g_pxr
      assign px_hit_rep[gr] = px_hit;
    end
    wire apu_vgpu_pxr_status_e st_w = !pix_i.valid ? APU_VGPU_PXR_EMPTY :
                                      (!px_in_box ? APU_VGPU_PXR_FAULT :
                                       (px_hit ? APU_VGPU_PXR_OK : APU_VGPU_PXR_MISS));
    logic [13:0] raw_addr_w;
    always_comb begin
      unique case ({px_x63, px_y63})
        2'b00: raw_addr_w = pix_i.a00;
        2'b10: raw_addr_w = pix_i.ax;
        2'b01: raw_addr_w = pix_i.ay;
        default: raw_addr_w = pix_i.axy;
      endcase
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q <= Idle;
        cpl_q   <= '0;
        armed_q <= 1'b0;
      end else unique case (state_q)
        Idle: if (req_valid_i) begin
          cpl_q.status       <= st_w;
          cpl_q.word[15:0]   <= px_hit_rep[0] ? pix_i.word[15:0]  : 16'd0;
          cpl_q.word[31:16]  <= px_hit_rep[1] ? pix_i.word[31:16] : 16'd0;
          cpl_q.addr         <= px_hit_rep[2] ? raw_addr_w        : 14'd0;
          state_q            <= Done;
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
      cpl_valid_o && cpl_o.status != APU_VGPU_PXR_OK |->
      (cpl_o.word == 32'h0 && cpl_o.addr == 14'h0));
    `endif
  end
endmodule

// ClearCornerRead (pxr) enable-0 fixture: Read of one stored corner.
module g6lc_apu_vgpu_pxr_fixture
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  apu_vgpu_pix_t pix_i,
  input  logic [15:0] x_i,
  input  logic [15:0] y_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_pxr_cpl_t cpl_o
);
  g6lc_apu_vgpu_pxr #(.Enable(Enable)) i_dut (.*);
endmodule
