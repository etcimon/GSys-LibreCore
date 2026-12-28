// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Minimal full-AXI slave adaptation for the network controller's 32-bit
// virtio-mmio register interface. It supports the single-beat 32-bit MMIO
// accesses generated through the SoC xbar. Independently arriving AW/W data
// are reassembled before the internal write is issued. Burst or non-32-bit
// accesses complete with SLVERR rather than hanging the interconnect.

module g6lc_net_axi_slave32 #(
    parameter integer AxiIdWidth = 4,
    parameter integer AxiUserWidth = 1,
    // width of the internal register-window offset; 16 bits covers the
    // network controllers (4 x 16 KiB), wider windows (PCIe ECAM+aperture)
    // need up to 28
    parameter integer RegAddrWidth = 16
) (
    input  logic        clk_i,
    input  logic        rst_ni,

    input  logic [AxiIdWidth-1:0]   aw_id_i,
    input  logic [63:0]             aw_addr_i,
    input  logic [7:0]              aw_len_i,
    input  logic [2:0]              aw_size_i,
    input  logic                    aw_valid_i,
    output logic                    aw_ready_o,

    input  logic [63:0]             w_data_i,
    input  logic [7:0]              w_strb_i,
    input  logic                    w_last_i,
    input  logic                    w_valid_i,
    output logic                    w_ready_o,

    output logic [AxiIdWidth-1:0]   b_id_o,
    output logic [1:0]              b_resp_o,
    output logic [AxiUserWidth-1:0] b_user_o,
    output logic                    b_valid_o,
    input  logic                    b_ready_i,

    input  logic [AxiIdWidth-1:0]   ar_id_i,
    input  logic [63:0]             ar_addr_i,
    input  logic [7:0]              ar_len_i,
    input  logic [2:0]              ar_size_i,
    input  logic                    ar_valid_i,
    output logic                    ar_ready_o,

    output logic [AxiIdWidth-1:0]   r_id_o,
    output logic [63:0]             r_data_o,
    output logic [1:0]              r_resp_o,
    output logic                    r_last_o,
    output logic [AxiUserWidth-1:0] r_user_o,
    output logic                    r_valid_o,
    input  logic                    r_ready_i,

    output logic        reg_req_o,
    output logic        reg_we_o,
    output logic [RegAddrWidth-1:0] reg_addr_o,
    output logic [31:0] reg_wdata_o,
    output logic [3:0]  reg_wstrb_o,
    input  logic [31:0] reg_rdata_i,
    input  logic        reg_error_i
);

  logic aw_hold_q, w_hold_q;
  logic [AxiIdWidth-1:0] awid_q;
  logic [RegAddrWidth-1:0] awaddr_q;
  logic aw_lane_q, aw_bad_q, aw_wide_q;
  logic [63:0] wdata64_q;
  logic [7:0] wstrb8_q;
  logic w_bad_q;
  logic bvalid_q, berr_q;
  logic wr_active_q, wr_err_q;

  logic rd_active_q, rd_bad_q, rd_err_q;
  logic [AxiIdWidth-1:0] rd_id_q;
  logic [RegAddrWidth-1:0] rd_addr_q;
  logic [31:0] rd_low_q;

  logic write_first, write_second, read_first, read_second;
  logic [RegAddrWidth-1:0] read_addr;
  logic [31:0] axi_wdata32;
  logic [3:0] axi_wstrb32;
  logic [31:0] axi_rdshift32;
  logic [31:0] axi_rdsel32;
  logic [63:0] axi_rdata64;
  logic ar_bad, ar_wide;

  assign aw_ready_o = !aw_hold_q && !bvalid_q;
  assign w_ready_o = !w_hold_q && !bvalid_q;
  assign write_first = aw_hold_q && w_hold_q && !bvalid_q && !wr_active_q;
  assign write_second = wr_active_q;
  wire aw_hi_sel = aw_wide_q ? write_second : aw_lane_q;
  for (genvar b = 0; b < 4; b++) begin : gen_wdata32_b
    logic ahs_b;
    assign ahs_b = aw_hi_sel;
    assign axi_wdata32[b*8 +: 8] = ahs_b ? wdata64_q[32 + b*8 +: 8] : wdata64_q[b*8 +: 8];
  end
  assign axi_wstrb32 = aw_hi_sel ? wstrb8_q[7:4] : wstrb8_q[3:0];

  assign read_first  = ar_valid_i && ar_ready_o;
  assign read_second = rd_active_q;
  for (genvar bg = 0; bg < (RegAddrWidth + 7) / 8; bg++) begin : gen_rad_b
    localparam int LO = bg * 8;
    localparam int HI = ((LO + 7) < RegAddrWidth) ? (LO + 7) : (RegAddrWidth - 1);
    logic rs_b;
    assign rs_b = read_second;
    assign read_addr[HI:LO] = rs_b ? rd_addr_q[HI:LO] : ar_addr_i[HI:LO];
  end
  assign ar_ready_o = !r_valid_o && !rd_active_q;
  assign r_last_o = 1'b1;
  assign r_user_o = '0;
  assign b_user_o = '0;
  assign b_valid_o = bvalid_q;
  assign b_id_o = awid_q;
  assign b_resp_o = berr_q ? 2'b10 : 2'b00;

  // The internal register transport is single-cycle. Reads are issued in the
  // AR acceptance cycle; writes are issued when both AW and W are held.
  // virtio-mmio device configuration is byte/halfword accessible. Convert a
  // narrow AXI read into the containing aligned 32-bit register read, then
  // extract and lane-place the requested byte or halfword. Naturally aligned
  // subword accesses cannot cross a register boundary; malformed crossings
  // complete with SLVERR below.
  // Constant byte-lane muxes replace dynamic shift-by-multiply (* 8),
  // and aligned 64-bit second-beat addressing replaces 16-bit +4 adders.
  // H-RL3 algebraic cancellation: right-shift by read_addr[1:0], mask by
  // ar_size_i, and left-shift by read_addr[2:0] reduces identically to a
  // 4-bit byte-enable mask plus a single read_addr[2] 32-bit lane swap
  // (exact for all naturally-aligned legal accesses; ar_bad returns SLVERR).
  wire [3:0] rd_be_b = (read_addr[1:0] == 2'd0) ? 4'b0001 :
                       (read_addr[1:0] == 2'd1) ? 4'b0010 :
                       (read_addr[1:0] == 2'd2) ? 4'b0100 : 4'b1000;
  wire [3:0] rd_be_h = read_addr[1] ? 4'b1100 : 4'b0011;
  wire [3:0] rd_be   = (ar_size_i == 3'd0) ? rd_be_b :
                       (ar_size_i == 3'd1) ? rd_be_h : 4'b1111;
  wire [31:0] rd_masked32 = {
      rd_be[3] ? reg_rdata_i[31:24] : 8'h0,
      rd_be[2] ? reg_rdata_i[23:16] : 8'h0,
      rd_be[1] ? reg_rdata_i[15:8]  : 8'h0,
      rd_be[0] ? reg_rdata_i[7:0]   : 8'h0
  };
  assign axi_rdshift32 = rd_masked32;
  assign axi_rdsel32   = rd_masked32;
  for (genvar b = 0; b < 4; b++) begin : gen_ard64_b
    logic ra_lo, ra_hi;
    assign ra_lo = !read_addr[2];
    assign ra_hi =  read_addr[2];
    assign axi_rdata64[b*8 +: 8]      = ra_lo ? rd_masked32[b*8 +: 8] : 8'h00;
    assign axi_rdata64[32 + b*8 +: 8] = ra_hi ? rd_masked32[b*8 +: 8] : 8'h00;
  end
  assign ar_wide = ar_size_i == 3'd3;
  assign ar_bad = ar_len_i != 0 || ar_size_i > 3'd3 ||
                  (ar_size_i == 3'd1 && (ar_addr_i[0] || ar_addr_i[1:0] == 2'b11)) ||
                  (ar_size_i == 3'd2 && ar_addr_i[1:0] != 2'b00) ||
                  (ar_size_i == 3'd3 && ar_addr_i[2:0] != 3'b000);
  assign reg_req_o = read_first || read_second || write_first || write_second;
  assign reg_we_o  = write_first || write_second;
  wire [RegAddrWidth-1:0] wr_reg_addr = {awaddr_q[RegAddrWidth-1:3],  (write_second ? 1'b1 : awaddr_q[2]),  2'b00};
  wire [RegAddrWidth-1:0] rd_reg_addr = {read_addr[RegAddrWidth-1:3], (read_second  ? 1'b1 : read_addr[2]), 2'b00};
  for (genvar bg = 0; bg < (RegAddrWidth + 7) / 8; bg++) begin : gen_regad_b
    localparam int LO = bg * 8;
    localparam int HI = ((LO + 7) < RegAddrWidth) ? (LO + 7) : (RegAddrWidth - 1);
    logic we_b;
    assign we_b = write_first || write_second;
    assign reg_addr_o[HI:LO] = we_b ? wr_reg_addr[HI:LO] : rd_reg_addr[HI:LO];
  end
  assign reg_wdata_o = axi_wdata32;
  assign reg_wstrb_o = axi_wstrb32;

  // H-PT1 + A146: isolate 64-bit `wdata64_q` and `r_data_o`/`rd_low_q` into byte-sliced owners!
  wire w_cap_ev  = w_valid_i  && w_ready_o;
  wire aw_cap_ev = aw_valid_i && aw_ready_o;
  for (genvar b = 0; b < 8; b++) begin : gen_wd64_b
    logic wc_b;
    assign wc_b = w_cap_ev;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_w64_b
      if (!rst_ni)   wdata64_q[b*8 +: 8] <= 8'h0;
      else if (wc_b) wdata64_q[b*8 +: 8] <= w_data_i[b*8 +: 8];
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_wr_ctrl
    if (!rst_ni) begin
      aw_hold_q <= 1'b0; w_hold_q <= 1'b0;
      awid_q <= '0; awaddr_q <= '0;
      aw_lane_q <= 1'b0; aw_wide_q <= 1'b0; aw_bad_q <= 1'b0;
      wstrb8_q <= 8'h0; w_bad_q <= 1'b0;
      bvalid_q <= 1'b0; berr_q <= 1'b0;
      wr_active_q <= 1'b0; wr_err_q <= 1'b0;
    end else begin
      if (aw_cap_ev) begin
        aw_hold_q <= 1'b1;
        awid_q    <= aw_id_i;
        awaddr_q  <= aw_addr_i[RegAddrWidth-1:0];
        aw_lane_q <= aw_addr_i[2];
        aw_wide_q <= (aw_size_i == 3'd3);
        aw_bad_q  <= (aw_len_i != 8'd0) ||
                     !((aw_size_i == 3'd2) || ((aw_size_i == 3'd3) && (aw_addr_i[2:0] == 3'b000)));
      end
      if (w_cap_ev) begin
        w_hold_q <= 1'b1;
        wstrb8_q <= w_strb_i;
        w_bad_q  <= !w_last_i;
      end
      if (write_first) begin
        if (aw_wide_q && !aw_bad_q) begin
          wr_active_q <= 1'b1;
          wr_err_q    <= reg_error_i;
        end else begin
          aw_hold_q <= 1'b0; w_hold_q <= 1'b0; bvalid_q <= 1'b1;
          berr_q <= reg_error_i || aw_bad_q || w_bad_q;
        end
      end
      if (write_second) begin
        wr_active_q <= 1'b0; aw_hold_q <= 1'b0; w_hold_q <= 1'b0; bvalid_q <= 1'b1;
        berr_q <= reg_error_i || wr_err_q || aw_bad_q || w_bad_q;
      end
      if (bvalid_q && b_ready_i) bvalid_q <= 1'b0;
    end
  end

  wire rf_done = read_first && !(ar_wide && !ar_bad);
  for (genvar b = 0; b < 4; b++) begin : gen_rd64_b
    logic rf_b, rfd_b, rs_b;
    assign rf_b  = read_first;
    assign rfd_b = rf_done;
    assign rs_b  = read_second;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rl_b
      if (!rst_ni)   rd_low_q[b*8 +: 8] <= 8'h0;
      else if (rf_b) rd_low_q[b*8 +: 8] <= reg_rdata_i[b*8 +: 8];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ro_b
      if (!rst_ni) begin
        r_data_o[b*8 +: 8]      <= 8'h0;
        r_data_o[32 + b*8 +: 8] <= 8'h0;
      end else if (rfd_b) begin
        r_data_o[b*8 +: 8]      <= axi_rdata64[b*8 +: 8];
        r_data_o[32 + b*8 +: 8] <= axi_rdata64[32 + b*8 +: 8];
      end else if (rs_b) begin
        r_data_o[b*8 +: 8]      <= rd_low_q[b*8 +: 8];
        r_data_o[32 + b*8 +: 8] <= reg_rdata_i[b*8 +: 8];
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rd_ctrl
    if (!rst_ni) begin
      r_id_o <= '0; r_resp_o <= 2'b00; r_valid_o <= 1'b0;
      rd_active_q <= 1'b0; rd_bad_q <= 1'b0; rd_err_q <= 1'b0;
      rd_id_q <= '0; rd_addr_q <= '0;
    end else begin
      if (read_first) begin
        rd_id_q   <= ar_id_i;
        rd_addr_q <= ar_addr_i[RegAddrWidth-1:0];
        rd_bad_q  <= ar_bad;
        rd_err_q  <= reg_error_i;
        if (ar_wide && !ar_bad) begin
          rd_active_q <= 1'b1;
        end else begin
          r_id_o    <= ar_id_i;
          r_resp_o  <= (reg_error_i || ar_bad) ? 2'b10 : 2'b00;
          r_valid_o <= 1'b1;
        end
      end
      if (read_second) begin
        rd_active_q <= 1'b0;
        r_id_o      <= rd_id_q;
        r_resp_o    <= (reg_error_i || rd_err_q || rd_bad_q) ? 2'b10 : 2'b00;
        r_valid_o   <= 1'b1;
      end else if (r_valid_o && r_ready_i) begin
        r_valid_o <= 1'b0;
      end
    end
  end

endmodule
