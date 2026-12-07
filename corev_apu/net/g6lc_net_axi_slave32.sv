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
  assign axi_wdata32 = aw_wide_q
                       ? (write_second ? wdata64_q[63:32] : wdata64_q[31:0])
                       : (aw_lane_q ? wdata64_q[63:32] : wdata64_q[31:0]);
  assign axi_wstrb32 = aw_wide_q
                       ? (write_second ? wstrb8_q[7:4] : wstrb8_q[3:0])
                       : (aw_lane_q ? wstrb8_q[7:4] : wstrb8_q[3:0]);

  assign read_first = ar_valid_i && ar_ready_o;
  assign read_second = rd_active_q;
  assign read_addr = read_second ? rd_addr_q : ar_addr_i[RegAddrWidth-1:0];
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
  always_comb begin
    unique case (read_addr[1:0])
      2'd0: axi_rdshift32 = reg_rdata_i;
      2'd1: axi_rdshift32 = {8'h0,  reg_rdata_i[31:8]};
      2'd2: axi_rdshift32 = {16'h0, reg_rdata_i[31:16]};
      default: axi_rdshift32 = {24'h0, reg_rdata_i[31:24]};
    endcase
    unique case (ar_size_i)
      3'd0: axi_rdsel32 = {24'h0, axi_rdshift32[7:0]};
      3'd1: axi_rdsel32 = {16'h0, axi_rdshift32[15:0]};
      default: axi_rdsel32 = reg_rdata_i;
    endcase
    unique case (read_addr[2:0])
      3'd0: axi_rdata64 = {32'h0, axi_rdsel32};
      3'd1: axi_rdata64 = {24'h0, axi_rdsel32, 8'h0};
      3'd2: axi_rdata64 = {16'h0, axi_rdsel32, 16'h0};
      3'd3: axi_rdata64 = {8'h0,  axi_rdsel32, 24'h0};
      3'd4: axi_rdata64 = {axi_rdsel32, 32'h0};
      3'd5: axi_rdata64 = {axi_rdsel32[23:0], 40'h0};
      3'd6: axi_rdata64 = {axi_rdsel32[15:0], 48'h0};
      default: axi_rdata64 = {axi_rdsel32[7:0], 56'h0};
    endcase
  end
  assign ar_wide = ar_size_i == 3'd3;
  assign ar_bad = ar_len_i != 0 || ar_size_i > 3'd3 ||
                  (ar_size_i == 3'd1 && (ar_addr_i[0] || ar_addr_i[1:0] == 2'b11)) ||
                  (ar_size_i == 3'd2 && ar_addr_i[1:0] != 2'b00) ||
                  (ar_size_i == 3'd3 && ar_addr_i[2:0] != 3'b000);
  assign reg_req_o = read_first || read_second || write_first || write_second;
  assign reg_we_o = write_first || write_second;
  assign reg_addr_o = (write_first || write_second)
                      ? {awaddr_q[RegAddrWidth-1:3], (write_second ? 1'b1 : awaddr_q[2]), 2'b00}
                      : {read_addr[RegAddrWidth-1:3], (read_second ? 1'b1 : read_addr[2]), 2'b00};
  assign reg_wdata_o = axi_wdata32;
  assign reg_wstrb_o = axi_wstrb32;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      aw_hold_q <= 1'b0;
      w_hold_q <= 1'b0;
      awid_q <= '0;
      awaddr_q <= '0;
      aw_lane_q <= 1'b0;
      aw_wide_q <= 1'b0;
      aw_bad_q <= 1'b0;
      wdata64_q <= 64'h0;
      wstrb8_q <= 8'h0;
      w_bad_q <= 1'b0;
      bvalid_q <= 1'b0;
      berr_q <= 1'b0;
      wr_active_q <= 1'b0;
      wr_err_q <= 1'b0;
    end else begin
      if (aw_valid_i && aw_ready_o) begin
        aw_hold_q <= 1'b1;
        awid_q <= aw_id_i;
        awaddr_q <= aw_addr_i[RegAddrWidth-1:0];
        aw_lane_q <= aw_addr_i[2];
        aw_wide_q <= aw_size_i == 3'd3;
        aw_bad_q <= aw_len_i != 0 ||
                    !(aw_size_i == 3'd2 || (aw_size_i == 3'd3 && aw_addr_i[2:0] == 3'b000));
      end
      if (w_valid_i && w_ready_o) begin
        w_hold_q <= 1'b1;
        wdata64_q <= w_data_i;
        wstrb8_q <= w_strb_i;
        w_bad_q <= !w_last_i;
      end
      if (write_first) begin
        if (aw_wide_q && !aw_bad_q) begin
          wr_active_q <= 1'b1;
          wr_err_q <= reg_error_i;
        end else begin
          aw_hold_q <= 1'b0;
          w_hold_q <= 1'b0;
          bvalid_q <= 1'b1;
          berr_q <= reg_error_i || aw_bad_q || w_bad_q;
        end
      end
      if (write_second) begin
        wr_active_q <= 1'b0;
        aw_hold_q <= 1'b0;
        w_hold_q <= 1'b0;
        bvalid_q <= 1'b1;
        berr_q <= reg_error_i || wr_err_q || aw_bad_q || w_bad_q;
      end
      if (bvalid_q && b_ready_i) bvalid_q <= 1'b0;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      r_id_o <= '0;
      r_data_o <= 64'h0;
      r_resp_o <= 2'b00;
      r_valid_o <= 1'b0;
      rd_active_q <= 1'b0;
      rd_bad_q <= 1'b0;
      rd_err_q <= 1'b0;
      rd_id_q <= '0;
      rd_addr_q <= '0;
      rd_low_q <= 32'h0;
    end else begin
      if (read_first) begin
        rd_id_q <= ar_id_i;
        rd_addr_q <= ar_addr_i[RegAddrWidth-1:0];
        rd_bad_q <= ar_bad;
        rd_err_q <= reg_error_i;
        rd_low_q <= reg_rdata_i;
        if (ar_wide && !ar_bad) begin
          rd_active_q <= 1'b1;
        end else begin
          r_id_o <= ar_id_i;
          r_data_o <= axi_rdata64;
          r_resp_o <= (reg_error_i || ar_bad) ? 2'b10 : 2'b00;
          r_valid_o <= 1'b1;
        end
      end
      if (read_second) begin
        rd_active_q <= 1'b0;
        r_id_o <= rd_id_q;
        r_data_o <= {reg_rdata_i, rd_low_q};
        r_resp_o <= (reg_error_i || rd_err_q || rd_bad_q) ? 2'b10 : 2'b00;
        r_valid_o <= 1'b1;
      end else if (r_valid_o && r_ready_i) begin
        r_valid_o <= 1'b0;
      end
    end
  end

endmodule
