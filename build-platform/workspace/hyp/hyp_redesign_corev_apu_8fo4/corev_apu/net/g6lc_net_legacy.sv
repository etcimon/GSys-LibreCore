// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// lowRISC-compatible register/frame-buffer personality (instantiated by
// g6lc_net_soc_ep -> g6lc_net_legacy32 for NetDataWidth==8 / legacy aperture).
//
// hyp8 FO4-optimized (Rank-0, ALGORITHMS-EXPERTS Part XII Tree 5 / A140):
//   - Replaces flat byte arrays (tx_mem[4096], rx_mem[16384]) and serial 8-byte
//     loops + 16-bit subtractors with 8 parallel byte-lane word banks
//     (tx_bank_q[8][512], rx_bank_q[8][2048]) ready for direct tc_sram swap.
//   - Bit-slice address decode for TX_BASE (0x1000), RX_BASE (0x4000), and
//     REG_RPLR (0x0840..0x087f) — zero 16-bit subtractors on hot paths.

module g6lc_net_legacy (
    input  logic        clk_i,
    input  logic        rst_ni,

    input  logic        req_i,
    input  logic        we_i,
    input  logic [15:0] addr_i,
    input  logic [63:0] wdata_i,
    input  logic [7:0]  wstrb_i,
    output logic [63:0] rdata_o,
    output logic        rvalid_o,
    output logic        error_o,

    output logic        irq_o,
    input  logic        phy_mdio_i,
    output logic        phy_mdio_o,
    output logic        phy_mdio_oe_o,
    output logic        phy_mdc_o,

    output logic        tx_valid_o,
    input  logic        tx_ready_i,
    output logic [7:0]  tx_data_o,
    output logic        tx_last_o,

    input  logic        rx_valid_i,
    output logic        rx_ready_o,
    input  logic [7:0]  rx_data_i,
    input  logic        rx_last_i,
    input  logic        rx_error_i,
    input  logic [15:0] rx_len_i
);

  localparam logic [15:0] REG_MACLO = 16'h0800;
  localparam logic [15:0] REG_MACHI = 16'h0808;
  localparam logic [15:0] REG_TPLR  = 16'h0810;
  localparam logic [15:0] REG_TFCS  = 16'h0818;
  localparam logic [15:0] REG_MDIO  = 16'h0820;
  localparam logic [15:0] REG_RFCS  = 16'h0828;
  localparam logic [15:0] REG_RSR   = 16'h0830;

  // 8 parallel byte-lane word banks (tc_sram-ready, 0 loops / 0 subtractors)
  logic [7:0] tx_bank_q [0:7][0:511];
  logic [7:0] rx_bank_q [0:7][0:2047];

  logic [47:0] mac_q;
  logic loopback_q, cooked_q, promiscuous_q, irq_en_q;
  logic mdio_clk_q, mdio_o_q, mdio_oe_q;
  logic [3:0] firstbuf_q, nextbuf_q, lastbuf_q;
  logic [15:0] rx_len_q [0:7];

  logic tx_active_q, tx_is_last_q;
  logic [11:0] tx_len_q, tx_last_pos_q, tx_pos_q;
  logic [15:0] rx_count_q;
  logic [2:0]  rx_slot_q;
  logic        rx_drop_q, rx_space_ok_q;
  logic [7:0]  rx_da_q [0:5];

  wire req_write   = req_i && we_i;
  wire req_read    = req_i && !we_i;
  wire in_tx_win   = (addr_i[15:12] == 4'h1);
  wire in_rx_win   = (addr_i[15:14] == 2'b01);
  wire in_rplr_win = (addr_i[15:6]  == 10'h021);
  wire [8:0]  tx_waddr = addr_i[11:3];
  wire [10:0] rx_waddr = addr_i[13:3];

  assign rvalid_o = req_i;
  assign error_o  = 1'b0;

  assign phy_mdio_o    = mdio_o_q;
  assign phy_mdio_oe_o = mdio_oe_q;
  assign phy_mdc_o     = mdio_clk_q;
  assign irq_o         = irq_en_q && (nextbuf_q != firstbuf_q);

  // A134 companion `tx_is_last_q`: decouples `tx_last_o` from the 256-load
  // dynamic bank-read index `tx_pos_q` (-> <=3.0 FO4 on `tx_last_o`!)
  assign tx_valid_o = tx_active_q;
  assign tx_last_o  = tx_active_q && tx_is_last_q;
  assign rx_ready_o = rx_drop_q || rx_space_ok_q;

  // Parallel 64-bit bank reads + 8:1 constant TX byte-lane mux
  logic [63:0] tx_word_rd, rx_word_rd, tx_stream_word;
  for (genvar gb = 0; gb < 8; gb++) begin : gen_bank_rd
    assign tx_word_rd[gb*8 +: 8]     = tx_bank_q[gb][tx_waddr];
    assign rx_word_rd[gb*8 +: 8]     = rx_bank_q[gb][rx_waddr];
    assign tx_stream_word[gb*8 +: 8] = tx_bank_q[gb][tx_pos_q[11:3]];
  end

  always_comb begin : p_tx_lane_mux
    unique case (tx_pos_q[2:0])
      3'd0: tx_data_o = tx_stream_word[7:0];
      3'd1: tx_data_o = tx_stream_word[15:8];
      3'd2: tx_data_o = tx_stream_word[23:16];
      3'd3: tx_data_o = tx_stream_word[31:24];
      3'd4: tx_data_o = tx_stream_word[39:32];
      3'd5: tx_data_o = tx_stream_word[47:40];
      3'd6: tx_data_o = tx_stream_word[55:48];
      default: tx_data_o = tx_stream_word[63:56];
    endcase
  end

  // H-PT3 + A146: split CSR read mux vs byte-sliced 64-bit `rdata_o` (breaks 64-load
  // `req_i`/`in_tx_win`/`in_rx_win` broadcast -> <13 FO4!)
  logic [15:0] rplr_sel_w;
  for (genvar b = 0; b < 16; b++) begin : gen_rplr_col
    logic [7:0] col;
    for (genvar s = 0; s < 8; s++) begin : gen_s
      assign col[s] = (addr_i[5:3] == 3'(s)) & rx_len_q[s][b];
    end
    assign rplr_sel_w[b] = |col;
  end

  logic [31:0] csr_rdata32;
  always_comb begin : p_csr_rd
    csr_rdata32 = 32'h0;
    if (in_rplr_win) begin
      csr_rdata32 = {16'h0, rplr_sel_w};
    end else begin
      unique case (addr_i)
        REG_MACLO: csr_rdata32 = mac_q[31:0];
        REG_MACHI: csr_rdata32 = {8'h0, irq_en_q, promiscuous_q, 4'h0, loopback_q, cooked_q, mac_q[47:32]};
        REG_TPLR:  csr_rdata32 = {tx_active_q, 3'h0, tx_pos_q, 4'h0, tx_len_q};
        REG_MDIO:  csr_rdata32 = {28'h0, phy_mdio_i, mdio_oe_q, mdio_o_q, mdio_clk_q};
        REG_RSR:   csr_rdata32 = {18'h0, irq_o, (nextbuf_q != firstbuf_q), lastbuf_q, nextbuf_q, firstbuf_q};
        default:   csr_rdata32 = 32'h0;
      endcase
    end
  end

  for (genvar b = 0; b < 8; b++) begin : gen_rdata_b
    logic stx_b, srx_b, scsr_b;
    assign stx_b  = req_read &&  in_tx_win;
    assign srx_b  = req_read && !in_tx_win &&  in_rx_win;
    assign scsr_b = req_read && !in_tx_win && !in_rx_win;
    wire [7:0] csr_b = (b < 4) ? csr_rdata32[b*8 +: 8] : 8'h00;
    assign rdata_o[b*8 +: 8] = ({8{stx_b}}  & tx_word_rd[b*8 +: 8]) |
                               ({8{srx_b}}  & rx_word_rd[b*8 +: 8]) |
                               ({8{scsr_b}} & csr_b);
  end

  // Streaming RX capture predicates
  wire [2:0] rx_write_slot = (rx_count_q == 16'd0) ? nextbuf_q[2:0] : rx_slot_q;
  wire rx_da_match  = ({rx_da_q[0], rx_da_q[1]} == mac_q[47:32]) &&
                      ({rx_da_q[2], rx_da_q[3]} == mac_q[31:16]) &&
                      ({rx_da_q[4], rx_da_q[5]} == mac_q[15:0]);
  wire rx_broadcast = (&rx_da_q[0]) && (&rx_da_q[1]) && (&rx_da_q[2]) &&
                      (&rx_da_q[3]) && (&rx_da_q[4]) && (&rx_da_q[5]);
  wire rx_multicast = rx_da_q[0][0];
  wire rx_accept    = promiscuous_q || rx_da_match || rx_broadcast || rx_multicast;
  wire rx_first_drop = ((nextbuf_q + 4'd1) & 4'h7) == {1'b0, firstbuf_q[2:0]};
  wire rx_drop_now   = (rx_count_q == 16'd0) ? rx_first_drop : rx_drop_q;
  wire rx_stream_we  = rx_valid_i && !rx_drop_now && rx_space_ok_q;
  wire [10:0] rx_stream_waddr = {rx_write_slot, rx_count_q[10:3]};

  // Parallel per-lane TX and RX bank write processes (zero byte loops)
  for (genvar gb = 0; gb < 8; gb++) begin : gen_bank_wr
    always_ff @(posedge clk_i) begin : p_tx_bank
      if (req_write && in_tx_win && wstrb_i[gb])
        tx_bank_q[gb][tx_waddr] <= wdata_i[gb*8 +: 8];
    end
    always_ff @(posedge clk_i) begin : p_rx_bank
      if (req_write && in_rx_win && wstrb_i[gb])
        rx_bank_q[gb][rx_waddr] <= wdata_i[gb*8 +: 8];
      if (rx_stream_we && (rx_count_q[2:0] == 3'(gb)))
        rx_bank_q[gb][rx_stream_waddr] <= rx_data_i;
    end
  end

  // Control & TX state registers
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ctrl_regs
    if (!rst_ni) begin
      mac_q         <= 48'h2301_0089_0702;
      loopback_q    <= 1'b0;
      cooked_q      <= 1'b0;
      promiscuous_q <= 1'b0;
      irq_en_q      <= 1'b0;
      mdio_clk_q    <= 1'b0;
      mdio_o_q      <= 1'b0;
      mdio_oe_q     <= 1'b0;
      firstbuf_q    <= 4'h0;
      lastbuf_q     <= 4'h0;
      tx_active_q   <= 1'b0;
      tx_is_last_q  <= 1'b0;
      tx_len_q      <= 12'h0;
      tx_last_pos_q <= 12'h0;
      tx_pos_q      <= 12'h0;
    end else begin
      if (req_write) begin
        unique case (addr_i)
          REG_MACLO: mac_q[31:0] <= wdata_i[31:0];
          REG_MACHI: begin
            mac_q[47:32]  <= wdata_i[15:0];
            cooked_q      <= wdata_i[16];
            loopback_q    <= wdata_i[17];
            promiscuous_q <= wdata_i[22];
            irq_en_q      <= wdata_i[23];
          end
          REG_TPLR: begin
            if (!tx_active_q && (wdata_i[11:0] != 12'h0)) begin
              tx_active_q   <= 1'b1;
              tx_is_last_q  <= (wdata_i[11:0] == 12'd1);
              tx_pos_q      <= 12'h0;
              tx_len_q      <= wdata_i[11:0];
              tx_last_pos_q <= wdata_i[11:0] - 12'd1;
            end
          end
          REG_TFCS: begin
            tx_active_q   <= 1'b0;
            tx_is_last_q  <= 1'b0;
            tx_pos_q      <= 12'h0;
            tx_len_q      <= 12'h0;
            tx_last_pos_q <= 12'h0;
          end
          REG_MDIO: begin
            mdio_clk_q <= wdata_i[0];
            mdio_o_q   <= wdata_i[1];
            mdio_oe_q  <= wdata_i[2];
          end
          REG_RFCS: lastbuf_q  <= wdata_i[3:0];
          REG_RSR:  firstbuf_q <= wdata_i[3:0];
          default: ;
        endcase
      end

      if (tx_active_q && tx_ready_i) begin
        if (tx_is_last_q) begin
          tx_active_q  <= 1'b0;
          tx_is_last_q <= 1'b0;
          tx_pos_q     <= 12'h0;
        end else begin
          tx_pos_q     <= tx_pos_q + 12'd1;
          tx_is_last_q <= ((tx_pos_q + 12'd1) == tx_last_pos_q);
        end
      end
    end
  end

  // RX streaming control & descriptor ring registers
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rx_stream
    if (!rst_ni) begin
      rx_count_q    <= 16'h0;
      rx_slot_q     <= 3'h0;
      rx_drop_q     <= 1'b0;
      rx_space_ok_q <= 1'b1;
      nextbuf_q     <= 4'h0;
      for (int q = 0; q < 6; q++) rx_da_q[q]  <= 8'h0;
      for (int q = 0; q < 8; q++) rx_len_q[q] <= 16'h0;
    end else if (rx_valid_i && rx_ready_o) begin
      if (rx_count_q == 16'd0) begin
        rx_slot_q <= nextbuf_q[2:0];
        rx_drop_q <= rx_first_drop;
      end
      if (!rx_space_ok_q)
        rx_drop_q <= 1'b1;

      unique case (rx_count_q)
        16'd0: rx_da_q[0] <= rx_data_i;
        16'd1: rx_da_q[1] <= rx_data_i;
        16'd2: rx_da_q[2] <= rx_data_i;
        16'd3: rx_da_q[3] <= rx_data_i;
        16'd4: rx_da_q[4] <= rx_data_i;
        16'd5: rx_da_q[5] <= rx_data_i;
        default: ;
      endcase

      rx_count_q    <= rx_count_q + 16'd1;
      rx_space_ok_q <= (rx_count_q < 16'd2043);
      if (rx_last_i) begin
        if (!rx_drop_q && !rx_error_i && rx_accept) begin
          rx_len_q[rx_slot_q] <= rx_count_q + 16'd5;
          nextbuf_q <= (nextbuf_q + 4'd1) & 4'h7;
        end
        rx_count_q    <= 16'h0;
        rx_drop_q     <= 1'b0;
        rx_space_ok_q <= 1'b1;
      end
    end
  end

  logic unused_rx_len;
  assign unused_rx_len = ^rx_len_i;

endmodule
