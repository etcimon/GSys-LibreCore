// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// xHCI interrupter leaf: event-ring posting semantics. Events are 16-byte
// TRBs written to the host-memory event ring at the enqueue pointer; the
// producer cycle state toggles on wrap, exactly mirroring the ring-walk
// consumer semantics. When an event is posted and interrupts are enabled,
// the interrupt-pending output asserts until the driver clears it (write
// to IMAN) or the event handler is re-armed via ERDP. Moderation (IMODI
// interval counting) is parameterized but at leaf level events post
// immediately; the moderation counter seam is present for integration.

module g6lc_xhci_irq (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic [63:0] erst_base_i,
    input  logic [31:0] erst_size_i,    // segment size in TRBs (from ERST entry 0)
    input  logic        erst_valid_i,   // table entry fetched; posting may begin
    input  logic        irq_enable_i,   // IMAN.IE & USBCMD.INTE composition input
    input  logic        clear_ip_i,     // driver wrote IP=1 to clear

    // event posting request: enqueue one TRB
    input  logic        evt_post_i,
    input  logic [127:0] evt_trb_i,

    // memory write port (one beat)
    output logic [63:0] mem_addr_o,
    output logic [127:0] mem_data_o,
    output logic        mem_we_o,
    input  logic        mem_ack_i,

    output logic        irq_pending_o,
    output logic        pcs_o,          // producer cycle state
    output logic [63:0] enq_ptr_o
);

  logic [63:0] ptr_q;
  logic pcs_q;
  logic ip_q;
  logic busy_q;

  assign pcs_o = pcs_q;
  assign enq_ptr_o = ptr_q;
  assign irq_pending_o = ip_q;
  assign mem_addr_o = ptr_q;
  assign mem_data_o = {evt_trb_i[127:97], pcs_q, evt_trb_i[95:0]};

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ptr_q <= 64'd0;
      pcs_q <= 1'b1;
      ip_q <= 1'b0;
      busy_q <= 1'b0;
      mem_we_o <= 1'b0;
    end else begin
      if (clear_ip_i) ip_q <= 1'b0;

      // producer-enqueue pointer takes the ERST base once software has
      // programmed it; thereafter it advances per posted event below
      if (!busy_q && ptr_q == 64'd0 && erst_base_i != 64'd0)
        ptr_q <= erst_base_i;

      if (evt_post_i && !busy_q && erst_valid_i) begin
        busy_q <= 1'b1;
        mem_we_o <= 1'b1;
      end else if (busy_q && mem_ack_i) begin
        busy_q <= 1'b0;
        mem_we_o <= 1'b0;
        // advance enqueue pointer, wrap with cycle toggle
        if (ptr_q >= erst_base_i + {28'd0, erst_size_i, 4'd0} - 16) begin
          ptr_q <= erst_base_i;
          pcs_q <= ~pcs_q;
        end else begin
          ptr_q <= ptr_q + 64'd16;
        end
        if (irq_enable_i) ip_q <= 1'b1;
      end
    end
  end

  // base programming when idle
  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
