// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// xHCI host-controller register file leaf (hyp8 8-FO4 redesign: Rank-0 exact).
// Replaces 6 chained 14b range comparators + 3 14b subtractors with bit-slice
// page decode (reg_addr_i[13:12]), parallel read sub-muxes, constant-index
// genvar doorbell strobes, and 4 isolated always_ff domains (H-PT1/H-PT2/H-RL3).

module g6lc_xhci_regs #(
    parameter integer      MAX_SLOTS = 8,
    parameter integer      MAX_PORTS = 4,
    parameter integer      MAX_INTRS = 4,
    parameter logic [7:0]  CAPLENGTH = 8'h20,
    parameter logic [31:0] RUNTIME_OFF = 32'h1000,
    parameter logic [31:0] DOORBELL_OFF = 32'h2000
) (
    input  logic                           clk_i,
    input  logic                           rst_ni,
    input  logic                           test_en_i,

    input  logic [13:0]                    reg_addr_i,
    input  logic [31:0]                    reg_wdata_i,
    input  logic                           reg_we_i,
    input  logic                           reg_valid_i,
    output logic [31:0]                    reg_rdata_o,

    output logic                           run_stop_o,
    output logic                           hc_reset_pulse_o,
    output logic                           irq_enable_o,
    output logic [7:0]                     max_slots_en_o,
    output logic                           cmd_ring_ccs_o,
    input  logic                           halt_i,
    input  logic                           event_irq_i,
    output logic                           irq_line_o,
    output logic                           iman_ip_clr_o,
    output logic [MAX_SLOTS+MAX_PORTS-1:0] doorbell_pulse_o,
    output logic [7:0]                     doorbell_target_o
);

  localparam integer NUM_DB = MAX_SLOTS + MAX_PORTS;
  localparam logic [31:0] HCSPARAMS1_C = {8'(MAX_PORTS), 5'd0, 11'(MAX_INTRS), 8'(MAX_SLOTS)};
  localparam logic [31:0] HCCPARAMS1_C = 32'h0C00_0001;

  logic [31:0] usbcmd_q, dnctrl_q, crcr_q, crcr_hi_q, dcbaap_lo_q, dcbaap_hi_q, config_q;
  logic        iman_q_ie, iman_q_ip, iman_clr_q;
  logic [2:0]  iman_clr_suppress_q;
  logic [31:0] erstsz_q, erstba_lo_q, erstba_hi_q, erdp_lo_q, erdp_hi_q;
  logic        hcrst_q;

  assign iman_ip_clr_o = iman_clr_q;

  // Zero-comparator page decode on reg_addr_i[13:12] (0x0000/0x1000/0x2000/0x3000)
  wire page0  = (reg_addr_i[13:12] == 2'b00);
  wire in_cap = page0 && (reg_addr_i[11:8] == 4'd0) && (reg_addr_i[7:0] < CAPLENGTH);
  wire in_op  = page0 && !in_cap;
  wire in_rt  = (reg_addr_i[13:12] == 2'b01);
  wire in_db  = (reg_addr_i[13:12] == 2'b10);
  wire in_ext = (reg_addr_i[13:12] == 2'b11) && (reg_addr_i[11:8] == 4'd0);

  // Constant-folded op addresses (zero subtractors!)
  wire [7:0] addr_lo8 = reg_addr_i[7:0];
  wire [7:0] rt_off8  = reg_addr_i[7:0];
  wire [5:0] db_idx6  = reg_addr_i[7:2];

  // Parallel read sub-muxes (H-PT3)
  logic [31:0] cap_rd, op_rd, rt_rd, ext_rd;
  always_comb begin
    case (addr_lo8)
      8'h00:   cap_rd = {16'h0100, 8'h00, CAPLENGTH};
      8'h04:   cap_rd = HCSPARAMS1_C;
      8'h10:   cap_rd = HCCPARAMS1_C;
      8'h14:   cap_rd = DOORBELL_OFF;
      8'h18:   cap_rd = RUNTIME_OFF;
      default: cap_rd = 32'd0;
    endcase
  end
  always_comb begin
    case (addr_lo8)
      CAPLENGTH + 8'h00: op_rd = usbcmd_q;
      CAPLENGTH + 8'h04: op_rd = {20'd0, 1'b0, 7'd0, event_irq_i, 2'd0, ~usbcmd_q[0]};
      CAPLENGTH + 8'h08: op_rd = 32'h1;
      CAPLENGTH + 8'h14: op_rd = dnctrl_q;
      CAPLENGTH + 8'h18: op_rd = crcr_q;
      CAPLENGTH + 8'h1C: op_rd = crcr_hi_q;
      CAPLENGTH + 8'h30: op_rd = dcbaap_lo_q;
      CAPLENGTH + 8'h34: op_rd = dcbaap_hi_q;
      CAPLENGTH + 8'h38: op_rd = config_q;
      default:           op_rd = 32'd0;
    endcase
  end
  always_comb begin
    case (rt_off8)
      8'h20:   rt_rd = {30'd0, iman_q_ie, iman_q_ip};
      8'h28:   rt_rd = erstsz_q;
      8'h30:   rt_rd = erstba_lo_q;
      8'h34:   rt_rd = erstba_hi_q;
      8'h38:   rt_rd = erdp_lo_q;
      8'h3C:   rt_rd = erdp_hi_q;
      default: rt_rd = 32'd0;
    endcase
  end
  always_comb begin
    case (reg_addr_i[7:0])
      8'h00:   ext_rd = 32'h0200_0002;
      8'h04:   ext_rd = 32'h2042_5355;
      8'h08:   ext_rd = 32'h1 | (MAX_PORTS << 8);
      default: ext_rd = 32'd0;
    endcase
  end

  always_comb begin
    case (reg_addr_i[13:12])
      2'b00: reg_rdata_o = in_cap ? cap_rd : op_rd;
      2'b01: reg_rdata_o = rt_rd;
      2'b11: reg_rdata_o = in_ext ? ext_rd : 32'd0;
      default: reg_rdata_o = 32'd0;
    endcase
  end

  wire wr_en = reg_valid_i && reg_we_i;
  wire wr_op = wr_en && in_op;
  wire wr_rt = wr_en && in_rt;
  wire wr_db = wr_en && in_db;

  // Domain 1: Operational registers (constant-folded addr_lo8, 0 subtractors)
  wire wr_usbcmd = wr_op && (addr_lo8 == (CAPLENGTH + 8'h00));
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_op_cmd
    if (!rst_ni) begin
      usbcmd_q <= 32'd0;
      hcrst_q  <= 1'b0;
    end else begin
      hcrst_q <= wr_usbcmd && reg_wdata_i[1];
      if (wr_usbcmd)         usbcmd_q    <= reg_wdata_i;
      else if (usbcmd_q[1])  usbcmd_q[1] <= 1'b0;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_op_ptrs
    if (!rst_ni) begin
      dnctrl_q    <= 32'd0;
      crcr_q      <= 32'd0;
      crcr_hi_q   <= 32'd0;
      dcbaap_lo_q <= 32'd0;
      dcbaap_hi_q <= 32'd0;
      config_q    <= 32'd0;
    end else if (wr_op) begin
      case (addr_lo8)
        CAPLENGTH + 8'h14: dnctrl_q    <= reg_wdata_i;
        CAPLENGTH + 8'h18: crcr_q      <= reg_wdata_i;
        CAPLENGTH + 8'h1C: crcr_hi_q   <= reg_wdata_i;
        CAPLENGTH + 8'h30: dcbaap_lo_q <= reg_wdata_i;
        CAPLENGTH + 8'h34: dcbaap_hi_q <= reg_wdata_i;
        CAPLENGTH + 8'h38: config_q    <= reg_wdata_i;
        default: ;
      endcase
    end
  end

  // Domain 2: Runtime ERST/ERDP pointer registers
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rt_ptrs
    if (!rst_ni) begin
      erstsz_q    <= 32'd0;
      erstba_lo_q <= 32'd0;
      erstba_hi_q <= 32'd0;
      erdp_lo_q   <= 32'd0;
      erdp_hi_q   <= 32'd0;
    end else if (wr_rt) begin
      case (rt_off8)
        8'h28: erstsz_q    <= reg_wdata_i;
        8'h30: erstba_lo_q <= reg_wdata_i;
        8'h34: erstba_hi_q <= reg_wdata_i;
        8'h38: erdp_lo_q   <= reg_wdata_i & ~32'h8;
        8'h3C: erdp_hi_q   <= reg_wdata_i;
        default: ;
      endcase
    end
  end

  // Domain 3: IMAN interrupt status/enable & clear suppress window
  wire wr_iman     = wr_rt && (rt_off8 == 8'h20);
  wire wr_iman_clr = wr_iman && reg_wdata_i[0];
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_iman
    if (!rst_ni) begin
      iman_q_ie           <= 1'b0;
      iman_q_ip           <= 1'b0;
      iman_clr_q          <= 1'b0;
      iman_clr_suppress_q <= 3'd0;
    end else begin
      iman_clr_q <= wr_iman_clr;
      if (wr_iman) iman_q_ie <= reg_wdata_i[1];
      if (wr_iman_clr) begin
        iman_q_ip           <= 1'b0;
        iman_clr_suppress_q <= 3'd4;
      end else begin
        if (iman_clr_suppress_q != 3'd0)
          iman_clr_suppress_q <= iman_clr_suppress_q - 3'd1;
        else if (event_irq_i)
          iman_q_ip <= 1'b1;
      end
    end
  end

  // Domain 4: Constant-index genvar doorbell pulse vector (H-PT2)
  logic [NUM_DB-1:0] db_oh;
  for (genvar gd = 0; gd < NUM_DB; gd++) begin : gen_db_dec
    assign db_oh[gd] = wr_db && (db_idx6 == 6'(gd));
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_db
    if (!rst_ni) begin
      doorbell_pulse_o  <= '0;
      doorbell_target_o <= 8'd0;
    end else begin
      doorbell_pulse_o <= db_oh;
      if (|db_oh) doorbell_target_o <= reg_wdata_i[7:0];
    end
  end

  assign run_stop_o       = usbcmd_q[0];
  assign hc_reset_pulse_o = hcrst_q;
  assign irq_enable_o     = usbcmd_q[2];
  assign max_slots_en_o   = config_q[7:0];
  assign cmd_ring_ccs_o   = crcr_q[0];
  assign irq_line_o       = irq_enable_o & iman_q_ie & iman_q_ip;

  logic unused_test_en;
  assign unused_test_en = test_en_i ^ halt_i;

endmodule
