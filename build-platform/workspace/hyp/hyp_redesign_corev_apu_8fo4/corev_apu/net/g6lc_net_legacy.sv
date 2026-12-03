// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// lowRISC-compatible register/frame-buffer personality. This is a clean-room
// compatibility implementation of the legacy software-visible contract. The
// TX/RX byte streams connect to the first-party MAC layer; DMA virtio queues
// are intentionally independent. The behavioral memories are a leaf-level
// correctness model and are the documented replacement point for SRAM macro
// wrappers when the performance integration is finalized.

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
  localparam logic [15:0] REG_RPLR  = 16'h0840;
  localparam logic [15:0] TX_BASE   = 16'h1000;
  localparam logic [15:0] RX_BASE   = 16'h4000;

  logic [7:0] tx_mem [0:4095];
  logic [7:0] rx_mem [0:16383];

  logic [47:0] mac_q;
  logic loopback_q, cooked_q, promiscuous_q, irq_en_q;
  logic mdio_clk_q, mdio_o_q, mdio_oe_q;
  logic [3:0] firstbuf_q, nextbuf_q, lastbuf_q;
  logic [15:0] rx_len_q [0:7];

  logic tx_active_q;
  logic [11:0] tx_len_q, tx_pos_q;
  logic [15:0] rx_count_q;
  logic [2:0] rx_slot_q;
  logic rx_drop_q;
  logic [7:0] rx_da_q [0:5];

  logic req_write, req_read;
  logic [63:0] read_data;
  integer bi;

  assign req_write = req_i && we_i;
  assign req_read  = req_i && !we_i;
  assign rvalid_o  = req_i;
  assign error_o   = 1'b0;
  assign rdata_o   = rvalid_o ? read_data : 64'h0;

  assign phy_mdio_o    = mdio_o_q;
  assign phy_mdio_oe_o = mdio_oe_q;
  assign phy_mdc_o     = mdio_clk_q;

  assign irq_o = irq_en_q && (nextbuf_q != firstbuf_q);

  assign tx_valid_o = tx_active_q;
  assign tx_data_o  = tx_mem[tx_pos_q];
  assign tx_last_o  = tx_active_q && (tx_pos_q == tx_len_q - 12'd1);

  assign rx_ready_o = rx_drop_q || (rx_count_q < 16'd2044);

  function automatic logic [63:0] mem_read64_tx(input logic [15:0] byte_addr);
    logic [63:0] value;
    integer b;
    begin
      for (b = 0; b < 8; b++) value[b*8 +: 8] = tx_mem[12'(byte_addr + 16'(b))];
      return value;
    end
  endfunction

  function automatic logic [63:0] mem_read64_rx(input logic [15:0] byte_addr);
    logic [63:0] value;
    integer b;
    begin
      for (b = 0; b < 8; b++) value[b*8 +: 8] = rx_mem[14'(byte_addr + 16'(b))];
      return value;
    end
  endfunction

  always_comb begin
    read_data = 64'h0;
    if (req_read) begin
      if (addr_i == REG_MACLO) read_data = {32'h0, mac_q[31:0]};
      else if (addr_i == REG_MACHI)
        read_data = {32'h0, 8'h0, irq_en_q, promiscuous_q, 4'h0, loopback_q, cooked_q, mac_q[47:32]};
      else if (addr_i == REG_TPLR)
        read_data = {32'h0, tx_active_q, 3'h0, tx_pos_q, 4'h0, tx_len_q};
      else if (addr_i == REG_MDIO)
        read_data = {60'h0, phy_mdio_i, mdio_oe_q, mdio_o_q, mdio_clk_q};
      else if (addr_i == REG_RSR)
        read_data = {50'h0, irq_o, (nextbuf_q != firstbuf_q), lastbuf_q, nextbuf_q, firstbuf_q};
      else if (addr_i >= REG_RPLR && addr_i < REG_RPLR + 16'h40)
        read_data = {48'h0, rx_len_q[3'((addr_i - REG_RPLR) >> 3)]};
      else if (addr_i >= TX_BASE && addr_i < TX_BASE + 16'h1000)
        read_data = mem_read64_tx(addr_i - TX_BASE);
      else if (addr_i >= RX_BASE && addr_i < RX_BASE + 16'h4000)
        read_data = mem_read64_rx(addr_i - RX_BASE);
    end
  end

  // CPU register and packet-memory writes.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      mac_q <= 48'h2301_0089_0702;
      loopback_q <= 1'b0;
      cooked_q <= 1'b0;
      promiscuous_q <= 1'b0;
      irq_en_q <= 1'b0;
      mdio_clk_q <= 1'b0;
      mdio_o_q <= 1'b0;
      mdio_oe_q <= 1'b0;
      firstbuf_q <= 4'h0;
      nextbuf_q <= 4'h0;
      lastbuf_q <= 4'h0;
      tx_active_q <= 1'b0;
      tx_len_q <= 12'h0;
      tx_pos_q <= 12'h0;
      for (int q = 0; q < 8; q++) rx_len_q[q] <= 16'h0;
    end else begin
      if (req_write) begin
        if (addr_i == REG_MACLO) mac_q[31:0] <= wdata_i[31:0];
        else if (addr_i == REG_MACHI) begin
          mac_q[47:32] <= wdata_i[15:0];
          cooked_q <= wdata_i[16];
          loopback_q <= wdata_i[17];
          promiscuous_q <= wdata_i[22];
          irq_en_q <= wdata_i[23];
        end else if (addr_i == REG_TPLR) begin
          if (!tx_active_q && wdata_i[11:0] != 0) begin
            tx_active_q <= 1'b1;
            tx_pos_q <= 12'h0;
            tx_len_q <= wdata_i[11:0];
          end
        end else if (addr_i == REG_TFCS) begin
          tx_active_q <= 1'b0;
          tx_pos_q <= 12'h0;
          tx_len_q <= 12'h0;
        end else if (addr_i == REG_MDIO) begin
          mdio_clk_q <= wdata_i[0];
          mdio_o_q <= wdata_i[1];
          mdio_oe_q <= wdata_i[2];
        end else if (addr_i == REG_RFCS) begin
          lastbuf_q <= wdata_i[3:0];
        end else if (addr_i == REG_RSR) begin
          firstbuf_q <= wdata_i[3:0];
        end

        if (addr_i >= TX_BASE && addr_i < TX_BASE + 16'h1000) begin
          for (bi = 0; bi < 8; bi++) begin
            if (wstrb_i[bi]) tx_mem[12'((addr_i - TX_BASE) + 16'(bi))] <= wdata_i[bi*8 +: 8];
          end
        end else if (addr_i >= RX_BASE && addr_i < RX_BASE + 16'h4000) begin
          for (bi = 0; bi < 8; bi++) begin
            if (wstrb_i[bi]) rx_mem[14'((addr_i - RX_BASE) + 16'(bi))] <= wdata_i[bi*8 +: 8];
          end
        end
      end

      if (tx_active_q && tx_ready_i) begin
        if (tx_last_o) begin
          tx_active_q <= 1'b0;
          tx_pos_q <= 12'h0;
        end else begin
          tx_pos_q <= tx_pos_q + 12'd1;
        end
      end
    end
  end

  // Streaming RX capture into the currently selected legacy ring slot.
  logic rx_da_match, rx_broadcast, rx_multicast, rx_accept;
  logic rx_first_drop, rx_drop_now;
  logic [2:0] first_slot, next_slot, rx_write_slot;
  assign first_slot = firstbuf_q[2:0];
  assign next_slot  = nextbuf_q[2:0];
  assign rx_write_slot = (rx_count_q == 16'd0) ? nextbuf_q[2:0] : rx_slot_q;
  assign rx_da_match = {rx_da_q[0],rx_da_q[1],rx_da_q[2],rx_da_q[3],rx_da_q[4],rx_da_q[5]} == mac_q;
  assign rx_broadcast = &{rx_da_q[0],rx_da_q[1],rx_da_q[2],rx_da_q[3],rx_da_q[4],rx_da_q[5]};
  assign rx_multicast = rx_da_q[0][0];
  assign rx_accept = promiscuous_q || rx_da_match || rx_broadcast || rx_multicast;
  assign rx_first_drop = ((nextbuf_q + 4'd1) & 4'h7) == {1'b0, firstbuf_q[2:0]};
  assign rx_drop_now = (rx_count_q == 16'd0) ? rx_first_drop : rx_drop_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rx_count_q <= 16'h0;
      rx_slot_q <= 3'h0;
      rx_drop_q <= 1'b0;
      for (int q = 0; q < 6; q++) rx_da_q[q] <= 8'h0;
    end else if (rx_valid_i && rx_ready_o) begin
      if (rx_count_q == 0) begin
        rx_slot_q <= nextbuf_q[2:0];
        rx_drop_q <= ((nextbuf_q + 4'd1) & 4'h7) == {1'b0, firstbuf_q[2:0]};
      end

      if (!rx_drop_now && rx_count_q < 16'd2044)
        rx_mem[14'({rx_write_slot, 11'h0}) + 14'(rx_count_q)] <= rx_data_i;
      else if (rx_count_q >= 16'd2044)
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

      rx_count_q <= rx_count_q + 16'd1;
      if (rx_last_i) begin
        if (!rx_drop_q && !rx_error_i && rx_accept) begin
          rx_len_q[rx_slot_q] <= rx_count_q + 16'd5; // data bytes plus trailing FCS length
          nextbuf_q <= (nextbuf_q + 4'd1) & 4'h7;
        end
        rx_count_q <= 16'h0;
        rx_drop_q <= 1'b0;
      end
    end
  end

  logic unused_rx_len;
  assign unused_rx_len = ^rx_len_i;

endmodule
