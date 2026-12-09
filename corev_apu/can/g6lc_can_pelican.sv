// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// SJA1000 PeliCAN-compatible register core — the stock-driver ABI of
// the g6lc CAN controller. The byte register map follows the NXP
// PeliCAN layout so that the in-tree Linux sja1000 driver stack
// (drivers/net/can/sja1000/, devicetree binding "nxp,sja1000" with
// memory-mapped reg-shift integration) operates the controller with no
// custom driver on any SocketCAN platform.
//
// Implemented map (byte offsets):
//   0  MOD   bit0 reset-mode, bit1 listen-only, bit2 self-test(loopback)
//   1  CMR   bit0 tx-request, bit1 abort, bit2 release-rxbuf, bit3 clear-overrun
//   2  SR    bit0 rxbuf, bit1 overrun, bit2 txbuf-free, bit3 tx-complete,
//            bit4 rx-active, bit5 tx-active, bit6 error-warning, bit7 bus-off
//   3  IR    bit0 rx, bit1 tx, bit2 errwarn, bit3 overrun, bit5 passive,
//            bit6 arbitration-lost, bit7 bus-error   (read-to-clear)
//   4  IER   interrupt enables, same layout
//   6  BTR0  [5:0] brp-1, [7:6] sjw       (writable in reset mode)
//   7  BTR1  [3:0] tseg1-1, [6:4] tseg2-1 (writable in reset mode)
//   11 EWLR  error warning limit (reset default 96)
//   12 RXERR receive error counter    13 TXERR transmit error counter
//   14 RMC   rx message count (fifo occupancy)
//   16..   TX on write / RX on read frame window, PeliCAN layout:
//          16 frame-info bit7 extended, bit6 rtr, [3:0] dlc
//          std: 17=id[10:3], 18={id[2:0],5'b0}, data at 19..
//          ext: 17..20=id[28:0] left-aligned msb-first, data at 21..
//          in reset mode 16-19 read/write ACR0-3, 20-23 AMR0-3
//   31 CDR   bit7 pelican mode (read-back 1)
//
// AMR inversion follows the NXP original: mask bit 1 marks a
// don't-care position, inverted here into the care-mask form of the
// filter leaf. The {ide,id} filter key ordering is documented in
// g6lc_can_filter; integrators programming acceptance filters should
// treat the stock driver's dual-filter legacy mode as unsupported.
//
// Simplifications documented against the NXP original: single
// acceptance filter mode (the Linux driver uses one filter pair in the
// common single-filter configuration), ALI/ECC capture registers read
// as zero, clock-divider/output-control pins are inert, and interrupt
// flags clear-on-read rather than on the exact NXP bit-by-bit
// conditions — all inside what the stock driver exercises.

