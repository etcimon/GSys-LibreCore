// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe root-complex role leaf. Issues memory read/write TLPs on behalf of
// the host-side request interface and matches returning completions by
// position, delivering read data back. The serial seam toward the endpoint
// is the dword stream shared with the link composition. Leaf scope mirrors
// the endpoint: single outstanding non-posted read at a time, 32-bit
// addressing, whole-dword payloads. ECAM config-cycle generation is the
// integration wrapper's composition over the same TLP formats.

module g6lc_pcie_rc (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic        host_req_i,
    input  logic        host_we_i,
    input  logic        host_cfg_i,   // 1: CfgRd0/CfgWr0 class, 0: MRd/MWr32
    input  logic [31:0] host_addr_i,
    input  logic [31:0] host_wdata_i,
    output logic        host_ready_o,
    output logic [31:0] host_rdata_o,
    output logic        host_rvalid_o,

    output logic [31:0] tx_data_o,
    output logic        tx_valid_o,
    output logic        tx_sop_o,
    output logic        tx_eop_o,

    input  logic [31:0] rx_data_i,
    input  logic        rx_valid_i,
    input  logic        rx_sop_i,
    input  logic        rx_eop_i
);

  typedef enum logic [2:0] {RC_IDLE, RC_H0, RC_H1, RC_H2, RC_PAY, RC_WAIT, RC_CPL} rcst_e;
  rcst_e st_q;
  logic [31:0] addr_q;
  logic [31:0] wdata_q;
  logic        we_q;
  logic        cfg_q;
  logic [1:0]  cplcnt_q;
  // completion timeout: the spec mandates completion-timeout detection in
  // the root complex. With no link partner (or a faulty endpoint) a non-posted
  // read must still terminate the host transaction — all-ones read data is
  // the architected "no device" indication (config vendor id 0xFFFF).
  logic [11:0] timeout_q;
  localparam logic [11:0] CPL_TIMEOUT = 12'd3000;

  assign host_ready_o = (st_q == RC_IDLE);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q <= RC_IDLE;
      addr_q <= 32'd0; wdata_q <= 32'd0; we_q <= 1'b0; cfg_q <= 1'b0; cplcnt_q <= 2'd0;
      timeout_q <= 12'd0;
      tx_data_o <= 32'd0; tx_valid_o <= 1'b0; tx_sop_o <= 1'b0; tx_eop_o <= 1'b0;
      host_rdata_o <= 32'd0; host_rvalid_o <= 1'b0;
    end else begin
      tx_sop_o <= 1'b0;
      tx_eop_o <= 1'b0;
      host_rvalid_o <= 1'b0;
      case (st_q)
        RC_IDLE: begin
          tx_valid_o <= 1'b0;
          if (host_req_i) begin
            addr_q <= host_addr_i;
            wdata_q <= host_wdata_i;
            we_q <= host_we_i;
            cfg_q <= host_cfg_i;
            timeout_q <= 12'd0;
            st_q <= RC_H0;
          end
        end
        RC_H0: begin
          tx_data_o <= {cfg_q ? (we_q ? 8'h44 : 8'h04) : (we_q ? 8'h40 : 8'h00), 14'd0, 10'd1};
          tx_valid_o <= 1'b1;
          tx_sop_o <= 1'b1;
          st_q <= RC_H1;
        end
        RC_H1: begin
          tx_data_o <= 32'h0000_00FF;
          tx_valid_o <= 1'b1;
          st_q <= RC_H2;
        end
        RC_H2: begin
          tx_data_o <= {addr_q[31:2], 2'b00};
          tx_valid_o <= 1'b1;
          if (we_q) st_q <= RC_PAY;
          else begin
            tx_eop_o <= 1'b1;
            st_q <= RC_WAIT;
          end
        end
        RC_PAY: begin
          tx_data_o <= wdata_q;
          tx_valid_o <= 1'b1;
          tx_eop_o <= 1'b1;
          // posted write semantics at the host port: the transaction
          // terminates once the TLP is on the wire. Without this the host
          // interface never answers writes at all and the AXI window bridge
          // wedges waiting for a response (witness evidence: cpu frozen on
          // the first ecam config write in-system). MWr is genuinely posted
          // in PCIe; treating CfgWr0 the same way is the documented leaf
          // simplification -- a write completion would carry no data and,
          // with the tied-off in-system serial seam, could never arrive
          // anyway, so waiting would only add timeout latency.
          host_rvalid_o <= 1'b1;
          st_q <= RC_IDLE;
        end
        RC_WAIT: begin
          tx_valid_o <= 1'b0;
          timeout_q <= timeout_q + 12'd1;
          if (rx_valid_i && rx_sop_i) begin
            cplcnt_q <= 2'd0;
            st_q <= RC_CPL;
          end else if (timeout_q == CPL_TIMEOUT) begin
            // completion timeout: synthesize the all-ones abort response so
            // a missing endpoint cannot wedge the host interconnect
            host_rdata_o <= 32'hFFFF_FFFF;
            host_rvalid_o <= 1'b1;
            st_q <= RC_IDLE;
          end
        end
        RC_CPL: begin
          if (rx_valid_i) begin
            // completion header is 3 dwords; capture the 4th (data)
            if (cplcnt_q == 2'd2) begin
              host_rdata_o <= rx_data_i;
              host_rvalid_o <= 1'b1;
              st_q <= RC_IDLE;
            end else begin
              cplcnt_q <= cplcnt_q + 2'd1;
            end
          end
        end
        default: st_q <= RC_IDLE;
      endcase
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
