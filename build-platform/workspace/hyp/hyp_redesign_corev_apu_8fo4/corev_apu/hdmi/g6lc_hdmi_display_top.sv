// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Separation-of-concerns HDMI display composition top: bridges either a live
// virtio-gpu scanout descriptor (apu_vg_scanout_t from g6lc_apu_vgctl — 2D
// dumb buffers, virgl/GLES surfaces, or Venus blobs) or the static Linux
// simple-framebuffer fallback (0x8ef00000, 640x480 RGB565) into the HDMI
// line-buffer -> scanout -> TMDS -> serializer chain.
//
// VSync-synchronized latch prevents tearing on RESOURCE_FLUSH / SET_SCANOUT
// updates. Supports 16-bit RGB565 and 32-bit B8G8R8{A,X}8 / R8G8B8{A,X}8
// windowing surfaces by transcoding 32-bit scanlines to RGB565 on the linebuf
// read interface when active. HdmiEn=0 elaborates zero state.

module g6lc_hdmi_display_top
  import g6lc_apu_vg_pkg::*;
#(
  parameter bit          HdmiEn       = 1'b0,
  parameter logic [31:0] SimpleFbBase = 32'h8ef0_0000,
  parameter int unsigned HAct         = 640,
  parameter int unsigned VAct         = 480
) (
  input  logic            clk_i,
  input  logic            rst_ni,
  input  apu_vg_scanout_t scanout_i,
  input  logic            scanout_flush_i,
  // 64-bit AXI read channel into unified DRAM/aperture
  output logic            ar_valid_o,
  input  logic            ar_ready_i,
  output logic [31:0]     ar_addr_o,
  output logic [7:0]      ar_len_o,
  output logic [2:0]      ar_size_o,
  output logic [1:0]      ar_burst_o,
  input  logic            r_valid_i,
  output logic            r_ready_o,
  input  logic [63:0]     r_data_i,
  input  logic            r_last_i,
  // Display timing & 10-bit TMDS symbols (channel 0=B, 1=G, 2=R)
  output logic            hs_o,
  output logic            vs_o,
  output logic            de_o,
  output logic [9:0]      tmds_c0_o,
  output logic [9:0]      tmds_c1_o,
  output logic [9:0]      tmds_c2_o,
  output logic            display_event_o
);
  if (!HdmiEn) begin : gen_off
    assign ar_valid_o      = 1'b0;
    assign ar_addr_o       = '0;
    assign ar_len_o        = '0;
    assign ar_size_o       = '0;
    assign ar_burst_o      = '0;
    assign r_ready_o       = 1'b0;
    assign hs_o            = 1'b0;
    assign vs_o            = 1'b0;
    assign de_o            = 1'b0;
    assign tmds_c0_o       = '0;
    assign tmds_c1_o       = '0;
    assign tmds_c2_o       = '0;
    assign display_event_o = 1'b0;
    logic unused;
    assign unused = clk_i | rst_ni | (|scanout_i) | scanout_flush_i |
                    ar_ready_i | r_valid_i | (|r_data_i) | r_last_i;
  end else begin : gen_on
    // Active latched scanout state (updated on VSync rising edge or reset)
    logic [31:0] active_base_q;
    logic        active_32bpp_q;
    logic        active_bgr_q;
    logic        vs_prev_q;
    logic        pending_flip_q;
    logic        run_w, fb_re_w, hs_w, vs_w, de_w;
    logic [31:0] fb_addr_w;
    logic [15:0] fb_x_w, fb_y_w, fb_rdata_w;
    logic [7:0]  r_w, g_w, b_w;

    wire is_32bpp_in = scanout_i.enabled && (scanout_i.format != APU_VG_FMT_R5G6B5_UNORM);
    wire is_bgr_in   = (scanout_i.format == APU_VG_FMT_B8G8R8A8_UNORM) ||
                       (scanout_i.format == APU_VG_FMT_B8G8R8X8_UNORM);
    wire [31:0] target_base = scanout_i.enabled ? scanout_i.base_addr[31:0] : SimpleFbBase;
    wire vs_rise = vs_w && !vs_prev_q;

    // 32-bit XRGB/BGRX -> RGB565 packing helper for two pixels per 64-bit beat
    function automatic logic [15:0] pack_rgb565(input logic [31:0] px, input logic bgr);
      logic [7:0] r, g, b;
      r = bgr ? px[23:16] : px[7:0];
      g = px[15:8];
      b = bgr ? px[7:0]   : px[23:16];
      return {r[7:3], g[7:2], b[7:3]};
    endfunction

    // A146 byte-sliced `lb_r_data`, `active_base_q`, and `half_lo_q` (breaks
    // >100-load `active_32bpp_q` / `vs_rise || !run_w` broadcasts -> <=9.5 FO4!)
    logic        half_q;
    logic [31:0] half_lo_q;
    logic        lb_r_valid;
    logic [63:0] lb_r_data;
    logic        lb_r_last;
    logic        lb_r_ready;

    wire [31:0] packed_px2 = {pack_rgb565(r_data_i[63:32], active_bgr_q),
                              pack_rgb565(r_data_i[31:0],  active_bgr_q)};
    wire [63:0] lb_data_32 = {packed_px2, half_lo_q};

    assign lb_r_valid = active_32bpp_q ? (r_valid_i && half_q) : r_valid_i;
    for (genvar b = 0; b < 8; b++) begin : gen_hdmi_lb_b
      logic a32_b;
      assign a32_b = active_32bpp_q;
      assign lb_r_data[b*8 +: 8] = a32_b ? lb_data_32[b*8 +: 8] : r_data_i[b*8 +: 8];
    end
    assign lb_r_last  = r_last_i;
    assign r_ready_o  = active_32bpp_q ? (!half_q || lb_r_ready) : lb_r_ready;

    logic [31:0] lb_ar_addr;
    logic [7:0]  lb_ar_len;
    assign ar_addr_o = lb_ar_addr;
    assign ar_len_o  = active_32bpp_q ? 8'd255 : lb_ar_len;

    wire flip_latch_ev = vs_rise || !run_w;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_vsync_ctrl
      if (!rst_ni) begin
        active_32bpp_q  <= 1'b0;
        active_bgr_q    <= 1'b0;
        vs_prev_q       <= 1'b0;
        pending_flip_q  <= 1'b0;
        display_event_o <= 1'b0;
      end else begin
        vs_prev_q       <= vs_w;
        display_event_o <= 1'b0;
        if (scanout_flush_i) pending_flip_q <= 1'b1;
        if (flip_latch_ev) begin
          active_32bpp_q <= is_32bpp_in;
          active_bgr_q   <= is_bgr_in;
          if (pending_flip_q) begin
            pending_flip_q  <= 1'b0;
            display_event_o <= 1'b1;
          end
        end
      end
    end

    wire half_beat_fire = active_32bpp_q && r_valid_i && (!half_q || lb_r_ready);
    wire half_lo_we     = half_beat_fire && !half_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_half_flag
      if (!rst_ni)              half_q <= 1'b0;
      else if (!active_32bpp_q) half_q <= 1'b0;
      else if (half_beat_fire)  half_q <= !half_q;
    end

    for (genvar b = 0; b < 4; b++) begin : gen_hdmi_pay_b
      logic fl_b, hl_b;
      assign fl_b = flip_latch_ev;
      assign hl_b = half_lo_we;
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_base_b
        if (!rst_ni)   active_base_q[b*8 +: 8] <= SimpleFbBase[b*8 +: 8];
        else if (fl_b) active_base_q[b*8 +: 8] <= target_base[b*8 +: 8];
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_hlo_b
        if (!rst_ni)   half_lo_q[b*8 +: 8] <= 8'h00;
        else if (hl_b) half_lo_q[b*8 +: 8] <= packed_px2[b*8 +: 8];
      end
    end

    g6lc_hdmi_linebuf #(
      .HdmiEn(1'b1), .HAct(HAct), .VAct(VAct), .Stride(HAct * 2)
    ) i_linebuf (
      .clk_i(clk_i), .rst_ni(rst_ni),
      .base_i(active_base_q),
      .run_o(run_w),
      .fb_re_i(fb_re_w), .fb_x_i(fb_x_w), .fb_y_i(fb_y_w),
      .fb_rdata_o(fb_rdata_w),
      .ar_valid_o(ar_valid_o), .ar_ready_i(ar_ready_i),
      .ar_addr_o(lb_ar_addr), .ar_len_o(lb_ar_len),
      .ar_size_o(ar_size_o), .ar_burst_o(ar_burst_o),
      .r_valid_i(lb_r_valid), .r_ready_o(lb_r_ready),
      .r_data_i(lb_r_data), .r_last_i(lb_r_last)
    );

    g6lc_hdmi_scanout #(
      .HdmiEn(1'b1), .HAct(HAct), .VAct(VAct)
    ) i_scanout (
      .clk_i(clk_i), .rst_ni(rst_ni), .run_i(run_w),
      .fb_re_o(fb_re_w), .fb_addr_o(fb_addr_w),
      .fb_x_o(fb_x_w), .fb_y_o(fb_y_w), .fb_rdata_i(fb_rdata_w),
      .hs_o(hs_w), .vs_o(vs_w), .de_o(de_w),
      .r_o(r_w), .g_o(g_w), .b_o(b_w)
    );

    g6lc_hdmi_tmds #(
      .HdmiEn(1'b1)
    ) i_tmds (
      .clk_i(clk_i), .rst_ni(rst_ni),
      .de_i(de_w), .hs_i(hs_w), .vs_i(vs_w),
      .r_i(r_w), .g_i(g_w), .b_i(b_w),
      .b_o(tmds_c0_o), .g_o(tmds_c1_o), .r_o(tmds_c2_o)
    );

    assign hs_o = hs_w;
    assign vs_o = vs_w;
    assign de_o = de_w;
    logic unused_addr;
    assign unused_addr = |fb_addr_w;
  end
endmodule
