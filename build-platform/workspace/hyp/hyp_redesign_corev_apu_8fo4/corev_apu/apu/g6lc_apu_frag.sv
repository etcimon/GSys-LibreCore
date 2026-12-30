// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// One covered sample becomes one RGBA8 pixel. Byte 0 is red, then green,
// blue, and alpha. The address is y * stride + x * 4. A miss leaves the
// surface unchanged. A fault leaves it unchanged. Channel math is
// (w0*c0 + w1*c1 + w2*c2) / area, rounded half up after the signs are
// folded positive. Weights outside signed 16-bit magnitude are a fault.
// use_texel stores the one RGBA8 texel at (0,0) instead of the weighted
// color. Any other texel coordinate is a fault. There is no filter.
// use_image copies one covered sample from the resource-image bytes
// at the same address. use_prog stores the color of one LDC immediate.
// 0, 0.5, and 1 are different pixels. Any other program is a fault.
// Enable=0 stores nothing. This is not the HDMI scanout buffer.

// FragStore (frag): Interpolated RGBA8 store of one covered sample.
// Interplay: CoverSample (cover) <-> FragStore (frag) --? ResourceSurface (surf). See AGENTS-impl-interplays.md.
module g6lc_apu_frag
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
  input  apu_frag_req_t req_i,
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
    assign unused_req = clk_i | rst_ni | req_valid_i | cpl_ready_i | (|req_i) |
                        (|img_i) | img_we_i | (|img_wa_i) | (|img_wd_i) |
                        (|peek_x_i) | (|peek_y_i) | (|peek_stride_i);
  end else begin : gen_on
    localparam int unsigned MemBytes = APU_FRAG_MEM_BYTES;
    typedef enum logic [2:0] { Idle, Div, Commit, Done } state_e;
    state_e state_q;
    apu_frag_cpl_t cpl_q;
    logic [7:0] mem_b0 [0:MemBytes/4-1];
    logic [7:0] mem_b1 [0:MemBytes/4-1];
    logic [7:0] mem_b2 [0:MemBytes/4-1];
    logic [7:0] mem_b3 [0:MemBytes/4-1];
    logic [7:0] img_b0 [0:APU_VGPU_IMG_BYTES/4-1];
    logic [7:0] img_b1 [0:APU_VGPU_IMG_BYTES/4-1];
    logic [7:0] img_b2 [0:APU_VGPU_IMG_BYTES/4-1];
    logic [7:0] img_b3 [0:APU_VGPU_IMG_BYTES/4-1];
    logic [31:0] num_q [0:3];
    logic [15:0] den_q;
    logic [31:0] rem_q, quot_q;
    logic [4:0] bit_q;
    logic [1:0] chan_q;
    logic armed_q;
    logic [7:0] ch_q [0:3];
    logic [APU_FRAG_ADDR_BITS-1:0] addr_q;
    logic [31:0] rem_next, quot_next;
    logic [31:0] texel_q;

    function automatic logic [7:0] chan_of(input logic [31:0] px, input int unsigned i);
      return px[8*i +: 8];
    endfunction

    function automatic logic fit16(input logic signed [47:0] v);
      return v <= 48'sd32767 && v >= -48'sd32767;
    endfunction

    function automatic logic [15:0] mul7x9_sa(input logic [6:0] a, input logic [8:0] b);
      logic [15:0] s0, s1;
      s0 = (a[0] ? {7'b0, b}       : 16'd0) + (a[1] ? {6'b0, b, 1'b0}  : 16'd0)
         + (a[2] ? {5'b0, b, 2'b0} : 16'd0) + (a[3] ? {4'b0, b, 3'b0}  : 16'd0);
      s1 = (a[4] ? {3'b0, b, 4'b0} : 16'd0) + (a[5] ? {2'b0, b, 5'b0}  : 16'd0)
         + (a[6] ? {1'b0, b, 6'b0} : 16'd0);
      return s0 + s1;
    endfunction

    function automatic logic signed [24:0] mul16s_8u_sa(input logic signed [15:0] s, input logic [7:0] c);
      logic signed [24:0] s_ext, a0, a1;
      s_ext = {{9{s[15]}}, s};
      a0 = (c[0] ? s_ext          : 25'sd0) + (c[1] ? (s_ext <<< 1) : 25'sd0)
         + (c[2] ? (s_ext <<< 2)  : 25'sd0) + (c[3] ? (s_ext <<< 3) : 25'sd0);
      a1 = (c[4] ? (s_ext <<< 4)  : 25'sd0) + (c[5] ? (s_ext <<< 5) : 25'sd0)
         + (c[6] ? (s_ext <<< 6)  : 25'sd0) + (c[7] ? (s_ext <<< 7) : 25'sd0);
      return a0 + a1;
    endfunction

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

    // Single-subtractor restoring step (< 12 FO4 instead of 34.0 FO4!):
    wire [31:0] rem_sh_w   = {rem_q[30:0], num_q[chan_q][bit_q]};
    wire [32:0] rem_diff_w = {1'b0, rem_sh_w} - {17'd0, den_q};
    assign quot_next = {quot_q[30:0], ~rem_diff_w[32]};
    assign rem_next  = rem_diff_w[32] ? rem_sh_w : rem_diff_w[31:0];

    // Precomputed parallel geometry / barycentric helpers:
    wire [15:0] row_w     = mul7x9_sa({1'b0, req_i.y[5:0]}, req_i.stride[8:0]);
    wire [16:0] pix_w     = {1'b0, row_w} + {9'b0, req_i.x[5:0], 2'b00};
    wire [16:0] lastb_w   = pix_w + 17'd3;
    wire [APU_FRAG_ADDR_BITS-1:0] req_addr_w = pix_w[APU_FRAG_ADDR_BITS-1:0];
    wire base_geom_bad_w = (req_i.x < 0) || (req_i.y < 0) ||
                           (req_i.width == 0) || (req_i.height == 0) ||
                           (req_i.width > APU_FRAG_MAX_W) || (req_i.height > APU_FRAG_MAX_H) ||
                           (req_i.stride > APU_FRAG_MAX_STRIDE) ||
                           (req_i.stride < {req_i.width, 2'b00}) ||
                           (lastb_w >= 17'(MemBytes)) ||
                           (req_i.x[15:0] >= req_i.width) || (req_i.y[15:0] >= req_i.height);

    wire [15:0] need_wh_w = mul7x9_sa(req_i.width[6:0], {2'b0, req_i.height[6:0]});
    wire [31:0] need_w    = {14'b0, need_wh_w, 2'b00};
    wire img_bad_w        = base_geom_bad_w || !img_i.valid ||
                            (32'(req_i.stride) != {14'b0, req_i.width, 2'b00}) ||
                            (img_i.length != need_w) || ({15'b0, lastb_w} >= img_i.length);
    wire [31:0] img_px_w  = read_bytes4_img(req_addr_w);

    wire prog_val_ok_w = (req_i.prog1 == APU_EX_F32_ZERO) ||
                         (req_i.prog1 == APU_EX_F32_HALF) ||
                         (req_i.prog1 == APU_EX_F32_ONE);
    wire [31:0] prog_px_w = (req_i.prog1 == APU_EX_F32_ZERO) ? 32'hFF00_0000 :
                            (req_i.prog1 == APU_EX_F32_HALF) ? 32'hFF80_8080 :
                            (req_i.prog1 == APU_EX_F32_ONE)  ? 32'hFFFF_FFFF : 32'h0;
    wire prog_bad_w = base_geom_bad_w || !prog_val_ok_w ||
                      req_i.use_image || req_i.use_texel || req_i.texel_write ||
                      (req_i.prog0 != APU_EX_LDC_R4_WORD);

    wire area_neg_w = req_i.frag.area[47];
    wire signed [15:0] dens_w = area_neg_w ? -req_i.frag.area[15:0] : req_i.frag.area[15:0];
    wire signed [15:0] s0_w   = area_neg_w ? -req_i.frag.w0[15:0]   : req_i.frag.w0[15:0];
    wire signed [15:0] s1_w   = area_neg_w ? -req_i.frag.w1[15:0]   : req_i.frag.w1[15:0];
    wire signed [15:0] s2_w   = area_neg_w ? -req_i.frag.w2[15:0]   : req_i.frag.w2[15:0];
    wire signed [47:0] wsum_w = (req_i.frag.w0 + req_i.frag.w1) + req_i.frag.w2;
    wire bary_bad_pre_w = base_geom_bad_w || (req_i.frag.area == 0) || (wsum_w != req_i.frag.area) ||
                          !fit16(req_i.frag.area) || !fit16(req_i.frag.w0) ||
                          !fit16(req_i.frag.w1)   || !fit16(req_i.frag.w2) || (dens_w == 0);

    logic [31:0] bary_num_w [0:3];
    logic [3:0]  bary_neg_w;
    for (genvar gc = 0; gc < 4; gc++) begin : gen_bary_ch
      wire signed [26:0] p01 = 27'(mul16s_8u_sa(s0_w, chan_of(req_i.c0, gc)))
                             + 27'(mul16s_8u_sa(s1_w, chan_of(req_i.c1, gc)));
      wire signed [26:0] p2d = 27'(mul16s_8u_sa(s2_w, chan_of(req_i.c2, gc)));
      wire signed [27:0] acc = 28'(p01) + 28'(p2d);
      assign bary_neg_w[gc] = acc[27];
      assign bary_num_w[gc] = 32'(acc) + 32'(dens_w >>> 1);
    end
    wire bary_bad_w = bary_bad_pre_w || (|bary_neg_w);
    wire texel_bad_w = base_geom_bad_w || (req_i.tu != 16'd0) || (req_i.tv != 16'd0);

    // Peek path with bounded 14-bit shift-add:
    wire [14:0] pk_row_w = mul14_bounded(peek_y_i, peek_stride_i);
    wire [15:0] pk_pix_w = {1'b0, pk_row_w} + {2'b0, peek_x_i[11:0], 2'b00};
    wire        pk_ok_w  = !pk_row_w[14] && (peek_x_i[15:12] == 4'd0) &&
                           !pk_pix_w[15] && !pk_pix_w[14] && (pk_pix_w[13:0] <= 14'(MemBytes - 4));
    assign peek_px_o   = pk_ok_w ? read_bytes4_mem(pk_pix_w[APU_FRAG_ADDR_BITS-1:0]) : 32'h0;
    assign req_ready_o = (state_q == Idle) && rst_ni;
    assign cpl_valid_o = (state_q == Done);
    assign cpl_o       = cpl_valid_o ? cpl_q : apu_frag_cpl_t'('0);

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

    wire [APU_FRAG_ADDR_BITS-3:0] mwa_w0 = addr_q[APU_FRAG_ADDR_BITS-1:2];
    wire [APU_FRAG_ADDR_BITS-3:0] mwa_w1 = mwa_w0 + 1'b1;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_mem_ff
      if (!rst_ni) begin
        mem_b0 <= '{default: '0}; mem_b1 <= '{default: '0};
        mem_b2 <= '{default: '0}; mem_b3 <= '{default: '0};
      end else if (state_q == Commit) begin
        unique case (addr_q[1:0])
          2'd0: begin mem_b0[mwa_w0] <= ch_q[0]; mem_b1[mwa_w0] <= ch_q[1];
                      mem_b2[mwa_w0] <= ch_q[2]; mem_b3[mwa_w0] <= ch_q[3]; end
          2'd1: begin mem_b1[mwa_w0] <= ch_q[0]; mem_b2[mwa_w0] <= ch_q[1];
                      mem_b3[mwa_w0] <= ch_q[2]; mem_b0[mwa_w1] <= ch_q[3]; end
          2'd2: begin mem_b2[mwa_w0] <= ch_q[0]; mem_b3[mwa_w0] <= ch_q[1];
                      mem_b0[mwa_w1] <= ch_q[2]; mem_b1[mwa_w1] <= ch_q[3]; end
          default: begin mem_b3[mwa_w0] <= ch_q[0]; mem_b0[mwa_w1] <= ch_q[1];
                         mem_b1[mwa_w1] <= ch_q[2]; mem_b2[mwa_w1] <= ch_q[3]; end
        endcase
      end
    end

    wire idle_take_w = (state_q == Idle) && req_valid_i && req_ready_o;
    wire div_ovf_w   = (|quot_next[31:8]);

    // num_q / den_q / addr_q are only consumed in Div / Commit (which state_q only enters when valid),
    // so decoupling them from prog_bad_w / img_bad_w / bary_bad_w drops 28.8 -> < 13 FO4!
    wire [31:0] init_ch_px_w = req_i.use_prog  ? prog_px_w :
                               req_i.use_image ? img_px_w  : texel_q;

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_num_den_ff
      if (!rst_ni) begin
        den_q  <= '0;
        addr_q <= '0;
        for (int i = 0; i < 4; i++) num_q[i] <= '0;
      end else if (idle_take_w) begin
        addr_q <= req_addr_w;
        den_q  <= unsigned'(dens_w);
        for (int i = 0; i < 4; i++) num_q[i] <= bary_num_w[i];
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_texel_ff
      if (!rst_ni) texel_q <= '0;
      else if (idle_take_w && !req_i.use_prog && !req_i.use_image && req_i.texel_write && !req_i.use_texel)
        texel_q <= req_i.texel;
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ch_ff
      if (!rst_ni) begin
        for (int i = 0; i < 4; i++) ch_q[i] <= '0;
      end else if (idle_take_w && (req_i.use_prog || req_i.use_image || req_i.use_texel)) begin
        ch_q[0] <= init_ch_px_w[7:0];
        ch_q[1] <= init_ch_px_w[15:8];
        ch_q[2] <= init_ch_px_w[23:16];
        ch_q[3] <= init_ch_px_w[31:24];
      end else if ((state_q == Div) && (bit_q == 5'd0) && !div_ovf_w) begin
        ch_q[chan_q] <= quot_next[7:0];
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_div_ff
      if (!rst_ni) begin
        rem_q  <= '0;
        quot_q <= '0;
        bit_q  <= '0;
        chan_q <= '0;
      end else if (idle_take_w && !req_i.use_prog && !req_i.use_image && !req_i.texel_write &&
                   req_i.frag.covered && !req_i.use_texel && !bary_bad_w) begin
        rem_q  <= '0;
        quot_q <= '0;
        bit_q  <= 5'd31;
        chan_q <= '0;
      end else if (state_q == Div) begin
        if (bit_q == 5'd0) begin
          if (!div_ovf_w && (chan_q != 2'd3)) begin
            chan_q <= chan_q + 2'd1;
            bit_q  <= 5'd31;
            rem_q  <= '0;
            quot_q <= '0;
          end
        end else begin
          rem_q  <= rem_next;
          quot_q <= quot_next;
          bit_q  <= bit_q - 5'd1;
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm_ff
      if (!rst_ni) begin
        state_q <= Idle;
        cpl_q   <= '0;
        armed_q <= 1'b0;
      end else unique case (state_q)
        Idle: if (req_valid_i && req_ready_o) begin
          cpl_q.color <= '0;
          if (req_i.use_prog) begin
            if (!req_i.frag.covered) begin cpl_q.status <= APU_FRAG_MISS; state_q <= Done; end
            else if (prog_bad_w)     begin cpl_q.status <= APU_FRAG_FAULT; state_q <= Done; end
            else                     state_q <= Commit;
          end else if (req_i.use_image) begin
            if (!req_i.frag.covered)                       begin cpl_q.status <= APU_FRAG_MISS; state_q <= Done; end
            else if (req_i.use_texel || req_i.texel_write || img_bad_w) begin cpl_q.status <= APU_FRAG_FAULT; state_q <= Done; end
            else                                           state_q <= Commit;
          end else if (req_i.texel_write) begin
            if (req_i.use_texel) cpl_q.status <= APU_FRAG_FAULT;
            else begin cpl_q.status <= APU_FRAG_OK; cpl_q.color <= req_i.texel; end
            state_q <= Done;
          end else if (!req_i.frag.covered) begin
            cpl_q.status <= APU_FRAG_MISS;
            state_q      <= Done;
          end else if (req_i.use_texel) begin
            if (texel_bad_w) begin cpl_q.status <= APU_FRAG_FAULT; state_q <= Done; end
            else state_q <= Commit;
          end else if (bary_bad_w) begin
            cpl_q.status <= APU_FRAG_FAULT;
            state_q      <= Done;
          end else begin
            state_q <= Div;
          end
        end
        Div: if (bit_q == 5'd0) begin
          if (div_ovf_w) begin
            cpl_q.status <= APU_FRAG_FAULT;
            cpl_q.color  <= '0;
            state_q      <= Done;
          end else if (chan_q == 2'd3) state_q <= Commit;
        end
        Commit: begin
          cpl_q.status <= APU_FRAG_OK;
          cpl_q.color  <= {ch_q[3], ch_q[2], ch_q[1], ch_q[0]};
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
      cpl_valid_o && cpl_o.status != APU_FRAG_OK |-> cpl_o.color == '0);
    `endif
  end
endmodule

// FragStore (frag) enable-0 fixture: Interpolated RGBA8 store of one covered sample.
module g6lc_apu_frag_fixture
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
  input  apu_frag_req_t req_i,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_frag_cpl_t cpl_o,
  input  logic [15:0] peek_x_i,
  input  logic [15:0] peek_y_i,
  input  logic [15:0] peek_stride_i,
  output logic [31:0] peek_px_o
);
  g6lc_apu_frag #(.Enable(Enable)) i_dut (.*);
endmodule
