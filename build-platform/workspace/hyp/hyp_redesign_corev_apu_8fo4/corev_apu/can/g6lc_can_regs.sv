// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// CAN controller register core (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Isolates config, TX frame, TX arm/pop, and IRQ status into independent
// always_ff domains (H-PT1).

module g6lc_can_regs (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        req_i,
    input  logic        we_i,
    input  logic [7:0]  addr_i,
    input  logic [31:0] wdata_i,
    output logic [31:0] rdata_o,
    output logic        enable_o,
    output logic        loopback_o,
    output logic        listen_only_o,
    output logic [7:0]  brp_o,
    output logic [3:0]  tseg1_o,
    output logic [2:0]  tseg2_o,
    output logic        tx_req_o,
    input  logic        tx_busy_i,
    input  logic        tx_done_i,
    input  logic        tx_nack_i,
    output logic [28:0] tx_id_o,
    output logic        tx_ide_o,
    output logic        tx_rtr_o,
    output logic [3:0]  tx_dlc_o,
    output logic [63:0] tx_data_o,
    input  logic        rx_valid_i,
    input  logic [28:0] rx_id_i,
    input  logic        rx_ide_i,
    input  logic        rx_rtr_i,
    input  logic [3:0]  rx_dlc_i,
    input  logic [63:0] rx_data_i,
    output logic        rx_ovf_o,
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

  assign enable_o      = ctrl_en;
  assign loopback_o    = ctrl_lb;
  assign listen_only_o = ctrl_lo;
  assign brp_o         = brp;
  assign tseg1_o       = tseg1;
  assign tseg2_o       = tseg2;
  assign tx_id_o       = txid;
  assign tx_ide_o      = txide;
  assign tx_rtr_o      = txrtr;
  assign tx_dlc_o      = txdlc;
  assign tx_data_o     = txdata;
  assign tx_req_o      = tx_armed && !tx_busy_i;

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

  wire rx_avail = !fifo_empty;
  assign irq_o  = |(irq_st & irq_en);

  wire wr_en     = req_i && we_i;
  wire wr_irq    = wr_en && (addr_i[7:2] == 6'h03);
  wire wr_txcmd  = wr_en && (addr_i[7:2] == 6'h08) && wdata_i[0];
  wire wr_rxpop  = wr_en && (addr_i[7:2] == 6'h0d) && wdata_i[0];

  // Domain 1: Configuration & filter registers
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_cfg
    if (!rst_ni) begin
      ctrl_en <= 1'b0; ctrl_lb <= 1'b0; ctrl_lo <= 1'b0;
      brp <= 8'd9; tseg1 <= 4'd5; tseg2 <= 3'd2;
      irq_en <= 4'd0;
      acr <= 30'd0; amr <= 30'd0;
    end else if (wr_en) begin
      case (addr_i[7:2])
        6'h00: begin ctrl_en <= wdata_i[0]; ctrl_lb <= wdata_i[1]; ctrl_lo <= wdata_i[2]; end
        6'h02: begin brp <= wdata_i[7:0]; tseg1 <= wdata_i[11:8]; tseg2 <= wdata_i[14:12]; end
        6'h03: irq_en <= wdata_i[19:16];
        6'h0e: acr <= wdata_i[29:0];
        6'h0f: amr <= wdata_i[29:0];
        default: ;
      endcase
    end
  end

  // Domain 2: TX frame payload registers
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_tx
    if (!rst_ni) begin
      txid <= 29'd0; txide <= 1'b0; txrtr <= 1'b0;
      txdlc <= 4'd0; txdata <= 64'd0;
    end else if (wr_en) begin
      case (addr_i[7:2])
        6'h04: txid <= wdata_i[28:0];
        6'h05: begin txide <= wdata_i[0]; txrtr <= wdata_i[1]; txdlc <= wdata_i[7:4]; end
        6'h06: txdata[63:32] <= wdata_i;
        6'h07: txdata[31:0]  <= wdata_i;
        default: ;
      endcase
    end
  end

  // Domain 3: TX arming & RX FIFO pop strobe
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ctrl
    if (!rst_ni) begin
      tx_armed <= 1'b0;
      fifo_pop <= 1'b0;
    end else begin
      fifo_pop <= wr_rxpop;
      if (wr_txcmd)                   tx_armed <= 1'b1;
      else if (tx_done_i || tx_nack_i) tx_armed <= 1'b0;
    end
  end

  // Domain 4: Interrupt status register
  wire [3:0] irq_set = {busoff_i, err_evt_i, tx_done_i, (rx_valid_i && filt_pass) || rx_avail};
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_irq
    if (!rst_ni)     irq_st <= 4'd0;
    else if (wr_irq) irq_st <= irq_st & ~wdata_i[3:0];
    else             irq_st <= irq_st | irq_set;
  end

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
