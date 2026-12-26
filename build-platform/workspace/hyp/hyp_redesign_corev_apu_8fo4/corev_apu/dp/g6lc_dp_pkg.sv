// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// First-party VESA DisplayPort 1.2/1.4 SST transmitter constants and types.
// Shared by the 8b/10b encoder, scrambler, AUX/link-training masters, the
// SST stream framer, and the composition top. Pure declarations: no logic.

package g6lc_dp_pkg;

  // ------------------------------------------------------------------
  // Link-training / secondary-data K-symbols (ANSI X3.230 K-codes). The
  // byte value is the encoder data_i index: low five bits select the K28
  // comma row or the K23/27/29/30.7 row, high three bits select .y.
  // ------------------------------------------------------------------
  localparam logic [7:0] DP_K_SR  = 8'h1C;  // K28.0 scrambler reset
  localparam logic [7:0] DP_K_SS  = 8'h5C;  // K28.2 secondary-data start
  localparam logic [7:0] DP_K_BF  = 8'h7C;  // K28.3 blank fill
  localparam logic [7:0] DP_K_BS  = 8'hBC;  // K28.5 blank start
  localparam logic [7:0] DP_K_FE  = 8'hF7;  // K23.7 fill end
  localparam logic [7:0] DP_K_BE  = 8'hFB;  // K27.7 blank end
  localparam logic [7:0] DP_K_SE  = 8'hFD;  // K29.7 secondary-data end
  localparam logic [7:0] DP_K_FS  = 8'hFE;  // K30.7 fill start

  // Training-pattern data symbols (8b/10b data characters, k=0).
  localparam logic [7:0] DP_D10_2 = 8'h4A;  // D10.2, TPS1
  localparam logic [7:0] DP_D11_6 = 8'hCB;  // D11.6, TPS2

  // DPCD link-rate / lane-rate encodings (DPCD 0x00001 / 0x00000 units of
  // 0.27 GHz symbol rate).
  localparam logic [7:0] DP_RATE_RBR  = 8'h06;  // 1.62 GHz
  localparam logic [7:0] DP_RATE_HBR  = 8'h0A;  // 2.70 GHz
  localparam logic [7:0] DP_RATE_HBR2 = 8'h14;  // 5.40 GHz
  localparam logic [7:0] DP_RATE_HBR3 = 8'h1E;  // 8.10 GHz

  // Link-training / stream operating mode.
  typedef enum logic [1:0] {
    DP_LT_IDLE  = 2'd0,
    DP_LT_TPS1  = 2'd1,
    DP_LT_TPS2  = 2'd2,
    DP_LT_ACTIVE= 2'd3
  } dp_lt_mode_e;

  // AUX reply command nibbles carried in AUX RX byte 0 [3:0].
  localparam logic [3:0] DP_AUX_ACK   = 4'h0;
  localparam logic [3:0] DP_AUX_NACK  = 4'h1;
  localparam logic [3:0] DP_AUX_DEFER = 4'h2;

  // Native AUX request command nibbles (TX byte 0 [3:0]).
  localparam logic [3:0] DP_AUX_NATIVE_WRITE = 4'h8;
  localparam logic [3:0] DP_AUX_NATIVE_READ  = 4'h9;

  // DPCD register addresses used by the link-training master.
  localparam logic [19:0] DPCD_REV               = 20'h00000;
  localparam logic [19:0] DPCD_MAX_LINK_RATE     = 20'h00001;
  localparam logic [19:0] DPCD_MAX_LANE_COUNT    = 20'h00002;
  localparam logic [19:0] DPCD_LINK_BW_SET       = 20'h00100;
  localparam logic [19:0] DPCD_LANE_COUNT_SET    = 20'h00101;
  localparam logic [19:0] DPCD_TRAINING_PATTERN_SET = 20'h00102;
  localparam logic [19:0] DPCD_TRAINING_LANE0_SET   = 20'h00103;
  localparam logic [19:0] DPCD_LANE0_1_STATUS    = 20'h00202;
  localparam logic [19:0] DPCD_LANE2_3_STATUS    = 20'h00203;
  localparam logic [19:0] DPCD_LANE_ALIGN_STATUS = 20'h00204;

  // Main Stream Attribute packet, latched once per frame at VSync. The
  // field order below is the on-wire secondary-data order used by
  // g6lc_dp_stream (Mvid first, Nvid after Vheight, MISC0/MISC1 last).
  typedef struct packed {
    logic [23:0] mvid;         // pixel clock / link symbol clock ratio num
    logic [23:0] nvid;         // denominator
    logic [15:0] htotal;       // total horizontal (active + blanking)
    logic [15:0] vtotal;       // total vertical (active + blanking)
    logic [15:0] hstart;       // horizontal sync start position
    logic [15:0] vstart;       // vertical sync start position
    logic [15:0] hsync_width;  // horizontal sync width
    logic [15:0] vsync_width;  // vertical sync width
    logic [15:0] hwidth;       // horizontal active width
    logic [15:0] vheight;      // vertical active height
    logic [7:0]  misc0;        // color format / dynamic range / sync
    logic [7:0]  misc1;        // secondary colorimetry / content type
  } dp_msa_t;

endpackage
