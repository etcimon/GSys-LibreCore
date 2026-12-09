// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// CAN controller register core. A depth-1 transmit frame object plus a
// small receive FIFO sit behind a simple synchronous 32-bit register
// interface; the core presents the transmit machine with its frame,
// sequences receive frames through acceptance filtering into the FIFO,
// and aggregates interrupts. The depth-1 transmit object is a
// documented limitation of this integration stage: validation traffic
// waits for tx-done before re-arming, and a production message-object
// fifo replaces the single register set without touching the protocol
// leaves.
//
// Register map (word addresses):
//   0x00 CTRL    bit0 enable, bit1 loopback, bit2 listen-only
//   0x04 STATUS  bit0 tx busy, bit1 rx in frame, bit2 passive, bit3 bus-off,
//                bit4 error signaling, [15:8] TEC, [23:16] REC
//   0x08 BITTIM  [7:0] brp, [11:8] tseg1-1, [14:12] tseg2-1
//   0x0C IRQ     write: irq enable mask; read: irq status bits
//                bit0 rx frame available, bit1 tx done, bit2 error event,
//                bit3 bus-off entry  (write-1-to-clear on read side bits)
//   0x10 TXID    [28:0] identifier
//   0x14 TXFMT   bit0 ide, bit1 rtr, [7:4] dlc
//   0x18 TXD0    data bytes 0..3, byte0 in [31:24]
//   0x1C TXD1    data bytes 4..7
//   0x20 TXCMD   write 1: start transmission of the object
//   0x24 RXID    head frame identifier (read-only)
//   0x28 RXFMT   head frame format (read-only)
//   0x2C RXD0    head data low (read-only)
//   0x30 RXD1    head data high (read-only)
//   0x34 RXPOP   write 1: pop the receive FIFO
//   0x38 ACR     acceptance code {ide,id} in [29:0]
//   0x3C AMR     acceptance mask in [29:0], 1 = care; reset 0 = accept all

