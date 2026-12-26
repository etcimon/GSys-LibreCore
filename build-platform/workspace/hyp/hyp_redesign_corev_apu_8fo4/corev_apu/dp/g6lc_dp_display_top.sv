// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Separation-of-concerns DisplayPort 1.2/1.4 SST transmitter composition
// top: the HDMI-style AXI -> line-buffer -> scanout front end (live
// virtio-gpu apu_vg_scanout_t descriptor or the 0x8ef00000 simplefb
// fallback, VSync-latched, 16bpp RGB565 and 32bpp BGRA8/RGBA8 transcoded to
// RGB565) feeds the DP AUX/DPCD + link-training + SST-stream chain and
// exposes the per-lane 8b/10b main-link symbols.
//
// g6lc_dp_aux owns the DPCD command seam and the byte-level AUX PHY plus
// HPD debounce/IRQ; g6lc_dp_link_train walks TPS1->TPS2->ACTIVE over that
// seam and drives g6lc_dp_stream's lt_mode/active_lanes. DpEn=0 ties every
// output off and elaborates no state.
//
// MSA convention: the reused g6lc_hdmi_scanout raster is active-first
// (de high for the first HAct clocks of each line, blanking trails), so
// hstart/vstart are 0 and Htotal/Vtotal are the full line/frame periods.
// misc0 = 8'h20 is the VESA-range RGB 8bpc asynchronous MISC0 encoding
// (COLOR_DEPTH[7:5]=001, COMPONENT_FORMAT[2:1]=00, DYNAMIC_RANGE[3]=0,
// YCbCr[4]=0, CLOCK_MODE[0]=0); misc1 = 8'h00 legacy RGB.

module g6lc_dp_display_top
  import g6lc_apu_vg_pkg::*;
  import g6lc_dp_pkg::*;
