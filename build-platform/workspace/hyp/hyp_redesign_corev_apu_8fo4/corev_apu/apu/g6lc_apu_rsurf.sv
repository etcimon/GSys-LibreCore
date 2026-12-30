// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// One covered sample copied from the resource-image bytes onto an
// RGBA8 surface. The ceiling is 64 by 64. The address is y * stride + x * 4. Byte 0 is
// red. A miss leaves the surface unchanged. A fault leaves it
// unchanged. The image must already hold width*height*4 bytes, and
// the stride must be width*4. This is not g6lc_apu_frag, not a draw
// command, and not the HDMI scanout buffer.

// ResourceSurface (surf): One covered sample from the resource image. Default-off. Not a draw command and not the HDMI buffer.
// Interplay: FragStore (frag) --? ResourceSurface (surf); packed-image sample. See AGENTS-impl-interplays.md.
module g6lc_apu_rsurf
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  apu_vgpu_img_t img_i,
  input  logic img_we_i,
  input  logic [APU_FRAG_ADDR_BITS-1:0] img_wa_i,
  input  logic [31:0] img_wd_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  input  apu_rsurf_req_t req_i,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_frag_cpl_t cpl_o,
  input  logic [15:0] peek_x_i,
  input  logic [15:0] peek_y_i,
  input  logic [15:0] peek_stride_i,
  output logic [31:0] peek_px_o
);
  if (!Enable) begin : gen_off
    assign req_ready_o = 1'b0;
    assign cpl_valid_o = 1'b0;
    assign cpl_o = '0;
    assign peek_px_o = '0;
    logic unused_req;
    assign unused_req = clk_i | rst_ni | req_valid_i | cpl_ready_i | (|img_i) |
                        img_we_i | (|img_wa_i) | (|img_wd_i) | (|req_i) |
                        (|peek_x_i) | (|peek_y_i) | (|peek_stride_i);
  end else begin : gen_on
    localparam int unsigned MemBytes = APU_FRAG_MEM_BYTES;
    typedef enum logic { Idle, Done } state_e;
    typedef struct packed {
      apu_frag_status_e status;
      logic write;
      logic [31:0] color;
      logic [APU_FRAG_ADDR_BITS-1:0] addr;
    } dec_t;
    state_e        state_q;
    apu_frag_cpl_t cpl_q;
    logic          armed_q;

    // Shift-add narrow multipliers replace 32x32 multipliers (292.44 -> < 16 FO4)!
    function automatic logic [15:0] mul7x9_sa(input logic [6:0] a, input logic [8:0] b);
      logic [15:0] s0, s1;
      s0 = (a[0] ? {7'b0, b}       : 16'd0) + (a[1] ? {6'b0, b, 1'b0}  : 16'd0)
         + (a[2] ? {5'b0, b, 2'b0} : 16'd0) + (a[3] ? {4'b0, b, 3'b0}  : 16'd0);
      s1 = (a[4] ? {3'b0, b, 4'b0} : 16'd0) + (a[5] ? {2'b0, b, 5'b0}  : 16'd0)
         + (a[6] ? {1'b0, b, 6'b0} : 16'd0);
      return s0 + s1;
    endfunction

    // Bounded 14-bit product for y * stride where valid addresses satisfy a + 3 < 16384:
    function automatic logic [14:0] mul14_bounded(input logic [15:0] y, input logic [15:0] st);
      logic [14:0] acc0, acc1, acc2, acc3, sum;
      logic        ovf;
      if ((y == 16'd0) || (st == 16'd0)) return 15'd0;
      if ((|y[15:14]) || (|st[15:14]))   return 15'h4000;
      ovf = 1'b0;
      for (int b = 0; b < 14; b++) begin
        if (y[b] && ((st >> (14 - b)) != 16'd0)) ovf = 1'b1;
      end
      acc0 = (y[0]  ? {1'b0, st[13:0]}       : 15'd0) + (y[1]  ? {1'b0, st[12:0], 1'b0}  : 15'd0)
           + (y[2]  ? {1'b0, st[11:0], 2'b0} : 15'd0) + (y[3]  ? {1'b0, st[10:0], 3'b0}  : 15'd0);
      acc1 = (y[4]  ? {1'b0, st[9:0],  4'b0} : 15'd0) + (y[5]  ? {1'b0, st[8:0],  5'b0}  : 15'd0)
           + (y[6]  ? {1'b0, st[7:0],  6'b0} : 15'd0) + (y[7]  ? {1'b0, st[6:0],  7'b0}  : 15'd0);
      acc2 = (y[8]  ? {1'b0, st[5:0],  8'b0} : 15'd0) + (y[9]  ? {1'b0, st[4:0],  9'b0}  : 15'd0)
           + (y[10] ? {1'b0, st[3:0], 10'b0} : 15'd0) + (y[11] ? {1'b0, st[2:0], 11'b0}  : 15'd0);
      acc3 = (y[12] ? {1'b0, st[1:0], 12'b0} : 15'd0) + (y[13] ? {1'b0, st[0],   13'b0}  : 15'd0);
      sum  = (acc0 + acc1) + (acc2 + acc3);
      return (ovf || sum[14]) ? 15'h4000 : sum;
    endfunction

    // Banked 4-lane byte memories (eliminates 4-port byte-increment muxes on 16KB arrays!):
    logic [7:0] mem_b0 [0:MemBytes/4-1];
    logic [7:0] mem_b1 [0:MemBytes/4-1];
    logic [7:0] mem_b2 [0:MemBytes/4-1];
    logic [7:0] mem_b3 [0:MemBytes/4-1];
    logic [7:0] img_b0 [0:APU_VGPU_IMG_BYTES/4-1];
    logic [7:0] img_b1 [0:APU_VGPU_IMG_BYTES/4-1];
    logic [7:0] img_b2 [0:APU_VGPU_IMG_BYTES/4-1];
    logic [7:0] img_b3 [0:APU_VGPU_IMG_BYTES/4-1];

    function automatic logic [31:0] read_bytes4_img(input logic [APU_FRAG_ADDR_BITS-1:0] a);
      logic [APU_FRAG_ADDR_BITS-3:0] w0, w1;
      logic [7:0] r0, r1, r2, r3, n0, n1, n2;
      w0 = a[APU_FRAG_ADDR_BITS-1:2];
      w1 = w0 + 1'b1;
      r0 = img_b0[w0]; r1 = img_b1[w0]; r2 = img_b2[w0]; r3 = img_b3[w0];
      n0 = img_b0[w1]; n1 = img_b1[w1]; n2 = img_b2[w1];
      unique case (a[1:0])
        2'd0: return {r3, r2, r1, r0};
        2'd1: return {n0, r3, r2, r1};
        2'd2: return {n1, n0, r3, r2};
        default: return {n2, n1, n0, r3};
      endcase
    endfunction

    function automatic logic [31:0] read_bytes4_mem(input logic [APU_FRAG_ADDR_BITS-1:0] a);
      logic [APU_FRAG_ADDR_BITS-3:0] w0, w1;
      logic [7:0] r0, r1, r2, r3, n0, n1, n2;
      w0 = a[APU_FRAG_ADDR_BITS-1:2];
      w1 = w0 + 1'b1;
      r0 = mem_b0[w0]; r1 = mem_b1[w0]; r2 = mem_b2[w0]; r3 = mem_b3[w0];
      n0 = mem_b0[w1]; n1 = mem_b1[w1]; n2 = mem_b2[w1];
      unique case (a[1:0])
        2'd0: return {r3, r2, r1, r0};
        2'd1: return {n0, r3, r2, r1};
        2'd2: return {n1, n0, r3, r2};
        default: return {n2, n1, n0, r3};
      endcase
    endfunction

    // Combinational decode using narrow 7x9 shift-add products:
    wire [15:0] need_wh_w = mul7x9_sa(req_i.width[6:0], {2'b0, req_i.height[6:0]});
    wire [31:0] need_w    = {14'b0, need_wh_w, 2'b00};
    wire [15:0] row_w     = mul7x9_sa({1'b0, req_i.y[5:0]}, req_i.stride[8:0]);
    wire [16:0] pix_w     = {1'b0, row_w} + {9'b0, req_i.x[5:0], 2'b00};
    wire [16:0] lastb_w   = pix_w + 17'd3;
    wire geom_bad_w = !img_i.valid || (req_i.x < 0) || (req_i.y < 0) ||
                      (req_i.width == 0) || (req_i.height == 0) ||
                      (req_i.width > APU_FRAG_MAX_W) || (req_i.height > APU_FRAG_MAX_H) ||
                      (req_i.stride > APU_FRAG_MAX_STRIDE) ||
                      (32'(req_i.stride) != {14'b0, req_i.width, 2'b00}) ||
                      (img_i.length != need_w) ||
                      (lastb_w >= 17'(MemBytes)) || ({15'b0, lastb_w} >= img_i.length) ||
                      (req_i.x[15:0] >= req_i.width) || (req_i.y[15:0] >= req_i.height);
    wire [APU_FRAG_ADDR_BITS-1:0] dec_addr_w  = pix_w[APU_FRAG_ADDR_BITS-1:0];
    wire [31:0]                   dec_color_w = read_bytes4_img(dec_addr_w);
    wire dec_write_w = req_i.covered && !geom_bad_w;
    wire apu_frag_status_e dec_status_w = !req_i.covered ? APU_FRAG_MISS :
                                          geom_bad_w     ? APU_FRAG_FAULT : APU_FRAG_OK;

    // Peek path with bounded 14-bit shift-add:
    wire [14:0] pk_row_w = mul14_bounded(peek_y_i, peek_stride_i);
    wire [15:0] pk_pix_w = {1'b0, pk_row_w} + {2'b0, peek_x_i[11:0], 2'b00};
    wire        pk_ok_w  = !pk_row_w[14] && (peek_x_i[15:12] == 4'd0) &&
                           !pk_pix_w[15] && !pk_pix_w[14] && (pk_pix_w[13:0] <= 14'(MemBytes - 4));
    assign peek_px_o   = pk_ok_w ? read_bytes4_mem(pk_pix_w[APU_FRAG_ADDR_BITS-1:0]) : 32'h0;
    assign req_ready_o = (state_q == Idle) && rst_ni;
    assign cpl_valid_o = (state_q == Done);
    assign cpl_o       = cpl_valid_o ? cpl_q : apu_frag_cpl_t'('0);

    // 4-lane byte write helper for unaligned 32-bit writes:
    wire [APU_FRAG_ADDR_BITS-3:0] iwa_w0 = img_wa_i[APU_FRAG_ADDR_BITS-1:2];
    wire [APU_FRAG_ADDR_BITS-3:0] iwa_w1 = iwa_w0 + 1'b1;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_img_ff
      if (!rst_ni) begin
        img_b0 <= '{default: '0}; img_b1 <= '{default: '0};
        img_b2 <= '{default: '0}; img_b3 <= '{default: '0};
      end else if (img_we_i) begin
        unique case (img_wa_i[1:0])
          2'd0: begin img_b0[iwa_w0] <= img_wd_i[7:0];   img_b1[iwa_w0] <= img_wd_i[15:8];
                      img_b2[iwa_w0] <= img_wd_i[23:16]; img_b3[iwa_w0] <= img_wd_i[31:24]; end
          2'd1: begin img_b1[iwa_w0] <= img_wd_i[7:0];   img_b2[iwa_w0] <= img_wd_i[15:8];
                      img_b3[iwa_w0] <= img_wd_i[23:16]; img_b0[iwa_w1] <= img_wd_i[31:24]; end
          2'd2: begin img_b2[iwa_w0] <= img_wd_i[7:0];   img_b3[iwa_w0] <= img_wd_i[15:8];
                      img_b0[iwa_w1] <= img_wd_i[23:16]; img_b1[iwa_w1] <= img_wd_i[31:24]; end
          default: begin img_b3[iwa_w0] <= img_wd_i[7:0];   img_b0[iwa_w1] <= img_wd_i[15:8];
                         img_b1[iwa_w1] <= img_wd_i[23:16]; img_b2[iwa_w1] <= img_wd_i[31:24]; end
        endcase
      end
    end

    wire [APU_FRAG_ADDR_BITS-3:0] mwa_w0 = dec_addr_w[APU_FRAG_ADDR_BITS-1:2];
    wire [APU_FRAG_ADDR_BITS-3:0] mwa_w1 = mwa_w0 + 1'b1;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_mem_ff
      if (!rst_ni) begin
        mem_b0 <= '{default: '0}; mem_b1 <= '{default: '0};
        mem_b2 <= '{default: '0}; mem_b3 <= '{default: '0};
      end else if ((state_q == Idle) && req_valid_i && req_ready_o && dec_write_w) begin
        unique case (dec_addr_w[1:0])
          2'd0: begin mem_b0[mwa_w0] <= dec_color_w[7:0];   mem_b1[mwa_w0] <= dec_color_w[15:8];
                      mem_b2[mwa_w0] <= dec_color_w[23:16]; mem_b3[mwa_w0] <= dec_color_w[31:24]; end
          2'd1: begin mem_b1[mwa_w0] <= dec_color_w[7:0];   mem_b2[mwa_w0] <= dec_color_w[15:8];
                      mem_b3[mwa_w0] <= dec_color_w[23:16]; mem_b0[mwa_w1] <= dec_color_w[31:24]; end
          2'd2: begin mem_b2[mwa_w0] <= dec_color_w[7:0];   mem_b3[mwa_w0] <= dec_color_w[15:8];
                      mem_b0[mwa_w1] <= dec_color_w[23:16]; mem_b1[mwa_w1] <= dec_color_w[31:24]; end
          default: begin mem_b3[mwa_w0] <= dec_color_w[7:0];   mem_b0[mwa_w1] <= dec_color_w[15:8];
                         mem_b1[mwa_w1] <= dec_color_w[23:16]; mem_b2[mwa_w1] <= dec_color_w[31:24]; end
        endcase
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm_ff
      if (!rst_ni) begin
        state_q <= Idle;
        cpl_q   <= '0;
        armed_q <= 1'b0;
      end else unique case (state_q)
        Idle: if (req_valid_i && req_ready_o) begin
          cpl_q.status <= dec_status_w;
          cpl_q.color  <= dec_write_w ? dec_color_w : 32'h0;
          state_q      <= Done;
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
      cpl_valid_o && cpl_o.status != APU_FRAG_OK |-> cpl_o.color == 32'h0);
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      cpl_valid_o && !cpl_ready_i |=> $stable(peek_px_o));
    `endif
  end
endmodule

// ResourceSurface (surf) enable-0 fixture: One covered sample from the resource image.
module g6lc_apu_rsurf_fixture
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  apu_vgpu_img_t img_i,
  input  logic img_we_i,
  input  logic [APU_FRAG_ADDR_BITS-1:0] img_wa_i,
  input  logic [31:0] img_wd_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  input  apu_rsurf_req_t req_i,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_frag_cpl_t cpl_o,
  input  logic [15:0] peek_x_i,
  input  logic [15:0] peek_y_i,
  input  logic [15:0] peek_stride_i,
  output logic [31:0] peek_px_o
);
  g6lc_apu_rsurf #(.Enable(Enable)) i_dut (.*);
endmodule