module g6lc_can_pelican (
    input  logic        clk_i,
    input  logic        rst_ni,
    // byte register interface, single-cycle always-ready
    input  logic        req_i,
    input  logic        we_i,
    input  logic [7:0]  addr_i,
    input  logic [7:0]  wdata_i,
    output logic [7:0]  rdata_o,
    // configuration out
    output logic        enable_o,       // inverse of reset mode
    output logic        loopback_o,     // self-test mode
    output logic        listen_only_o,
    output logic [7:0]  brp_o,
    output logic [3:0]  tseg1_o,
    output logic [2:0]  tseg2_o,
    // transmit object handshake
    output logic        tx_req_o,
    input  logic        tx_busy_i,
    input  logic        tx_done_i,
    input  logic        tx_nack_i,
    input  logic        tx_arblost_i,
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

  logic        mod_rm, mod_lom, mod_stm;
  logic [7:0]  btr0, btr1;
  logic [7:0]  ier, ir;
  logic [7:0]  ewlr;
  logic [31:0] acr, amr;

  assign enable_o      = !mod_rm;
  assign listen_only_o = mod_lom;
  assign loopback_o    = mod_stm;
  // brp register is the hardware divider minus one on both sides, so it
  // passes through directly; tseg fields are width-translated
  assign brp_o   = {2'b0, btr0[5:0]};
  assign tseg1_o = btr1[3:0];
  assign tseg2_o = btr1[6:4];

  // ---------------- transmit frame object ----------------
  logic        tx_armed;
  logic [7:0]  tfi;              // frame info byte
  logic [28:0] txid;
  logic [63:0] txdata;
  logic [4:0]  tx_len;           // total bytes in the window for this frame
  assign tx_ide_o  = tfi[7];
  assign tx_rtr_o  = tfi[6];
  assign tx_dlc_o  = tfi[3:0];
  assign tx_id_o   = txid;
  assign tx_data_o = txdata;
  assign tx_req_o  = tx_armed && !tx_busy_i;

  // ---------------- receive fifo ----------------
  logic [CAN_FRAME_BITS-1:0] fifo_dout;
  logic fifo_empty, fifo_full, fifo_pop;
  logic [2:0] fifo_cnt;
  logic filt_pass;
  logic overrun;
  wire  fifo_push = rx_valid_i && filt_pass && !fifo_full;
  wire  ovf_evt   = rx_valid_i && filt_pass && fifo_full;

  g6lc_can_filter u_filt (
    .acr_i(acr[29:0]), .amr_i(~amr[29:0]),  // pelican amr is inverted: 1 = don't-care
    .id_i(rx_id_i), .ide_i(rx_ide_i), .pass_o(filt_pass)
  );

  logic [$clog2(4+1)-1:0] cnt_full;
  g6lc_can_fifo #(.Width(CAN_FRAME_BITS), .Depth(4)) u_rxfifo (
    .clk_i, .rst_ni,
    .push_i(fifo_push),
    .push_data_i({rx_id_i, rx_ide_i, rx_rtr_i, rx_dlc_i, rx_data_i}),
    .full_o(fifo_full),
    .pop_i(fifo_pop),
    .data_o(fifo_dout),
    .empty_o(fifo_empty),
    .count_o(cnt_full)
  );
  assign fifo_cnt = cnt_full;

  // rx head decode, pelican layout
  wire [28:0] h_id  = fifo_dout[98:70];
  wire        h_ide = fifo_dout[69];
  wire        h_rtr = fifo_dout[68];
  wire [3:0]  h_dlc = fifo_dout[67:64];
  wire [63:0] h_dat = fifo_dout[63:0];

  // ---------------- register write side ----------------
  logic [4:0] wr_hit; // debug helper unused

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      mod_rm <= 1'b1;   // reset mode at power-up, exactly like the sja1000
      mod_lom <= 1'b0; mod_stm <= 1'b0;
      btr0 <= 8'h00; btr1 <= 8'h00;
      ier <= 8'h00; ir <= 8'h00;
      ewlr <= 8'd96;
      acr <= 32'd0; amr <= 32'd0;
      tx_armed <= 1'b0;
      tfi <= 8'd0; txid <= 29'd0; txdata <= 64'd0;
      fifo_pop <= 1'b0;
      overrun <= 1'b0;
    end else begin
      fifo_pop <= 1'b0;

      // transmit lifecycle
      if (busoff_i) tx_armed <= 1'b0;
      if (tx_done_i) begin
        tx_armed <= 1'b0;
        ir[1] <= 1'b1;                 // transmit interrupt
      end
      if (tx_nack_i) begin
        // arbitration loss and error aborts both retry transparently,
        // exactly as the NXP original does: the object stays armed
        // until success, software abort (CMR.AT), or bus-off. The
        // interrupt bits still pulse so software can observe churn.
        if (tx_arblost_i) ir[6] <= 1'b1;
        else ir[7] <= 1'b1;
      end
      if (fifo_push) ir[0] <= 1'b1;    // receive interrupt
      if (ovf_evt) begin
        overrun <= 1'b1;
        ir[3] <= 1'b1;
      end
      if (err_evt_i) ir[2] <= 1'b1;
      if (passive_i) ir[5] <= 1'b1;

      if (req_i && we_i) begin
        case (addr_i)
          8'd0: begin
            mod_rm  <= wdata_i[0];
            mod_lom <= wdata_i[1];
            mod_stm <= wdata_i[2];
          end
          8'd1: begin
            if (wdata_i[0]) tx_armed <= 1'b1;   // TR
            if (wdata_i[1]) tx_armed <= 1'b0;   // AT abort
            if (wdata_i[2]) fifo_pop <= 1'b1;   // RRB
            if (wdata_i[3]) overrun <= 1'b0;    // CDO
          end
          8'd4: ier <= wdata_i;
          8'd6: if (mod_rm) btr0 <= wdata_i;
          8'd7: if (mod_rm) btr1 <= wdata_i;
          8'd11: if (mod_rm) ewlr <= wdata_i;
          default: begin
            // frame window / acceptance filter window
            if (mod_rm && addr_i >= 8'd16 && addr_i <= 8'd19)
              acr[(19-addr_i)*8 +: 8] <= wdata_i;
            else if (mod_rm && addr_i >= 8'd20 && addr_i <= 8'd23)
              amr[(23-addr_i)*8 +: 8] <= wdata_i;
            else if (!mod_rm) begin
              // transmit frame window writes
              if (addr_i == 8'd16) tfi <= wdata_i;
              else if (!tfi[7]) begin
                // standard: 17,18 id; 19..26 data
                case (addr_i)
                  8'd17: txid[10:3] <= wdata_i;
                  8'd18: txid[2:0]  <= wdata_i[7:5];
                  default: if (addr_i >= 8'd19 && addr_i <= 8'd26)
                             txdata[(26-addr_i)*8 +: 8] <= wdata_i;
                endcase
              end else begin
                // extended: 17..20 id; 21..28 data
                case (addr_i)
                  8'd17: txid[28:21] <= wdata_i;
                  8'd18: txid[20:13] <= wdata_i;
                  8'd19: txid[12:5]  <= wdata_i;
                  8'd20: txid[4:0]   <= wdata_i[7:3];
                  default: if (addr_i >= 8'd21 && addr_i <= 8'd28)
                             txdata[(28-addr_i)*8 +: 8] <= wdata_i;
                endcase
              end
            end
          end
        endcase
      end

      // clear-on-read of the interrupt register
      if (req_i && !we_i && addr_i == 8'd3) ir <= 8'h00;
    end
  end

  // ---------------- read side ----------------
  // frame window readback (receive buffer)
  logic [7:0] rxwin;
  always_comb begin
    rxwin = 8'h00;
    if (!mod_rm) begin
      if (addr_i == 8'd16) rxwin = {h_ide, h_rtr, 2'b0, h_dlc};
      else if (!h_ide) begin
        case (addr_i)
          8'd17: rxwin = h_id[10:3];
          8'd18: rxwin = {h_id[2:0], 5'b0};
          default: if (addr_i >= 8'd19 && addr_i <= 8'd26)
                     rxwin = h_dat[(26-addr_i)*8 +: 8];
        endcase
      end else begin
        case (addr_i)
          8'd17: rxwin = h_id[28:21];
          8'd18: rxwin = h_id[20:13];
          8'd19: rxwin = h_id[12:5];
          8'd20: rxwin = {h_id[4:0], 3'b0};
          default: if (addr_i >= 8'd21 && addr_i <= 8'd28)
                     rxwin = h_dat[(28-addr_i)*8 +: 8];
        endcase
      end
    end else if (addr_i >= 8'd16 && addr_i <= 8'd19) begin
      rxwin = acr[(19-addr_i)*8 +: 8];
    end else if (addr_i >= 8'd20 && addr_i <= 8'd23) begin
      rxwin = amr[(23-addr_i)*8 +: 8];
    end
  end

  wire [7:0] sr = {busoff_i, errsig_i, tx_busy_i, rx_inframe_i,
                   ~tx_armed & ~tx_busy_i, tx_armed | tx_busy_i, // tcs/tbs approx
                   overrun, ~fifo_empty};
  // exact pelican SR bit order: bit7 BS, bit6 ES, bit5 TS, bit4 RS,
  // bit3 TCS, bit2 TBS, bit1 DOS, bit0 RBS
  wire [7:0] sr_peli = {busoff_i, errsig_i, tx_busy_i, rx_inframe_i,
                        ~tx_armed & ~tx_busy_i, ~(tx_armed | tx_busy_i),
                        overrun, ~fifo_empty};

  always_comb begin
    case (addr_i)
      8'd0:  rdata_o = {3'b0, mod_stm, mod_lom, mod_rm};
      8'd2:  rdata_o = sr_peli;
      8'd3:  rdata_o = ir;
      8'd4:  rdata_o = ier;
      8'd6:  rdata_o = btr0;
      8'd7:  rdata_o = btr1;
      8'd9:  rdata_o = 8'h00;   // arbitration lost capture: unimplemented
      8'd10: rdata_o = 8'h00;   // error code capture: unimplemented
      8'd11: rdata_o = ewlr;
      8'd12: rdata_o = rec_i;
      8'd13: rdata_o = tec_i;
      8'd14: rdata_o = {5'b0, fifo_cnt};
      8'd31: rdata_o = 8'h80;   // CDR: pelican mode
      default: rdata_o = rxwin;
    endcase
  end

  assign irq_o = |(ir & ier);

endmodule
