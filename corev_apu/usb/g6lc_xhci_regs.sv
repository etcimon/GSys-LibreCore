// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// xHCI host-controller register file, leaf level. Implements the register
// space geometry of the public xHCI specification so the stock Linux
// xhci_hcd driver sees a conforming layout:
//   - capability registers at BAR+0 (read-only geometry/capability
//     constants: CAPLENGTH, HCIVERSION, HCSPARAMS1..3, HCCPARAMS1, DBOFF,
//     RTSOFF), parameterized by slot/port/interrupter counts;
//   - operational registers at CAPLENGTH (USBCMD run/stop, USBSTS,
//     CRCR command-ring control with consumer-cycle-state bit, DCBAAP,
//     CONFIG max-slots-enabled);
//   - one interrupter's runtime registers at RTSOFF (IMAN interrupt
//     enable/pending, ERSTSZ, ERSTBA, ERDP with event-handler-busy write);
//   - doorbell array at DBOFF, whose writes pulse the doorbell outputs.
// Port status/control registers (PORTSC) are a separate leaf wired into the
// operational space by composition.

module g6lc_xhci_regs #(
    parameter integer MAX_SLOTS = 8,
    parameter integer MAX_PORTS = 4,
    parameter integer MAX_INTRS = 4,
    // capability register space length; operational base is CAPLENGTH.
    parameter logic [7:0] CAPLENGTH = 8'h20,
    parameter logic [31:0] RUNTIME_OFF = 32'h1000,
    parameter logic [31:0] DOORBELL_OFF = 32'h2000
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    // 32-bit register access port (single beat; composed onto AXI by the
    // integration wrapper, same seam as the net subsystem registers)
    input  logic [13:0] reg_addr_i,   // byte address within the xHCI window
    input  logic [31:0] reg_wdata_i,
    input  logic        reg_we_i,
    input  logic        reg_valid_i,
    output logic [31:0] reg_rdata_o,

    // hardware-visible state out / events in
    output logic        run_stop_o,      // USBCMD bit 0
    output logic        hc_reset_pulse_o,// USBCMD bit 1 write
    output logic        irq_enable_o,    // USBCMD bit 2
    output logic [7:0]  max_slots_en_o,  // CONFIG low byte
    output logic        cmd_ring_ccs_o,  // CRCR bit 0
    input  logic        halt_i,          // controller not ready / halted status
    input  logic        event_irq_i,     // interrupter event pending source
    output logic        irq_line_o,      // level interrupt output
    output logic        iman_ip_clr_o,   // pulse: software wrote IMAN.IP=1 (RW1C)
    output logic [MAX_SLOTS+MAX_PORTS-1:0] doorbell_pulse_o, // one per db cell
    output logic [7:0]  doorbell_target_o
);

  // operational registers (writable)
  logic [31:0] usbcmd_q, dnctrl_q, crcr_q, crcr_hi_q, dcbaap_lo_q, dcbaap_hi_q, config_q;
  logic iman_q_ie, iman_q_ip;
  logic iman_clr_q;
  logic [2:0] iman_clr_suppress_q;
  assign iman_ip_clr_o = iman_clr_q;
  logic [31:0] erstsz_q, erstba_lo_q, erstba_hi_q, erdp_lo_q, erdp_hi_q;
  logic hcrst_q;

  // capability constants
  logic [31:0] hcsparams1, hccparams1;
  always_comb begin
    // per xHCI spec: slots[7:0], max interrupters[18:8], max ports[31:24]
    hcsparams1 = {8'(MAX_PORTS), 5'd0, 11'(MAX_INTRS), 8'(MAX_SLOTS)};
    // HCCPARAMS1: xECP pointer bits[31:16] in dword units from capbase -
    // the supported-protocol chain lives at +0x3000 (0xC00 dwords), so the
    // stock driver's xhci_setup_port_arrays finds it instead of failing
    // probe with -ENODEV ("No Extended Capability registers"). bit0 AC64.
    hccparams1 = 32'h0C00_0001;
  end

  logic in_cap, in_op, in_rt, in_db, in_ext;
  always_comb begin
    in_cap = (reg_addr_i < CAPLENGTH);
    in_op  = (reg_addr_i >= CAPLENGTH) && (reg_addr_i < RUNTIME_OFF);
    in_rt  = (reg_addr_i >= RUNTIME_OFF) && (reg_addr_i < DOORBELL_OFF);
    in_db  = (reg_addr_i >= DOORBELL_OFF) && (reg_addr_i < 14'h3000);
    in_ext = (reg_addr_i >= 14'h3000) && (reg_addr_i < 14'h3100);
  end

  logic [13:0] op_off, rt_off, db_off;
  assign op_off = reg_addr_i - {6'd0, CAPLENGTH};
  assign rt_off = reg_addr_i - RUNTIME_OFF[13:0];
  assign db_off = reg_addr_i - DOORBELL_OFF[13:0];

  // ---------- reads ----------
  always_comb begin
    reg_rdata_o = 32'd0;
    if (in_cap) begin
      case (reg_addr_i[7:0])
        8'h00: reg_rdata_o = {16'h0100, 8'h00, CAPLENGTH};  // v1.0, caplength
        8'h04: reg_rdata_o = hcsparams1;
        8'h08: reg_rdata_o = 32'd0;                          // HCSPARAMS2
        8'h0C: reg_rdata_o = 32'd0;                          // HCSPARAMS3
        8'h10: reg_rdata_o = hccparams1;
        8'h14: reg_rdata_o = DOORBELL_OFF;
        8'h18: reg_rdata_o = RUNTIME_OFF;
        default: reg_rdata_o = 32'd0;
      endcase
    end else if (in_op) begin
      case (op_off[7:0])
        8'h00: reg_rdata_o = usbcmd_q;
        // USBSTS per spec: bit0 HCH (halted when not running), bit3 EINT,
        // bit11 CNR (controller ready: 0). Software polls HCH after clearing
        // RUN and after HCRST, and requires CNR=0 before proceeding.
        8'h04: reg_rdata_o = {20'd0, 1'b0, 7'd0, event_irq_i, 2'd0, ~run_stop_o};
        // PAGESIZE: bit0 = 4 KiB support; xhci_mem_init requires a nonzero
        // supported page size matching the kernel page size.
        8'h08: reg_rdata_o = 32'h1;
        8'h14: reg_rdata_o = dnctrl_q;
        8'h18: reg_rdata_o = crcr_q;
        8'h1C: reg_rdata_o = crcr_hi_q;
        8'h30: reg_rdata_o = dcbaap_lo_q;
        8'h34: reg_rdata_o = dcbaap_hi_q;
        8'h38: reg_rdata_o = config_q;
        default: reg_rdata_o = 32'd0;
      endcase
    end else if (in_rt) begin
      case (rt_off[7:0])
        8'h20: reg_rdata_o = {30'd0, iman_q_ie, iman_q_ip};
        8'h28: reg_rdata_o = erstsz_q;
        8'h30: reg_rdata_o = erstba_lo_q;
        8'h34: reg_rdata_o = erstba_hi_q;
        8'h38: reg_rdata_o = erdp_lo_q;
        8'h3C: reg_rdata_o = erdp_hi_q;
        default: reg_rdata_o = 32'd0;
      endcase
    end else if (in_ext) begin
      // xHCI supported-protocol capability chain (spec 7.2), read-only
      // constants. One USB 2.0 protocol cap covering all ports: honest for
      // the witness configuration (tied-off serial seam, no usb3 phy
      // behavior to expose) and sufficient for stock probe - kernels with
      // zero usb3 ports simply skip the shared hcd. next=0 ends the chain.
      case (reg_addr_i[7:0])
        8'h00: reg_rdata_o = 32'h0200_0002;  // cap id 2, next 0, rev 2.0 (major bits31:24)
        8'h04: reg_rdata_o = 32'h2042_5355;  // "USB " name string
        8'h08: reg_rdata_o = 32'h1 | (MAX_PORTS << 8); // port off 1, count MAX_PORTS
        8'h0C: reg_rdata_o = 32'd0;          // slot type 0, psic 0 (usb2 implied speeds)
        default: reg_rdata_o = 32'd0;
      endcase
    end
  end

  // ---------- writes ----------
  logic [7:0] db_index;
  assign db_index = db_off[7:2];

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      usbcmd_q <= 32'd0;
      dnctrl_q <= 32'd0;
      crcr_q <= 32'd0;
      crcr_hi_q <= 32'd0;
      dcbaap_lo_q <= 32'd0;
      dcbaap_hi_q <= 32'd0;
      config_q <= 32'd0;
      iman_q_ie <= 1'b0;
      iman_q_ip <= 1'b0;
      iman_clr_q <= 1'b0;
      iman_clr_suppress_q <= 3'd0;
      erstsz_q <= 32'd0;
      erstba_lo_q <= 32'd0;
      erstba_hi_q <= 32'd0;
      erdp_lo_q <= 32'd0;
      erdp_hi_q <= 32'd0;
      hcrst_q <= 1'b0;
      doorbell_pulse_o <= '0;
      doorbell_target_o <= 8'd0;
    end else begin
      hcrst_q <= 1'b0;
      doorbell_pulse_o <= '0;
      iman_clr_q <= 1'b0;
      if (iman_clr_suppress_q != 3'd0)
        iman_clr_suppress_q <= iman_clr_suppress_q - 3'd1;
      // event irq pending is sticky while the source asserts - except during
      // the clear round-trip window: the interrupter leaf clears its own ip a
      // cycle after the ack pulse, and without suppression its still-asserted
      // level re-sets this bit in exactly that overlap cycle, making IP
      // impossible for software to clear (witness: USBWIT_IMAN_CLEAR_FAIL).
      if (event_irq_i && (iman_clr_suppress_q == 3'd0)) iman_q_ip <= 1'b1;

      // HCRST self-clears when reset completes (the composed reset is
      // single-cycle); software polls bit1 for completion before CNR.
      // Placed before the write decode so a same-cycle write wins.
      if (usbcmd_q[1]) usbcmd_q[1] <= 1'b0;

      if (reg_valid_i && reg_we_i) begin
        if (in_op) begin
          case (op_off[7:0])
            8'h00: begin
              usbcmd_q <= reg_wdata_i;
              if (reg_wdata_i[1]) hcrst_q <= 1'b1;
            end
            8'h14: dnctrl_q <= reg_wdata_i;
            8'h18: crcr_q <= reg_wdata_i;
            8'h1C: crcr_hi_q <= reg_wdata_i;
            8'h30: dcbaap_lo_q <= reg_wdata_i;
            8'h34: dcbaap_hi_q <= reg_wdata_i;
            8'h38: config_q <= reg_wdata_i;
            default: ;
          endcase
        end else if (in_rt) begin
          case (rt_off[7:0])
            8'h20: begin
              iman_q_ie <= reg_wdata_i[1];
              if (reg_wdata_i[0]) begin
                iman_q_ip <= 1'b0;  // IP is write-1-clear
                iman_clr_q <= 1'b1; // forward the ack to the interrupter leaf
                iman_clr_suppress_q <= 3'd4; // cover the leaf clear latency
              end
            end
            8'h28: erstsz_q <= reg_wdata_i;
            8'h30: erstba_lo_q <= reg_wdata_i;
            8'h34: erstba_hi_q <= reg_wdata_i;
            8'h38: erdp_lo_q <= reg_wdata_i & ~32'h8; // EHB write-clears busy
            8'h3C: erdp_hi_q <= reg_wdata_i;
            default: ;
          endcase
        end else if (in_db) begin
          if (db_index < (MAX_SLOTS + MAX_PORTS)) begin
            doorbell_pulse_o[db_index] <= 1'b1;
            doorbell_target_o <= reg_wdata_i[7:0];
          end
        end
      end
    end
  end

  assign run_stop_o = usbcmd_q[0];
  assign hc_reset_pulse_o = hcrst_q;
  assign irq_enable_o = usbcmd_q[2];
  assign max_slots_en_o = config_q[7:0];
  assign cmd_ring_ccs_o = crcr_q[0];
  assign irq_line_o = irq_enable_o & iman_q_ie & iman_q_ip;

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
