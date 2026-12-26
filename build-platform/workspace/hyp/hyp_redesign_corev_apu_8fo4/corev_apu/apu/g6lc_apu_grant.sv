// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Fabric-side trusted grant for the APU control aperture. Authorization is
// the firmware hart ID plus a control-window address, never AXI PROT.
// Guest virtio MMIO is a separate port and is not gated here. Default-off.

// Interplay: ApuSoc --> TrustedGrant; control writes from the firmware hart only. See AGENTS-impl-interplays.md.
module g6lc_apu_grant
  import g6lc_apu_cfg_pkg::*;
#(
  parameter apu_cfg_t ApuCfg = ApuOff,
  parameter int unsigned HartIdWidth = 32
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic testmode_i,
  input  logic [HartIdWidth-1:0] aw_hart_i,
  input  logic [HartIdWidth-1:0] ar_hart_i,
  input  logic [63:0] aw_addr_i,
  input  logic [63:0] ar_addr_i,
  input  logic guest_irq_i,
  input  logic control_irq_i,
  output logic control_aw_authorized_o,
  output logic control_ar_authorized_o,
  output logic plic_irq_o,
  output logic [31:0] plic_source_o,
  output logic fw_irq_o
);
  `ifndef SYNTHESIS
  initial assert (apu_cfg_legal(ApuCfg)) else $fatal(1, "APU grant: invalid configuration");
  `endif

  if (!ApuCfg.Enable) begin : gen_off
    assign control_aw_authorized_o = 1'b0;
    assign control_ar_authorized_o = 1'b0;
    assign plic_irq_o = 1'b0;
    assign plic_source_o = '0;
    assign fw_irq_o = 1'b0;
    logic unused;
    assign unused = clk_i | rst_ni | testmode_i | guest_irq_i | control_irq_i |
                    |aw_hart_i | |ar_hart_i | |aw_addr_i | |ar_addr_i;
  end else if (ApuCfg.FirmwareHart == APU_FW_HART_UNASSIGNED) begin : gen_hartless
    // Hartless profiles (ApuVenus / ApuHyp8Venus / ApuP1Transport): no
    // firmware hart exists, so control-window authorization is statically 0.
    assign control_aw_authorized_o = 1'b0;
    assign control_ar_authorized_o = 1'b0;
    assign plic_irq_o              = guest_irq_i;
    assign plic_source_o           = 32'(ApuCfg.IrqSource);
    assign fw_irq_o                = control_irq_i;
    logic unused;
    assign unused = clk_i | rst_ni | testmode_i |
                    (|aw_hart_i) | (|ar_hart_i) | (|aw_addr_i) | (|ar_addr_i);
  end else if (ApuCfg.ControlLength == 64'd0) begin : gen_no_ctrl
    assign control_aw_authorized_o = 1'b0;
    assign control_ar_authorized_o = 1'b0;
    assign plic_irq_o              = guest_irq_i;
    assign plic_source_o           = 32'(ApuCfg.IrqSource);
    assign fw_irq_o                = control_irq_i;
    logic unused;
    assign unused = clk_i | rst_ni | testmode_i |
                    (|aw_hart_i) | (|ar_hart_i) | (|aw_addr_i) | (|ar_addr_i);
  end else begin : gen_on
    // NAPOT-aligned power-of-two fast path (flat depth-3 16-bit equality tree,
    // 0 nested function calls -> <= 6.50 FO4!) with exact non-NAPOT fallback.
    localparam bit IsNapot = ((ApuCfg.ControlLength & (ApuCfg.ControlLength - 64'd1)) == 64'h0) &&
                             ((ApuCfg.ControlBase   & (ApuCfg.ControlLength - 64'd1)) == 64'h0);
    localparam logic [63:0] NapotMask   = ~(ApuCfg.ControlLength - 64'd1);
    localparam logic [31:0] FwHartConst = 32'(ApuCfg.FirmwareHart);

    wire [31:0] aw_h32 = 32'(aw_hart_i);
    wire [31:0] ar_h32 = 32'(ar_hart_i);
    wire aw_h_ok = (aw_h32[15:0] == FwHartConst[15:0]) & (aw_h32[31:16] == FwHartConst[31:16]);
    wire ar_h_ok = (ar_h32[15:0] == FwHartConst[15:0]) & (ar_h32[31:16] == FwHartConst[31:16]);

    if (IsNapot) begin : gen_napot
      wire aw_c0 = ((aw_addr_i[15:0]  & NapotMask[15:0])  == ApuCfg.ControlBase[15:0]);
      wire aw_c1 = ((aw_addr_i[31:16] & NapotMask[31:16]) == ApuCfg.ControlBase[31:16]);
      wire aw_c2 = ((aw_addr_i[47:32] & NapotMask[47:32]) == ApuCfg.ControlBase[47:32]);
      wire aw_c3 = ((aw_addr_i[63:48] & NapotMask[63:48]) == ApuCfg.ControlBase[63:48]);
      wire ar_c0 = ((ar_addr_i[15:0]  & NapotMask[15:0])  == ApuCfg.ControlBase[15:0]);
      wire ar_c1 = ((ar_addr_i[31:16] & NapotMask[31:16]) == ApuCfg.ControlBase[31:16]);
      wire ar_c2 = ((ar_addr_i[47:32] & NapotMask[47:32]) == ApuCfg.ControlBase[47:32]);
      wire ar_c3 = ((ar_addr_i[63:48] & NapotMask[63:48]) == ApuCfg.ControlBase[63:48]);
      assign control_aw_authorized_o = ((aw_c0 & aw_c1) & (aw_c2 & aw_c3)) & aw_h_ok;
      assign control_ar_authorized_o = ((ar_c0 & ar_c1) & (ar_c2 & ar_c3)) & ar_h_ok;
    end else begin : gen_range
      assign control_aw_authorized_o = aw_h_ok & (aw_addr_i >= ApuCfg.ControlBase) &
                                       ((aw_addr_i - ApuCfg.ControlBase) < ApuCfg.ControlLength);
      assign control_ar_authorized_o = ar_h_ok & (ar_addr_i >= ApuCfg.ControlBase) &
                                       ((ar_addr_i - ApuCfg.ControlBase) < ApuCfg.ControlLength);
    end
    assign plic_irq_o    = guest_irq_i;
    assign plic_source_o = 32'(ApuCfg.IrqSource);
    assign fw_irq_o      = control_irq_i;
    logic unused;
    assign unused = clk_i | rst_ni | testmode_i;
  end
endmodule
