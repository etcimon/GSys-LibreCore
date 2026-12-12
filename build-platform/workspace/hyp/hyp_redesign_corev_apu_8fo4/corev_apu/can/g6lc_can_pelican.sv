// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// SJA1000 PeliCAN-compatible register core (hyp8 8-FO4 redesign: Rank-0).
// Replaces dynamic (K - addr_i)*8 part-selects with constant-index case maps,
// isolates 5 independent always_ff domains, and splits read muxes (H-PT1/H-RL3).

module g6lc_can_pelican (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        req_i,
    input  logic        we_i,
    input  logic [7:0]  addr_i,
    input  logic [7:0]  wdata_i,
    output logic [7:0]  rdata_o,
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
    input  logic        tx_arblost_i,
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
  assign brp_o         = {2'b0, btr0[5:0]};
  assign tseg1_o       = btr1[3:0];
  assign tseg2_o       = btr1[6:4];

  logic        tx_armed;
  logic [7:0]  tfi;
  logic [28:0] txid;
  logic [63:0] txdata;
  assign tx_ide_o  = tfi[7];
  assign tx_rtr_o  = tfi[6];
  assign tx_dlc_o  = tfi[3:0];
  assign tx_id_o   = txid;
  assign tx_data_o = txdata;
  assign tx_req_o  = tx_armed && !tx_busy_i;

  logic [CAN_FRAME_BITS-1:0] fifo_dout;
  logic fifo_empty, fifo_full, fifo_pop;
  logic [2:0] fifo_cnt;
  logic filt_pass;
  logic overrun;
  wire  fifo_push = rx_valid_i && filt_pass && !fifo_full;
  wire  ovf_evt   = rx_valid_i && filt_pass && fifo_full;

  g6lc_can_filter u_filt (
    .acr_i(acr[29:0]), .amr_i(~amr[29:0]),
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

  wire [28:0] h_id  = fifo_dout[98:70];
  wire        h_ide = fifo_dout[69];
  wire        h_rtr = fifo_dout[68];
  wire [3:0]  h_dlc = fifo_dout[67:64];
  wire [63:0] h_dat = fifo_dout[63:0];

  wire wr_en      = req_i && we_i;
  wire wr_low     = wr_en && (addr_i[7:5] == 3'd0);
  wire wr_win_rm  = wr_low && mod_rm  && addr_i[4]; // 16..31 in reset mode
  wire wr_win_run = wr_low && !mod_rm && addr_i[4]; // 16..31 in run mode
  wire wr_cmr     = wr_low && (addr_i[4:0] == 5'd1);
  wire rd_ir_clr  = req_i && !we_i && (addr_i == 8'd3);

  // Domain 1: Mode & timing configuration registers
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_cfg
    if (!rst_ni) begin
      mod_rm <= 1'b1; mod_lom <= 1'b0; mod_stm <= 1'b0;
      btr0 <= 8'h00; btr1 <= 8'h00;
      ier <= 8'h00; ewlr <= 8'd96;
    end else if (wr_low) begin
      case (addr_i[4:0])
        5'd0:  begin mod_rm <= wdata_i[0]; mod_lom <= wdata_i[1]; mod_stm <= wdata_i[2]; end
        5'd4:  ier <= wdata_i;
        5'd6:  if (mod_rm) btr0 <= wdata_i;
        5'd7:  if (mod_rm) btr1 <= wdata_i;
        5'd11: if (mod_rm) ewlr <= wdata_i;
        default: ;
      endcase
    end
  end

  // Domain 2: Acceptance code/mask window (constant byte indices)
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_acr_amr
    if (!rst_ni) begin
      acr <= 32'd0;
      amr <= 32'd0;
    end else if (wr_win_rm) begin
      case (addr_i[3:0])
        4'd0: acr[31:24] <= wdata_i;
        4'd1: acr[23:16] <= wdata_i;
        4'd2: acr[15:8]  <= wdata_i;
        4'd3: acr[7:0]   <= wdata_i;
        4'd4: amr[31:24] <= wdata_i;
        4'd5: amr[23:16] <= wdata_i;
        4'd6: amr[15:8]  <= wdata_i;
        4'd7: amr[7:0]   <= wdata_i;
        default: ;
      endcase
    end
  end

  // Domain 3: Transmit frame buffer (constant byte indices, std vs ext)
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_txbuf
    if (!rst_ni) begin
      tfi    <= 8'd0;
      txid   <= 29'd0;
      txdata <= 64'd0;
    end else if (wr_win_run) begin
      if (addr_i[3:0] == 4'd0) begin
        tfi <= wdata_i;
      end else if (!tfi[7]) begin
        case (addr_i[3:0])
          4'd1:  txid[10:3]    <= wdata_i;
          4'd2:  txid[2:0]     <= wdata_i[7:5];
          4'd3:  txdata[63:56] <= wdata_i;
          4'd4:  txdata[55:48] <= wdata_i;
          4'd5:  txdata[47:40] <= wdata_i;
          4'd6:  txdata[39:32] <= wdata_i;
          4'd7:  txdata[31:24] <= wdata_i;
          4'd8:  txdata[23:16] <= wdata_i;
          4'd9:  txdata[15:8]  <= wdata_i;
          4'd10: txdata[7:0]   <= wdata_i;
          default: ;
        endcase
      end else begin
        case (addr_i[3:0])
          4'd1:  txid[28:21]   <= wdata_i;
          4'd2:  txid[20:13]   <= wdata_i;
          4'd3:  txid[12:5]    <= wdata_i;
          4'd4:  txid[4:0]     <= wdata_i[7:3];
          4'd5:  txdata[63:56] <= wdata_i;
          4'd6:  txdata[55:48] <= wdata_i;
          4'd7:  txdata[47:40] <= wdata_i;
          4'd8:  txdata[39:32] <= wdata_i;
          4'd9:  txdata[31:24] <= wdata_i;
          4'd10: txdata[23:16] <= wdata_i;
          4'd11: txdata[15:8]  <= wdata_i;
          4'd12: txdata[7:0]   <= wdata_i;
          default: ;
        endcase
      end
    end
  end

  // Domain 4: TX arming, FIFO pop, overrun
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_tx_ctrl
    if (!rst_ni) begin
      tx_armed <= 1'b0;
      fifo_pop <= 1'b0;
      overrun  <= 1'b0;
    end else begin
      fifo_pop <= wr_cmr && wdata_i[2];

      if (wr_cmr && wdata_i[1])      tx_armed <= 1'b0;
      else if (wr_cmr && wdata_i[0]) tx_armed <= 1'b1;
      else if (busoff_i || tx_done_i) tx_armed <= 1'b0;

      if (wr_cmr && wdata_i[3]) overrun <= 1'b0;
      else if (ovf_evt)         overrun <= 1'b1;
    end
  end

  // Domain 5: Interrupt status register (parallel set mask + read-to-clear)
  wire [7:0] ir_set = {
    tx_nack_i && !tx_arblost_i,
    tx_nack_i &&  tx_arblost_i,
    passive_i,
    1'b0,
    ovf_evt,
    err_evt_i,
    tx_done_i,
    fifo_push
  };
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ir
    if (!rst_ni)        ir <= 8'h00;
    else if (rd_ir_clr) ir <= 8'h00;
    else                ir <= ir | ir_set;
  end

  // Parallel constant-index read sub-muxes (no dynamic part-selects)
  logic [7:0] rxwin_std, rxwin_ext, rxwin_rm;
  always_comb begin
    case (addr_i[3:0])
      4'd0:  rxwin_std = {h_ide, h_rtr, 2'b0, h_dlc};
      4'd1:  rxwin_std = h_id[10:3];
      4'd2:  rxwin_std = {h_id[2:0], 5'b0};
      4'd3:  rxwin_std = h_dat[63:56];
      4'd4:  rxwin_std = h_dat[55:48];
      4'd5:  rxwin_std = h_dat[47:40];
      4'd6:  rxwin_std = h_dat[39:32];
      4'd7:  rxwin_std = h_dat[31:24];
      4'd8:  rxwin_std = h_dat[23:16];
      4'd9:  rxwin_std = h_dat[15:8];
      4'd10: rxwin_std = h_dat[7:0];
      default: rxwin_std = 8'h00;
    endcase
  end
  always_comb begin
    case (addr_i[3:0])
      4'd0:  rxwin_ext = {h_ide, h_rtr, 2'b0, h_dlc};
      4'd1:  rxwin_ext = h_id[28:21];
      4'd2:  rxwin_ext = h_id[20:13];
      4'd3:  rxwin_ext = h_id[12:5];
      4'd4:  rxwin_ext = {h_id[4:0], 3'b0};
      4'd5:  rxwin_ext = h_dat[63:56];
      4'd6:  rxwin_ext = h_dat[55:48];
      4'd7:  rxwin_ext = h_dat[47:40];
      4'd8:  rxwin_ext = h_dat[39:32];
      4'd9:  rxwin_ext = h_dat[31:24];
      4'd10: rxwin_ext = h_dat[23:16];
      4'd11: rxwin_ext = h_dat[15:8];
      4'd12: rxwin_ext = h_dat[7:0];
      default: rxwin_ext = 8'h00;
    endcase
  end
  always_comb begin
    case (addr_i[3:0])
      4'd0: rxwin_rm = acr[31:24];
      4'd1: rxwin_rm = acr[23:16];
      4'd2: rxwin_rm = acr[15:8];
      4'd3: rxwin_rm = acr[7:0];
      4'd4: rxwin_rm = amr[31:24];
      4'd5: rxwin_rm = amr[23:16];
      4'd6: rxwin_rm = amr[15:8];
      4'd7: rxwin_rm = amr[7:0];
      default: rxwin_rm = 8'h00;
    endcase
  end

  wire in_win  = (addr_i[7:4] == 4'h1); // 16..31
  wire [7:0] win_rdata = mod_rm ? rxwin_rm : (h_ide ? rxwin_ext : rxwin_std);

  wire [7:0] sr_peli = {busoff_i, errsig_i, tx_busy_i, rx_inframe_i,
                        ~tx_armed & ~tx_busy_i, ~(tx_armed | tx_busy_i),
                        overrun, ~fifo_empty};

  logic [7:0] reg_rdata;
  always_comb begin
    case (addr_i[3:0])
      4'd0:  reg_rdata = {5'b0, mod_stm, mod_lom, mod_rm};
      4'd2:  reg_rdata = sr_peli;
      4'd3:  reg_rdata = ir;
      4'd4:  reg_rdata = ier;
      4'd6:  reg_rdata = btr0;
      4'd7:  reg_rdata = btr1;
      4'd11: reg_rdata = ewlr;
      4'd12: reg_rdata = rec_i;
      4'd13: reg_rdata = tec_i;
      4'd14: reg_rdata = {5'b0, fifo_cnt};
      default: reg_rdata = 8'h00;
    endcase
  end

  wire is_reg_lo = (addr_i[7:4] == 4'h0);
  wire is_cdr    = (addr_i == 8'd31);
  assign rdata_o = is_cdr    ? 8'h80 :
                   is_reg_lo ? reg_rdata :
                   in_win    ? win_rdata : 8'h00;

  assign irq_o = |(ir & ier);

endmodule
