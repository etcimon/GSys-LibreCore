// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe endpoint role leaf (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Eliminates % CFG_WORDS / % MEM_WORDS modulo operators, 30b BAR0 subtractor
// on the hot path, and monolithic always_ff via power-of-2 bit-slicing,
// precomputed wr_idx_q / len_m1_q, and isolated domains (H-RL3 / H-PT1).

module g6lc_pcie_ep #(
    parameter logic [31:0] BAR0_BASE = 32'h0000_0000,
    parameter integer      MEM_WORDS = 64
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic [31:0] rx_data_i,
    input  logic        rx_valid_i,
    input  logic        rx_sop_i,
    input  logic        rx_eop_i,

    output logic [31:0] tx_data_o,
    output logic        tx_valid_o,
    output logic        tx_sop_o,
    output logic        tx_eop_o,
    input  logic        tx_ready_i
);

  localparam integer CFG_WORDS = 64;
  localparam integer MEM_W     = (MEM_WORDS <= 2) ? 1 : $clog2(MEM_WORDS);
  localparam integer CFG_W     = $clog2(CFG_WORDS);
  localparam logic [29:0] BAR0_DW = BAR0_BASE[31:2];

  typedef enum logic [2:0] {E_DW0, E_DW1, E_DW2, E_PAY, E_CPL0, E_CPL1, E_CPL2, E_CPLD} est_e;
  est_e st_q;

  logic [7:0]  fmttype_q;
  logic [9:0]  len_m1_q;
  logic [15:0] rid_q;
  logic [7:0]  tag_q;
  logic [3:0]  fbe_q;
  logic [31:0] addr_q;
  logic [9:0]  paycnt_q;
  logic [29:0] wr_dw_q;
  logic [31:0] mem_q [0:MEM_WORDS-1];
  logic [31:0] cfg_q [0:CFG_WORDS-1];
  logic [31:0] rd_data_q;

  wire is_cfg   = (fmttype_q[4:0] == 5'b00100);
  wire is_write = fmttype_q[6];

  // H-PT2 stationary per-word `mem_q` and `cfg_q` + per-bit one-hot read gathers
  // (eliminates 2048-bit dynamic-index write & read muxes -> <=10 FO4!)
  wire [29:0]      dw2_rel_dw  = rx_data_i[31:2] - BAR0_DW;
  wire [MEM_W-1:0] dw2_mem_idx = dw2_rel_dw[MEM_W-1:0];
  wire [CFG_W-1:0] dw2_cfg_idx = rx_data_i[CFG_W+1:2];

  logic [31:0] dw2_cfg_val, dw2_mem_val;
  for (genvar b = 0; b < 32; b++) begin : gen_ep_rd_col
    logic [CFG_WORDS-1:0] cc;
    logic [MEM_WORDS-1:0] mc;
    for (genvar w = 0; w < CFG_WORDS; w++) begin : gen_cw
      assign cc[w] = (dw2_cfg_idx == CFG_W'(w)) & cfg_q[w][b];
    end
    for (genvar w = 0; w < MEM_WORDS; w++) begin : gen_mw
      assign mc[w] = (dw2_mem_idx == MEM_W'(w)) & mem_q[w][b];
    end
    assign dw2_cfg_val[b] = |cc;
    assign dw2_mem_val[b] = |mc;
  end

  wire [CFG_W-1:0] wr_cfg_idx = addr_q[CFG_W+1:2];
  wire             wr_in_mem  = (wr_dw_q[29:MEM_W] == '0);
  wire [MEM_W-1:0] wr_mem_idx = wr_dw_q[MEM_W-1:0];
  wire             pay_last   = rx_eop_i || (paycnt_q == len_m1_q);

  wire ev_dw0 = (st_q == E_DW0) && rx_valid_i;
  wire ev_dw1 = (st_q == E_DW1) && rx_valid_i;
  wire ev_dw2 = (st_q == E_DW2) && rx_valid_i;
  wire ev_pay = (st_q == E_PAY) && rx_valid_i;

  // Domain 1: FSM state
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni) begin
      st_q <= E_DW0;
    end else begin
      unique case (st_q)
        E_DW0:  if (rx_valid_i && rx_sop_i) st_q <= E_DW1;
        E_DW1:  if (rx_valid_i)             st_q <= E_DW2;
        E_DW2:  if (rx_valid_i)             st_q <= is_write ? E_PAY : E_CPL0;
        E_PAY:  if (rx_valid_i && pay_last) st_q <= E_DW0;
        E_CPL0: if (tx_ready_i)             st_q <= E_CPL1;
        E_CPL1: if (tx_ready_i)             st_q <= E_CPL2;
        E_CPL2: if (tx_ready_i)             st_q <= E_CPLD;
        E_CPLD: if (tx_ready_i)             st_q <= E_DW0;
        default: st_q <= E_DW0;
      endcase
    end
  end

  // Domain 2: Header metadata & payload counters
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_meta
    if (!rst_ni) begin
      fmttype_q <= 8'd0;
      len_m1_q  <= 10'd0;
      rid_q     <= 16'd0;
      tag_q     <= 8'd0;
      fbe_q     <= 4'd0;
      addr_q    <= 32'd0;
      paycnt_q  <= 10'd0;
      wr_dw_q   <= 30'd0;
    end else begin
      if (ev_dw0) begin
        fmttype_q <= rx_data_i[31:24];
        len_m1_q  <= rx_data_i[9:0] - 10'd1;
        paycnt_q  <= 10'd0;
      end
      if (ev_dw1) begin
        rid_q <= rx_data_i[31:16];
        tag_q <= rx_data_i[15:8];
        fbe_q <= rx_data_i[3:0];
      end
      if (ev_dw2) begin
        addr_q  <= {rx_data_i[31:2], 2'b00};
        wr_dw_q <= dw2_rel_dw;
      end
      if (ev_pay) begin
        paycnt_q <= paycnt_q + 10'd1;
        wr_dw_q  <= wr_dw_q + 30'd1;
      end
    end
  end

  // Domain 3: Byte-sliced read data capture
  for (genvar b = 0; b < 4; b++) begin : gen_ep_rd_b
    logic rd_en_b, ic_b;
    assign rd_en_b = ev_dw2 && !is_write;
    assign ic_b    = is_cfg;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rd_b
      if (!rst_ni)      rd_data_q[b*8 +: 8] <= 8'd0;
      else if (rd_en_b) rd_data_q[b*8 +: 8] <= ic_b ? dw2_cfg_val[b*8 +: 8] : dw2_mem_val[b*8 +: 8];
    end
  end

  // Domain 4: Stationary per-word BAR0 memory array
  wire mem_wr_base = ev_pay && !is_cfg && wr_in_mem;
  for (genvar mw = 0; mw < MEM_WORDS; mw++) begin : gen_mem_row
    wire row_we = mem_wr_base && (wr_mem_idx == MEM_W'(mw));
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_m_w
      if (!rst_ni)     mem_q[mw] <= 32'd0;
      else if (row_we) mem_q[mw] <= rx_data_i;
    end
  end

  // Domain 5: Stationary per-word Type-0 configuration space array
  wire cfg_wr_base = ev_pay && is_cfg;
  for (genvar cw = 0; cw < CFG_WORDS; cw++) begin : gen_cfg_row
    localparam logic [31:0] RST_VAL = (cw == 0) ? 32'h6016_1E57 :
                                      (cw == 1) ? 32'h0000_0006 : 32'd0;
    if (cw == 0) begin : gen_ro0
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_c_ro0
        if (!rst_ni) cfg_q[0] <= RST_VAL;
      end
    end else begin : gen_rw
      wire row_we = cfg_wr_base && (wr_cfg_idx == CFG_W'(cw));
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_c_w
        if (!rst_ni)     cfg_q[cw] <= RST_VAL;
        else if (row_we) cfg_q[cw] <= rx_data_i;
      end
    end
  end

  // Domain 6: Completion TX outputs
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_tx
    if (!rst_ni) begin
      tx_data_o  <= 32'd0;
      tx_valid_o <= 1'b0;
      tx_sop_o   <= 1'b0;
      tx_eop_o   <= 1'b0;
    end else begin
      tx_sop_o <= 1'b0;
      tx_eop_o <= 1'b0;
      case (st_q)
        E_CPL0: if (tx_ready_i) begin
          tx_data_o  <= {8'h4A, 14'd0, 10'd1};
          tx_valid_o <= 1'b1;
          tx_sop_o   <= 1'b1;
        end
        E_CPL1: if (tx_ready_i) begin
          tx_data_o  <= {rid_q, tag_q, 4'd0, fbe_q};
          tx_valid_o <= 1'b1;
        end
        E_CPL2: if (tx_ready_i) begin
          tx_data_o  <= addr_q;
          tx_valid_o <= 1'b1;
        end
        E_CPLD: if (tx_ready_i) begin
          tx_data_o  <= rd_data_q;
          tx_valid_o <= 1'b1;
          tx_eop_o   <= 1'b1;
        end
        default: tx_valid_o <= 1'b0;
      endcase
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
