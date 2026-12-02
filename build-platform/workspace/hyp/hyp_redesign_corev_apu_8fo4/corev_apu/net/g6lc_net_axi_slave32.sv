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
    parameter integer AxiUserWidth = 1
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
    output logic [15:0] reg_addr_o,
    output logic [31:0] reg_wdata_o,
    output logic [3:0]  reg_wstrb_o,
    input  logic [31:0] reg_rdata_i,
    input  logic        reg_error_i
);

  logic aw_hold_q, w_hold_q;
  logic [AxiIdWidth-1:0] awid_q;
  logic [15:0] awaddr_q;
  logic aw_lane_q, aw_bad_q;
  logic [63:0] wdata64_q;
  logic [7:0] wstrb8_q;
  logic w_bad_q;
  logic bvalid_q, berr_q;

  logic write_start;
  logic [31:0] axi_wdata32;
  logic [3:0] axi_wstrb32;
  logic [31:0] axi_rdshift32;
  logic [31:0] axi_rdsel32;
  logic [63:0] axi_rdata64;
  logic ar_bad;

  assign aw_ready_o = !aw_hold_q && !bvalid_q;
  assign w_ready_o = !w_hold_q && !bvalid_q;
  assign axi_wdata32 = aw_lane_q ? wdata64_q[63:32] : wdata64_q[31:0];
  assign axi_wstrb32 = aw_lane_q ? wstrb8_q[7:4] : wstrb8_q[3:0];
  assign write_start = aw_hold_q && w_hold_q && !bvalid_q;

  assign ar_ready_o = !r_valid_o;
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
  assign axi_rdshift32 = reg_rdata_i >> (ar_addr_i[1:0] * 8);
  always_comb begin
    unique case (ar_size_i)
      3'd0: axi_rdsel32 = {24'h0, axi_rdshift32[7:0]};
      3'd1: axi_rdsel32 = {16'h0, axi_rdshift32[15:0]};
      default: axi_rdsel32 = reg_rdata_i;
    endcase
  end
  assign axi_rdata64 = {32'h0, axi_rdsel32} << (ar_addr_i[2:0] * 8);
  assign ar_bad = ar_len_i != 0 || ar_size_i > 3'd2 ||
                  (ar_size_i == 3'd1 && (ar_addr_i[0] || ar_addr_i[1:0] == 2'b11)) ||
                  (ar_size_i == 3'd2 && ar_addr_i[1:0] != 2'b00);
  assign reg_req_o = (ar_valid_i && ar_ready_o) || write_start;
  assign reg_we_o = write_start;
  assign reg_addr_o = write_start ? {awaddr_q[15:2], 2'b00} : {ar_addr_i[15:2], 2'b00};
  assign reg_wdata_o = axi_wdata32;
  assign reg_wstrb_o = axi_wstrb32;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      aw_hold_q <= 1'b0;
      w_hold_q <= 1'b0;
      awid_q <= '0;
      awaddr_q <= 16'h0;
      aw_lane_q <= 1'b0;
      aw_bad_q <= 1'b0;
      wdata64_q <= 64'h0;
      wstrb8_q <= 8'h0;
      w_bad_q <= 1'b0;
      bvalid_q <= 1'b0;
      berr_q <= 1'b0;
    end else begin
      if (aw_valid_i && aw_ready_o) begin
        aw_hold_q <= 1'b1;
        awid_q <= aw_id_i;
        awaddr_q <= aw_addr_i[15:0];
        aw_lane_q <= aw_addr_i[2];
        aw_bad_q <= aw_len_i != 0 || aw_size_i != 3'd2;
      end
      if (w_valid_i && w_ready_o) begin
        w_hold_q <= 1'b1;
        wdata64_q <= w_data_i;
        wstrb8_q <= w_strb_i;
        w_bad_q <= !w_last_i;
      end
      if (write_start) begin
        aw_hold_q <= 1'b0;
        w_hold_q <= 1'b0;
        bvalid_q <= 1'b1;
        berr_q <= reg_error_i || aw_bad_q || w_bad_q;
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
    end else begin
      if (ar_valid_i && ar_ready_o) begin
        r_id_o <= ar_id_i;
        r_data_o <= axi_rdata64;
        r_resp_o <= (reg_error_i || ar_bad) ? 2'b10 : 2'b00;
        r_valid_o <= 1'b1;
      end else if (r_valid_o && r_ready_i) begin
        r_valid_o <= 1'b0;
      end
    end
  end

endmodule