#(
  parameter bit          DpEn         = 1'b0,
  parameter int unsigned NumLanes     = 4,
  parameter logic [31:0] SimpleFbBase = 32'h8ef0_0000,
  parameter int unsigned HAct         = 640,
  parameter int unsigned VAct         = 480,
  parameter int unsigned TrainWaitCycles = 16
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
  // AUX byte-level PHY + hot-plug detect (active-low)
  input  logic            hpd_i,
  output logic            aux_tx_valid_o,
  input  logic            aux_tx_ready_i,
  output logic [7:0]      aux_tx_data_o,
  output logic            aux_tx_last_o,
  input  logic            aux_rx_valid_i,
  input  logic [7:0]      aux_rx_data_i,
  input  logic            aux_rx_last_i,
  // Main-link 10-bit 8b/10b lane symbols + status
  output logic [NumLanes-1:0][9:0] dp_sym_o,
  output logic            link_up_o,
  output logic            hpd_connected_o,
  output logic            hpd_irq_o,
  output logic            msa_sent_o,
  output logic            hs_o,
  output logic            vs_o,
  output logic            de_o,
  output logic            display_event_o
);
  if (!DpEn) begin : gen_off
    assign ar_valid_o       = 1'b0;
    assign ar_addr_o        = '0;
    assign ar_len_o         = '0;
    assign ar_size_o        = '0;
    assign ar_burst_o       = '0;
    assign r_ready_o        = 1'b0;
    assign aux_tx_valid_o   = 1'b0;
    assign aux_tx_data_o    = '0;
    assign aux_tx_last_o    = 1'b0;
    assign dp_sym_o         = '0;
    assign link_up_o        = 1'b0;
    assign hpd_connected_o  = 1'b0;
    assign hpd_irq_o        = 1'b0;
    assign msa_sent_o       = 1'b0;
    assign hs_o             = 1'b0;
    assign vs_o             = 1'b0;
    assign de_o             = 1'b0;
    assign display_event_o  = 1'b0;
    logic unused;
    assign unused = clk_i | rst_ni | (|scanout_i) | scanout_flush_i |
                    ar_ready_i | r_valid_i | (|r_data_i) | r_last_i |
                    hpd_i | aux_tx_ready_i | aux_rx_valid_i |
                    (|aux_rx_data_i) | aux_rx_last_i;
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

    // Stage scanout_i format/base decode by 1 pixel clock (scanout_i changes
    // only on VSync/flush) to keep 8-bit format compares off the VSync latch.
    logic [31:0] sc_base_q;
    logic        sc_32bpp_q, sc_bgr_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        sc_base_q  <= SimpleFbBase;
        sc_32bpp_q <= 1'b0;
        sc_bgr_q   <= 1'b0;
      end else begin
        sc_base_q  <= scanout_i.enabled ? scanout_i.base_addr[31:0] : SimpleFbBase;
        sc_32bpp_q <= scanout_i.enabled && (scanout_i.format != APU_VG_FMT_R5G6B5_UNORM);
        sc_bgr_q   <= (scanout_i.format == APU_VG_FMT_B8G8R8A8_UNORM) ||
                      (scanout_i.format == APU_VG_FMT_B8G8R8X8_UNORM);
      end
    end
    wire vs_rise = vs_w & ~vs_prev_q;

    // 32-bit XRGB/BGRX -> RGB565 packing helper for two pixels per 64-bit beat
    function automatic logic [15:0] pack_rgb565(input logic [31:0] px, input logic bgr);
      logic [7:0] r, g, b;
      r = bgr ? px[23:16] : px[7:0];
      g = px[15:8];
      b = bgr ? px[7:0]   : px[23:16];
      return {r[7:3], g[7:2], b[7:3]};
    endfunction

    // For 32bpp mode, two 64-bit beats supply 4 RGB565 pixels into linebuf.
    // Replicated shadow flops for active_32bpp (A146 load isolation:
    // active_32bpp_q drives only 4 control pins -> 0 FO4 launch load;
    // active_32bpp_byte_q[7:0] each drive 8 bits of lb_r_data -> <=1.4 FO4 load).
    logic [7:0]  active_32bpp_byte_q;
    logic        half_q;
    logic [31:0] half_lo_q;
    logic        lb_r_valid;
    logic [63:0] lb_r_data;
    logic        lb_r_last;
    logic        lb_r_ready;

    wire [31:0] pack_pair_w = {pack_rgb565(r_data_i[63:32], active_bgr_q),
                               pack_rgb565(r_data_i[31:0],  active_bgr_q)};
    wire [63:0] pack_full_w = {pack_pair_w, half_lo_q};
    assign lb_r_valid = r_valid_i & (~active_32bpp_q | half_q);
    for (genvar gb = 0; gb < 8; gb++) begin : g_lb_mux
      assign lb_r_data[8*gb +: 8] = active_32bpp_byte_q[gb]
                                    ? pack_full_w[8*gb +: 8]
                                    : r_data_i[8*gb +: 8];
    end
    assign lb_r_last  = r_last_i;
    assign r_ready_o  = lb_r_ready | (active_32bpp_q & ~half_q);

    logic [31:0] lb_ar_addr;
    logic [7:0]  lb_ar_len;
    assign ar_addr_o = lb_ar_addr;
    assign ar_len_o  = active_32bpp_q ? 8'd255 : lb_ar_len;

    // H-PT1 split VSync flip registers: base address vs narrow format control
    // (eliminates 32-bit vs_rise guard broadcast load).
    wire flip_en_w = vs_rise | ~run_w;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) active_base_q <= SimpleFbBase;
      else if (flip_en_w) active_base_q <= sc_base_q;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        active_32bpp_q      <= 1'b0;
        active_32bpp_byte_q <= '0;
        active_bgr_q        <= 1'b0;
        vs_prev_q           <= 1'b0;
        pending_flip_q      <= 1'b0;
        display_event_o     <= 1'b0;
      end else begin
        vs_prev_q       <= vs_w;
        display_event_o <= 1'b0;
        if (flip_en_w) begin
          active_32bpp_q      <= sc_32bpp_q;
          active_32bpp_byte_q <= {8{sc_32bpp_q}};
          active_bgr_q        <= sc_bgr_q;
          pending_flip_q      <= 1'b0;
          display_event_o     <= pending_flip_q | scanout_flush_i;
        end else if (scanout_flush_i) begin
          pending_flip_q      <= 1'b1;
        end
      end
    end

    // Split 32-bit half_lo_q into four 8-bit byte-slice processes so each
    // r_valid_i & ~half_q enable drives only 8 flops (<= 6.5 FO4 CLOSED!).
    wire cap_half_w = r_valid_i & ~half_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni)              half_q <= 1'b0;
      else if (!active_32bpp_q) half_q <= 1'b0;
      else if (!half_q)         half_q <= r_valid_i;
      else if (r_valid_i & lb_r_ready) half_q <= 1'b0;
    end
    for (genvar gh = 0; gh < 4; gh++) begin : g_half_lo
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni)         half_lo_q[8*gh +: 8] <= '0;
        else if (cap_half_w) half_lo_q[8*gh +: 8] <= pack_pair_w[8*gh +: 8];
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

    assign hs_o = hs_w;
    assign vs_o = vs_w;
    assign de_o = de_w;
    logic unused_addr;
    assign unused_addr = |fb_addr_w;

    // ---------------------------------------------------------------
    // DisplayPort SST chain: AUX/DPCD + link training + stream framer.
    // ---------------------------------------------------------------
    // g6lc_hdmi_scanout porch defaults: HFp=16 HSyncW=96 HBp=48,
    // VFp=10 VSyncW=2 VBp=33 -> HTotal=HAct+160, VTotal=VAct+45.
    localparam int unsigned HTotal = HAct + 160;
    localparam int unsigned VTotal = VAct + 45;

    dp_msa_t msa_w;
    assign msa_w = '{
      mvid:        24'd0,
      nvid:        24'd0,
      htotal:      16'(HTotal),
      vtotal:      16'(VTotal),
      hstart:      16'd0,
      vstart:      16'd0,
      hsync_width: 16'd96,
      vsync_width: 16'd2,
      hwidth:      16'(HAct),
      vheight:     16'(VAct),
      misc0:       8'h20,
      misc1:       8'h00
    };

    // AUX master <-> command seam; PHY + HPD to the top-level pins.
    logic        aux_cmd_valid, aux_cmd_ready, aux_cmd_write;
    logic [19:0] aux_cmd_addr;
    logic [7:0]  aux_cmd_wdata;
    logic        aux_rsp_valid, aux_rsp_ok;
    logic [3:0]  aux_rsp_status;
    logic [7:0]  aux_rsp_rdata;

    logic        hpd_connected_w;

    g6lc_dp_aux #(
      .DpEn(1'b1)
    ) i_aux (
      .clk_i(clk_i), .rst_ni(rst_ni),
      .cmd_valid_i(aux_cmd_valid), .cmd_ready_o(aux_cmd_ready),
      .cmd_write_i(aux_cmd_write), .cmd_addr_i(aux_cmd_addr),
      .cmd_wdata_i(aux_cmd_wdata),
      .rsp_valid_o(aux_rsp_valid), .rsp_ok_o(aux_rsp_ok),
      .rsp_status_o(aux_rsp_status), .rsp_rdata_o(aux_rsp_rdata),
      .aux_tx_valid_o(aux_tx_valid_o), .aux_tx_ready_i(aux_tx_ready_i),
      .aux_tx_data_o(aux_tx_data_o), .aux_tx_last_o(aux_tx_last_o),
      .aux_rx_valid_i(aux_rx_valid_i), .aux_rx_data_i(aux_rx_data_i),
      .aux_rx_last_i(aux_rx_last_i),
      .hpd_i(hpd_i), .hpd_connected_o(hpd_connected_w), .hpd_irq_o(hpd_irq_o)
    );

    assign hpd_connected_o = hpd_connected_w;

    dp_lt_mode_e      lt_mode_w;
    logic [2:0]      active_lanes_w;
    logic [7:0]      active_rate_w;
    logic            link_up_w, train_fail_w;
    logic [NumLanes-1:0]      lane_k_w;
    logic [NumLanes-1:0][7:0] lane_byte_w;

    g6lc_dp_link_train #(
      .DpEn(1'b1), .MaxLanes(NumLanes), .MaxRate(DP_RATE_HBR),
      .TrainWaitCycles(TrainWaitCycles)
    ) i_train (
      .clk_i(clk_i), .rst_ni(rst_ni),
      .hpd_connected_i(hpd_connected_w), .retrain_i(1'b0),
      .aux_cmd_valid_o(aux_cmd_valid), .aux_cmd_ready_i(aux_cmd_ready),
      .aux_cmd_write_o(aux_cmd_write), .aux_cmd_addr_o(aux_cmd_addr),
      .aux_cmd_wdata_o(aux_cmd_wdata),
      .aux_rsp_valid_i(aux_rsp_valid), .aux_rsp_ok_i(aux_rsp_ok),
      .aux_rsp_rdata_i(aux_rsp_rdata),
      .lt_mode_o(lt_mode_w), .active_lanes_o(active_lanes_w),
      .active_rate_o(active_rate_w), .link_up_o(link_up_w),
      .train_fail_o(train_fail_w)
    );

    assign link_up_o = link_up_w;

    g6lc_dp_stream #(
      .DpEn(1'b1), .NumLanes(NumLanes)
    ) i_stream (
      .clk_i(clk_i), .rst_ni(rst_ni),
      .lt_mode_i(lt_mode_w), .active_lanes_i(active_lanes_w),
      .msa_i(msa_w),
      .hs_i(hs_w), .vs_i(vs_w), .de_i(de_w),
      .r_i(r_w), .g_i(g_w), .b_i(b_w),
      .lane_sym_o(dp_sym_o), .lane_k_o(lane_k_w), .lane_byte_o(lane_byte_w),
      .msa_sent_o(msa_sent_o)
    );

    // Sink per-lane post-scramble observability + training side outputs.
    logic unused_dp;
    assign unused_dp = |active_rate_w | train_fail_w | |aux_rsp_status |
                       |lane_k_w | (|lane_byte_w);

  end
endmodule
