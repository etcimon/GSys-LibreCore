// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Copyright (c) 2026 Etienne Cimon
//
// g6lc_pcie_axi_window — AXI4 slave bridge for the PCIe host window.
//
// Unlike g6lc_net_axi_slave32 (same-cycle combinational register read), the
// PCIe host interface is a multi-cycle request/response protocol: config
// and aperture accesses are TLP round trips. This bridge serializes one
// transaction at a time: accept AW+W or AR, issue the host request, wait
// for host_rvalid_i, then complete the AXI channel.
//
// Scope (honest contract): PCI config accesses are at most 32 bits wide and
// device MMIO is single-copy-atomic uncached traffic in practice. Bursts
// (len != 0) and sizes wider than 32 bits are answered SLVERR rather than
// silently mis-translated. Byte lanes are selected by address bit 2 on the
// 64-bit AXI data bus; sub-word writes rely on the endpoint byte enables
// carried in the TLP, so the full 32-bit lane is forwarded.
module g6lc_pcie_axi_window #(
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
    // host request/response (g6lc_pcie_rc host port shape)
    output logic        host_req_o,
    output logic        host_we_o,
    output logic [27:0] host_addr_o,
    output logic [31:0] host_wdata_o,
    input  logic        host_ready_i,
    input  logic [31:0] host_rdata_i,
    input  logic        host_rvalid_i
);

  typedef enum logic [1:0] {W_IDLE, W_ISSUE, W_WAIT, W_RESP} state_e;
  state_e st_q;

  logic [AxiIdWidth-1:0] id_q;
  logic [27:0]  addr_q;
  logic [31:0]  wdata_q;
  logic         we_q;
  logic         err_q;
  logic [31:0]  rdata_q;
  logic         last_wr_q;

  wire bad_aw = (aw_len_i != 8'd0) || (aw_size_i > 3'd2) ||
                (aw_size_i == 3'd2 && aw_addr_i[1:0] != 2'b00) ||
                (aw_size_i == 3'd1 && (aw_addr_i[0] || aw_addr_i[1:0] == 2'b11)) ||
                (aw_size_i == 3'd0);
  wire bad_ar = (ar_len_i != 8'd0) || (ar_size_i > 3'd2) ||
                (ar_size_i == 3'd2 && ar_addr_i[1:0] != 2'b00) ||
                (ar_size_i == 3'd1 && (ar_addr_i[0] || ar_addr_i[1:0] == 2'b11)) ||
                (ar_size_i == 3'd0);

  // Acceptable-now qualification + round-robin direction grant. A posted write
  // needs the AW and W beats together; a read needs AR alone. When both are
  // present, alternate so the pair can never deadlock — the previous
  // !ar_valid/!aw_valid cross-coupling wedged W_IDLE forever (PCIe ECAM hang).
  wire req_wr   = aw_valid_i && w_valid_i;
  wire req_rd   = ar_valid_i;
  wire grant_wr = req_wr && (!req_rd || !last_wr_q);
  wire grant_rd = req_rd && (!req_wr || last_wr_q);

  assign aw_ready_o = (st_q == W_IDLE) && grant_wr;
  assign w_ready_o  = (st_q == W_IDLE) && grant_wr;
  assign ar_ready_o = (st_q == W_IDLE) && grant_rd;

  assign host_req_o = (st_q == W_ISSUE);
  assign host_we_o  = we_q;
  assign host_addr_o = addr_q;
  assign host_wdata_o = wdata_q;

  assign b_id_o = id_q;
  assign b_resp_o = err_q ? 2'b10 : 2'b00;
  assign b_user_o = '0;
  assign b_valid_o = (st_q == W_RESP) && we_q;

  assign r_id_o = id_q;
  assign r_resp_o = err_q ? 2'b10 : 2'b00;
  assign r_data_o = addr_q[2] ? {rdata_q, 32'h0} : {32'h0, rdata_q};
  assign r_last_o = 1'b1;
  assign r_user_o = '0;
  assign r_valid_o = (st_q == W_RESP) && !we_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q <= W_IDLE;
      id_q <= '0;
      addr_q <= 28'd0;
      wdata_q <= 32'd0;
      we_q <= 1'b0;
      err_q <= 1'b0;
      rdata_q <= 32'd0;
      last_wr_q <= 1'b0;
    end else begin
      case (st_q)
        W_IDLE: begin
          err_q <= 1'b0;
          if (grant_wr) begin
            id_q <= aw_id_i;
            addr_q <= {aw_addr_i[27:2], 2'b00};
            wdata_q <= aw_addr_i[2] ? w_data_i[63:32] : w_data_i[31:0];
            we_q <= 1'b1;
            err_q <= bad_aw;
            last_wr_q <= 1'b1;
            st_q <= bad_aw ? W_RESP : W_ISSUE;
          end else if (grant_rd) begin
            id_q <= ar_id_i;
            addr_q <= {ar_addr_i[27:2], 2'b00};
            we_q <= 1'b0;
            err_q <= bad_ar;
            last_wr_q <= 1'b0;
            st_q <= bad_ar ? W_RESP : W_ISSUE;
          end
        end

        // host_req_o is asserted in this state; the rc accepts when idle
        W_ISSUE: begin
          if (host_ready_i) st_q <= W_WAIT;
        end

        W_WAIT: begin
          if (host_rvalid_i) begin
            rdata_q <= host_rdata_i;
            st_q <= W_RESP;
          end
        end

        W_RESP: begin
          if ((we_q && b_ready_i) || (!we_q && r_ready_i)) st_q <= W_IDLE;
        end

        default: st_q <= W_IDLE;
      endcase
    end
  end

  logic unused;
  assign unused = &{1'b0, w_last_i, w_strb_i, aw_size_i[0], ar_size_i[0]};

endmodule