module g6lc_can_regs (
    input  logic        clk_i,
    input  logic        rst_ni,
    // register interface: single-cycle, always-ready
    input  logic        req_i,
    input  logic        we_i,
    input  logic [7:0]  addr_i,
    input  logic [31:0] wdata_i,
    output logic [31:0] rdata_o,
    // configuration out
    output logic        enable_o,
    output logic        loopback_o,
    output logic        listen_only_o,
    output logic [7:0]  brp_o,
    output logic [3:0]  tseg1_o,
    output logic [2:0]  tseg2_o,
    // transmit object
    output logic        tx_req_o,
    input  logic        tx_busy_i,
    input  logic        tx_done_i,
    input  logic        tx_nack_i,
    output logic [28:0] tx_id_o,
    output logic        tx_ide_o,
    output logic        tx_rtr_o,
    output logic [3:0]  tx_dlc_o,
    output logic [63:0] tx_data_o,
    // receive path
    input  logic        rx_valid_i,
    input  logic [28:0] rx_id_i,
    input  logic        rx_ide_i,
    input  logic        rx_rtr_i,
    input  logic [3:0]  rx_dlc_i,
    input  logic [63:0] rx_data_i,
    output logic        rx_ovf_o,
    // status in
    input  logic        rx_inframe_i,
    input  logic        passive_i,
    input  logic        busoff_i,
    input  logic        errsig_i,
    input  logic [7:0]  tec_i,
    input  logic [7:0]  rec_i,
    input  logic        err_evt_i,
    output logic        irq_o
);

  import g6lc_can_pkg::CAN_FRAME_BITS;

  logic        ctrl_en, ctrl_lb, ctrl_lo;
  logic [7:0]  brp;
  logic [3:0]  tseg1;
  logic [2:0]  tseg2;
  logic [3:0]  irq_en, irq_st;
  logic [28:0] txid;
  logic        txide, txrtr;
  logic [3:0]  txdlc;
  logic [63:0] txdata;
  logic        tx_armed;
  logic [29:0] acr, amr;

  assign enable_o = ctrl_en;
  assign loopback_o = ctrl_lb;
  assign listen_only_o = ctrl_lo;
  assign brp_o = brp;
  assign tseg1_o = tseg1;
  assign tseg2_o = tseg2;
  assign tx_id_o = txid;
  assign tx_ide_o = txide;
  assign tx_rtr_o = txrtr;
  assign tx_dlc_o = txdlc;
  assign tx_data_o = txdata;
  assign tx_req_o = tx_armed && !tx_busy_i;

  // receive fifo
  logic [CAN_FRAME_BITS-1:0] fifo_dout;
  logic fifo_empty, fifo_full, fifo_pop;
  logic filt_pass;
  wire  fifo_push = rx_valid_i && filt_pass && !fifo_full;
  assign rx_ovf_o = rx_valid_i && filt_pass && fifo_full;

  g6lc_can_filter u_filt (
    .acr_i(acr), .amr_i(amr),
    .id_i(rx_id_i), .ide_i(rx_ide_i), .pass_o(filt_pass)
  );

  g6lc_can_fifo #(.Width(CAN_FRAME_BITS), .Depth(4)) u_rxfifo (
    .clk_i, .rst_ni,
    .push_i(fifo_push),
    .push_data_i({rx_id_i, rx_ide_i, rx_rtr_i, rx_dlc_i, rx_data_i}),
    .full_o(fifo_full),
    .pop_i(fifo_pop),
    .data_o(fifo_dout),
    .empty_o(fifo_empty),
    .count_o()
  );

  // interrupt aggregation
  wire rx_avail = !fifo_empty;
  assign irq_o = |(irq_st & irq_en);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ctrl_en <= 1'b0; ctrl_lb <= 1'b0; ctrl_lo <= 1'b0;
      brp <= 8'd9; tseg1 <= 4'd5; tseg2 <= 3'd2;
      irq_en <= 4'd0; irq_st <= 4'd0;
      txid <= 29'd0; txide <= 1'b0; txrtr <= 1'b0;
      txdlc <= 4'd0; txdata <= 64'd0; tx_armed <= 1'b0;
      acr <= 30'd0; amr <= 30'd0;
      fifo_pop <= 1'b0;
    end else begin
      fifo_pop <= 1'b0;

      // transmit object lifecycle: armed by cmd, cleared by done
      if (tx_done_i) begin
        tx_armed <= 1'b0;
        irq_st[1] <= 1'b1;
      end
      if (tx_nack_i) tx_armed <= 1'b0;  // software re-arms on retry policy
      if (rx_valid_i && filt_pass) irq_st[0] <= 1'b1;
      if (err_evt_i) irq_st[2] <= 1'b1;
      if (busoff_i) irq_st[3] <= 1'b1;
      if (rx_avail) irq_st[0] <= irq_st[0] | rx_avail;

      if (req_i && we_i) begin
        case (addr_i[7:2])
          6'h00: begin
            ctrl_en <= wdata_i[0];
            ctrl_lb <= wdata_i[1];
            ctrl_lo <= wdata_i[2];
          end
          6'h02: begin
            brp <= wdata_i[7:0];
            tseg1 <= wdata_i[11:8];
            tseg2 <= wdata_i[14:12];
          end
          6'h03: begin
            irq_en <= wdata_i[19:16];
            irq_st <= irq_st & ~wdata_i[3:0]; // write-1-clear on low bits
          end
          6'h04: txid <= wdata_i[28:0];
          6'h05: begin
            txide <= wdata_i[0];
            txrtr <= wdata_i[1];
            txdlc <= wdata_i[7:4];
          end
          6'h06: txdata[63:32] <= wdata_i;
          6'h07: txdata[31:0] <= wdata_i;
          6'h08: if (wdata_i[0]) tx_armed <= 1'b1;
          6'h0d: if (wdata_i[0]) fifo_pop <= 1'b1;
          6'h0e: acr <= wdata_i[29:0];
          6'h0f: amr <= wdata_i[29:0];
          default: ;
        endcase
      end
    end
  end

  // read mux: slices hoisted into wires so the case carries no
  // constant part-selects inside the process (iverilog limitation)
  wire [31:0] rd00 = {29'd0, ctrl_lo, ctrl_lb, ctrl_en};
  wire [31:0] rd01 = {rec_i, tec_i, 3'd0, errsig_i, busoff_i, passive_i,
                      rx_inframe_i, tx_busy_i};
  wire [31:0] rd02 = {17'd0, tseg2, tseg1, brp};
  wire [31:0] rd03 = {12'd0, irq_en, 12'd0, irq_st};
  wire [31:0] rd04 = {3'd0, txid};
  wire [31:0] rd05 = {24'd0, txdlc, 2'd0, txrtr, txide};
  wire [31:0] rd06 = txdata[63:32];
  wire [31:0] rd07 = txdata[31:0];
  wire [31:0] rd09 = {3'd0, fifo_dout[98:70]};
  wire [31:0] rd0a = {24'd0, fifo_dout[67:64], 2'd0,
                      fifo_dout[68], fifo_dout[69]};
  wire [31:0] rd0b = fifo_dout[63:32];
  wire [31:0] rd0c = fifo_dout[31:0];
  wire [31:0] rd0e = {2'd0, acr};
  wire [31:0] rd0f = {2'd0, amr};

  always_comb begin
    case (addr_i[7:2])
      6'h00: rdata_o = rd00;
      6'h01: rdata_o = rd01;
      6'h02: rdata_o = rd02;
      6'h03: rdata_o = rd03;
      6'h04: rdata_o = rd04;
      6'h05: rdata_o = rd05;
      6'h06: rdata_o = rd06;
      6'h07: rdata_o = rd07;
      6'h09: rdata_o = rd09;
      6'h0a: rdata_o = rd0a;
      6'h0b: rdata_o = rd0b;
      6'h0c: rdata_o = rd0c;
      6'h0e: rdata_o = rd0e;
      6'h0f: rdata_o = rd0f;
      default: rdata_o = 32'd0;
    endcase
  end

endmodule
