// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// g6lc CAN 2.0B controller, top integration. The decomposition mirrors
// the hyp8 network subsystem layout: leaf modules with crisp
// registered contracts, wired here in one direction of the execution
// path â€”
//
//   btl (bit timing)  -> slot stream -> rx / tx / err machines
//   rx/tx error events -> err confinement -> teardown back to rx/tx
//   rx frames + tx object  <->  register core  <->  host bus
//
// The bus drive is the wired-AND composition of three dominant-pull
// sources: transmitter content, receiver ACK, and the active error
// flag. The loopback and listen-only modes fold in at this one point,
// so the leaves never branch on them beyond the documented ack rules.
//
// The host window is the SJA1000 PeliCAN byte map: stock Linux
// SocketCAN (nxp,sja1000 binding) operates the controller without any
// custom driver. See architecture/uncore/g6lc-can-controller.md.
//
// Validation scope note: synchronous isolated benches share one time
// base across all nodes; the hard-sync simplification in g6lc_can_btl
// is invisible there. Production asynchronous operation requires the
// SJW phase-error refinement noted in the bit-timing leaf.

module g6lc_can (
    input  logic        clk_i,
    input  logic        rst_ni,
    // host register interface
    input  logic        reg_req_i,
    input  logic        reg_we_i,
    input  logic [7:0]  reg_addr_i,
    input  logic [7:0]  reg_wdata_i,
    output logic [7:0]  reg_rdata_o,
    // bus pins: wired-AND physical layer, recessive = 1
    input  logic        can_rx_i,
    output logic        can_tx_o,
    output logic        irq_o
);

  // configuration
  logic       en, lb, lo;
  logic [7:0] brp;
  logic [3:0] tseg1;
  logic [2:0] tseg2;

  // slot stream
  logic slot_valid, slot_bit;

  // machine inter-wiring
  logic tx_busy, tx_done, tx_nack, tx_arblost, tx_drive, tx_errbit;
  logic rx_idle, rx_ackpull, rx_valid, rx_inframe;
  logic rx_estuff, rx_eform, rx_ecrc;
  logic [28:0] rx_id;
  logic        rx_ide, rx_rtr;
  logic [3:0]  rx_dlc;
  logic [63:0] rx_data;
  logic teardown, flagpull;
  logic [7:0] tec, rec;
  logic       passive, busoff;

  // register core wiring
  logic        tx_req;
  logic [28:0] tx_id;
  logic        tx_ide, tx_rtr;
  logic [3:0]  tx_dlc;
  logic [63:0] tx_data;
  logic        errsig;

  assign errsig = teardown;

  // ---------------- physical composition ----------------
  // the node pulls dominant if any source requests it. The pull is
  // re-registered at the bit boundary: the slot machines compute their
  // drive one bit ahead at the sample point, and this register holds
  // the application of that drive until the bit actually starts, so
  // wire transitions are bit-boundary-aligned exactly as ISO 11898-1
  // transceivers behave — hard-synced receivers then sample solidly
  // inside the bit rather than near a transition.
  logic bit_start;
  logic pull_q;
  wire pull_dom = tx_drive | rx_ackpull | flagpull;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) pull_q <= 1'b0;
    else if (!en) pull_q <= 1'b0;
    else if (bit_start) pull_q <= pull_dom;
  end
  assign can_tx_o = (en && pull_q) ? 1'b0 : 1'b1;
  wire bus_wire = lb ? can_tx_o : can_rx_i;

  // ---------------- leaves ----------------
  g6lc_can_btl u_btl (
    .clk_i, .rst_ni,
    .enable_i(en),
    .brp_i(brp), .tseg1_i(tseg1), .tseg2_i(tseg2),
    .bus_i(bus_wire),
    .drive_i(pull_dom && en),
    .idle_i(rx_idle),
    .slot_valid_o(slot_valid),
    .slot_bit_o(slot_bit),
    .bit_start_o(bit_start)
  );

  g6lc_can_tx u_tx (
    .clk_i, .rst_ni,
    .enable_i(en),
    .loopback_i(lb),
    .busoff_i(busoff),
    .slot_valid_i(slot_valid),
    .slot_bit_i(slot_bit),
    .rx_idle_i(rx_idle),
    .teardown_i(teardown),
    .tx_req_i(tx_req),
    .tx_id_i(tx_id),
    .tx_ide_i(tx_ide),
    .tx_rtr_i(tx_rtr),
    .tx_dlc_i(tx_dlc),
    .tx_data_i(tx_data),
    .busy_o(tx_busy),
    .done_o(tx_done),
    .nack_o(tx_nack),
    .arb_lost_o(tx_arblost),
    .drive_o(tx_drive),
    .err_bit_o(tx_errbit)
  );

  g6lc_can_rx u_rx (
    .clk_i, .rst_ni,
    .enable_i(en),
    .listen_only_i(lo),
    .slot_valid_i(slot_valid),
    .slot_bit_i(slot_bit),
    .tx_active_i(tx_busy),
    .teardown_i(teardown),
    .idle_o(rx_idle),
    .ack_pull_o(rx_ackpull),
    .rx_valid_o(rx_valid),
    .rx_id_o(rx_id),
    .rx_ide_o(rx_ide),
    .rx_rtr_o(rx_rtr),
    .rx_dlc_o(rx_dlc),
    .rx_data_o(rx_data),
    .err_stuff_o(rx_estuff),
    .err_form_o(rx_eform),
    .err_crc_o(rx_ecrc),
    .inframe_o(rx_inframe)
  );

  g6lc_can_err u_err (
    .clk_i, .rst_ni,
    .enable_i(en),
    .listen_only_i(lo),
    .slot_valid_i(slot_valid),
    .slot_bit_i(slot_bit),
    .rx_err_i(rx_estuff | rx_eform | rx_ecrc),
    .tx_err_i(tx_errbit),
    .tx_done_i(tx_done),
    .rx_done_i(rx_valid),
    .tx_active_i(tx_busy),
    .teardown_o(teardown),
    .flag_pull_o(flagpull),
    .tec_o(tec),
    .rec_o(rec),
    .passive_o(passive),
    .busoff_o(busoff)
  );

  g6lc_can_pelican u_regs (
    .clk_i, .rst_ni,
    .req_i(reg_req_i),
    .we_i(reg_we_i),
    .addr_i(reg_addr_i),
    .wdata_i(reg_wdata_i),
    .rdata_o(reg_rdata_o),
    .enable_o(en),
    .loopback_o(lb),
    .listen_only_o(lo),
    .brp_o(brp),
    .tseg1_o(tseg1),
    .tseg2_o(tseg2),
    .tx_req_o(tx_req),
    .tx_busy_i(tx_busy),
    .tx_done_i(tx_done),
    .tx_nack_i(tx_nack),
    .tx_arblost_i(tx_arblost),
    .tx_id_o(tx_id),
    .tx_ide_o(tx_ide),
    .tx_rtr_o(tx_rtr),
    .tx_dlc_o(tx_dlc),
    .tx_data_o(tx_data),
    .rx_valid_i(rx_valid),
    .rx_id_i(rx_id),
    .rx_ide_i(rx_ide),
    .rx_rtr_i(rx_rtr),
    .rx_dlc_i(rx_dlc),
    .rx_data_i(rx_data),
    .rx_inframe_i(rx_inframe),
    .passive_i(passive),
    .busoff_i(busoff),
    .errsig_i(errsig),
    .tec_i(tec),
    .rec_i(rec),
    .err_evt_i(rx_estuff | rx_eform | rx_ecrc | tx_errbit),
    .irq_o(irq_o)
  );

endmodule
