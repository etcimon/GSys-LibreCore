// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe endpoint role leaf. Composes the transaction receive/transmit
// semantics for a BAR0-targeted device: memory-write TLPs inside the BAR0
// window write the endpoint memory; memory-read TLPs produce completion
// TLPs carrying the memory content. The serial seam is the dword stream
// shared with the link composition (validated separately); this leaf is
// the role-level semantics the RC<->EP capstone exercises end to end.
// Leaf scope simplifications documented in architecture/pcie: single
// outstanding read, 32-bit BAR0 addressing, payload length in whole dwords.

module g6lc_pcie_ep #(
    parameter logic [31:0] BAR0_BASE = 32'h0000_0000,
    parameter integer      MEM_WORDS = 64
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    // TLP dword stream from the link
    input  logic [31:0] rx_data_i,
    input  logic        rx_valid_i,
    input  logic        rx_sop_i,
    input  logic        rx_eop_i,

    // completion dword stream toward the link
    output logic [31:0] tx_data_o,
    output logic        tx_valid_o,
    output logic        tx_sop_o,
    output logic        tx_eop_o,
    input  logic        tx_ready_i
);

  // ---- receive parse: track header fields then payload ----
  typedef enum logic [2:0] {E_DW0, E_DW1, E_DW2, E_PAY, E_CPL0, E_CPL1, E_CPL2, E_CPLD} est_e;
  est_e st_q;

  logic [7:0]  fmttype_q;
  logic [9:0]  len_q;
  logic [15:0] rid_q;
  logic [7:0]  tag_q;
  logic [3:0]  fbe_q;
  logic [31:0] addr_q;
  logic [9:0]  paycnt_q;
  logic [31:0] mem_q [0:MEM_WORDS-1];
  // type-0 configuration space: dword0 vendor/device id, remaining dwords
  // writable leaf registers. Decode per PCIe type field 00100 (cfg class).
  localparam integer CFG_WORDS = 64;  // full legacy 256-byte type-0 space
  logic [31:0] cfg_q [0:CFG_WORDS-1];
  wire is_cfg = (fmttype_q[4:0] == 5'b00100);

  wire is_write = fmttype_q[6];
  wire [31:0] mem_idx = (addr_q - BAR0_BASE) >> 2;
  wire in_bar0 = ((addr_q - BAR0_BASE) >> 2) < MEM_WORDS;

  // read response state
  logic [31:0] rd_data_q;
  logic [9:0]  rd_cnt_q;

  integer mi;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q <= E_DW0;
      fmttype_q <= 8'd0; len_q <= 10'd0; rid_q <= 16'd0; tag_q <= 8'd0;
      fbe_q <= 4'd0; addr_q <= 32'd0; paycnt_q <= 10'd0;
      rd_data_q <= 32'd0; rd_cnt_q <= 10'd0;
      tx_data_o <= 32'd0; tx_valid_o <= 1'b0; tx_sop_o <= 1'b0; tx_eop_o <= 1'b0;
      for (mi = 0; mi < MEM_WORDS; mi++) mem_q[mi] <= 32'd0;
      cfg_q[0] <= 32'h6016_1E57;  // device 0x6016 vendor 0x1E57 (leaf IDs)
      cfg_q[1] <= 32'h0000_0006;  // status/command: mem+master decode enabled
      cfg_q[2] <= 32'h0000_0000;  // class/revision: populated at integration
      for (mi = 3; mi < CFG_WORDS; mi++) cfg_q[mi] <= 32'd0;
    end else begin
      tx_sop_o <= 1'b0;
      tx_eop_o <= 1'b0;
      case (st_q)
        E_DW0: begin
          if (rx_valid_i) begin
            fmttype_q <= rx_data_i[31:24];
            len_q <= rx_data_i[9:0];
            paycnt_q <= 10'd0;
            if (rx_sop_i) st_q <= E_DW1;
          end
        end
        E_DW1: begin
          if (rx_valid_i) begin
            rid_q <= rx_data_i[31:16];
            tag_q <= rx_data_i[15:8];
            fbe_q <= rx_data_i[3:0];
            st_q <= E_DW2;
          end
        end
        E_DW2: begin
          if (rx_valid_i) begin
            addr_q <= {rx_data_i[31:2], 2'b00};
            if (is_write) st_q <= E_PAY;
            else begin
              // read: memory BAR or config space by class
              if (is_cfg)
                rd_data_q <= cfg_q[rx_data_i[7:2] % CFG_WORDS];
              else
                rd_data_q <= mem_q[(rx_data_i[31:2] - (BAR0_BASE >> 2)) % MEM_WORDS];
              rd_cnt_q <= 10'd0;
              st_q <= E_CPL0;
            end
          end
        end
        E_PAY: begin
          if (rx_valid_i) begin
            if (is_cfg) begin
              if ((addr_q[7:2] % CFG_WORDS) != 0)
                cfg_q[addr_q[7:2] % CFG_WORDS] <= rx_data_i;
            end else if (((addr_q - BAR0_BASE) >> 2) + paycnt_q < MEM_WORDS)
              mem_q[((addr_q - BAR0_BASE) >> 2) + paycnt_q] <= rx_data_i;
            paycnt_q <= paycnt_q + 10'd1;
            if (rx_eop_i || paycnt_q == len_q - 1) st_q <= E_DW0;
          end
        end
        // completion emission: fmt/type 0x4A len1, completer dw, lowaddr dw, data dw
        E_CPL0: begin
          if (tx_ready_i) begin
            tx_data_o <= {8'h4A, 14'd0, 10'd1};
            tx_valid_o <= 1'b1;
            tx_sop_o <= 1'b1;
            st_q <= E_CPL1;
          end
        end
        E_CPL1: begin
          if (tx_ready_i) begin
            tx_data_o <= {rid_q, tag_q, 4'd0, fbe_q};
            tx_valid_o <= 1'b1;
            st_q <= E_CPL2;
          end
        end
        E_CPL2: begin
          if (tx_ready_i) begin
            tx_data_o <= addr_q;
            tx_valid_o <= 1'b1;
            st_q <= E_CPLD;
          end
        end
        E_CPLD: begin
          if (tx_ready_i) begin
            tx_data_o <= rd_data_q;
            tx_valid_o <= 1'b1;
            tx_eop_o <= 1'b1;
            st_q <= E_DW0;
            tx_valid_o <= 1'b1;
          end
        end
        default: st_q <= E_DW0;
      endcase
      // drop tx_valid when idle waiting
      if ((st_q == E_DW0 || st_q == E_DW1 || st_q == E_DW2 || st_q == E_PAY) && st_q != E_CPL0)
        tx_valid_o <= 1'b0;
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
