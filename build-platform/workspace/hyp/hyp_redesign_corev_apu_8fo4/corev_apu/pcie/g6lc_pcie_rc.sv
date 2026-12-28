// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe root-complex role leaf (hyp8 8-FO4 redesign: H-PT1 domain split +
// A134 zero-comparator timeout companion + A146 byte-sliced datapath).

module g6lc_pcie_rc (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic        host_req_i,
    input  logic        host_we_i,
    input  logic        host_cfg_i,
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
  rcst_e       st_q;
  logic [31:0] addr_q, wdata_q;
  logic        we_q, cfg_q, tmo_exp_q;
  logic [1:0]  cplcnt_q;
  logic [11:0] timeout_q;
  localparam logic [11:0] CPL_TIMEOUT = 12'd3000;

  assign host_ready_o = (st_q == RC_IDLE);

  wire cap_ev     = (st_q == RC_IDLE) && host_req_i;
  wire cpl_rx_hit = (st_q == RC_WAIT) && rx_valid_i && rx_sop_i;
  wire wait_tmo   = (st_q == RC_WAIT) && !(rx_valid_i && rx_sop_i) && tmo_exp_q;
  wire cpl_data_ev= (st_q == RC_CPL)  && rx_valid_i && (cplcnt_q == 2'd2);

  // Domain 1a: 3-bit RC FSM + 2-bit cplcnt
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni) begin
      st_q     <= RC_IDLE;
      cplcnt_q <= 2'd0;
    end else begin
      if (cpl_rx_hit) cplcnt_q <= 2'd0;
      else if ((st_q == RC_CPL) && rx_valid_i && (cplcnt_q != 2'd2))
        cplcnt_q <= cplcnt_q + 2'd1;

      unique case (st_q)
        RC_IDLE: if (host_req_i)  st_q <= RC_H0;
        RC_H0:                    st_q <= RC_H1;
        RC_H1:                    st_q <= RC_H2;
        RC_H2:                    st_q <= we_q ? RC_PAY : RC_WAIT;
        RC_PAY:                   st_q <= RC_IDLE;
        RC_WAIT: if (rx_valid_i && rx_sop_i) st_q <= RC_CPL;
                 else if (tmo_exp_q)         st_q <= RC_IDLE;
        RC_CPL:  if (cpl_data_ev) st_q <= RC_IDLE;
        default:                  st_q <= RC_IDLE;
      endcase
    end
  end

  // Domain 1b: Registered output strobes & captured request flags
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_strobes
    if (!rst_ni) begin
      we_q          <= 1'b0;
      cfg_q         <= 1'b0;
      tx_valid_o    <= 1'b0;
      tx_sop_o      <= 1'b0;
      tx_eop_o      <= 1'b0;
      host_rvalid_o <= 1'b0;
    end else begin
      tx_sop_o      <= (st_q == RC_H0);
      tx_eop_o      <= ((st_q == RC_H2) && !we_q) || (st_q == RC_PAY);
      host_rvalid_o <= (st_q == RC_PAY) || wait_tmo || cpl_data_ev;
      if ((st_q == RC_H0) || (st_q == RC_H1) || (st_q == RC_H2) || (st_q == RC_PAY))
        tx_valid_o <= 1'b1;
      else if ((st_q == RC_IDLE) || (st_q == RC_WAIT))
        tx_valid_o <= 1'b0;

      if (cap_ev) begin
        we_q  <= host_we_i;
        cfg_q <= host_cfg_i;
      end
    end
  end

  // Domain 2: Completion timeout counter + A134 `tmo_exp_q` companion
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_tmo
    if (!rst_ni) begin
      timeout_q <= 12'd0;
      tmo_exp_q <= 1'b0;
    end else if (cap_ev) begin
      timeout_q <= 12'd0;
      tmo_exp_q <= 1'b0;
    end else if (st_q == RC_WAIT) begin
      timeout_q <= timeout_q + 12'd1;
      tmo_exp_q <= (timeout_q == (CPL_TIMEOUT - 12'd1));
    end
  end

  // Domain 3: Byte-sliced request capture, TX dword mux & host read data
  wire [7:0]  h0_fmt = cfg_q ? (we_q ? 8'h44 : 8'h04) : (we_q ? 8'h40 : 8'h00);
  wire [31:0] h0_dw  = {h0_fmt, 14'd0, 10'd1};
  wire [31:0] h2_dw  = {addr_q[31:2], 2'b00};
  wire is_h0  = (st_q == RC_H0);
  wire is_h1  = (st_q == RC_H1);
  wire is_h2  = (st_q == RC_H2);
  wire is_pay = (st_q == RC_PAY);
  wire tx_d_we = is_h0 || is_h1 || is_h2 || is_pay;

  for (genvar b = 0; b < 4; b++) begin : gen_rc_pay_b
    logic ce_b, tw_b, wt_b, cd_b;
    assign ce_b = cap_ev;
    assign tw_b = tx_d_we;
    assign wt_b = wait_tmo;
    assign cd_b = cpl_data_ev;
    wire [7:0] h1_b  = (b == 0) ? 8'hFF : 8'h00;
    wire [7:0] txd_b = ({8{is_h0}}  & h0_dw[b*8 +: 8]) |
                       ({8{is_h1}}  & h1_b)             |
                       ({8{is_h2}}  & h2_dw[b*8 +: 8]) |
                       ({8{is_pay}} & wdata_q[b*8 +: 8]);
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_req_b
      if (!rst_ni)   begin addr_q[b*8 +: 8] <= 8'd0; wdata_q[b*8 +: 8] <= 8'd0; end
      else if (ce_b) begin addr_q[b*8 +: 8] <= host_addr_i[b*8 +: 8]; wdata_q[b*8 +: 8] <= host_wdata_i[b*8 +: 8]; end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_txd_b
      if (!rst_ni)   tx_data_o[b*8 +: 8] <= 8'd0;
      else if (tw_b) tx_data_o[b*8 +: 8] <= txd_b;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_hrd_b
      if (!rst_ni)   host_rdata_o[b*8 +: 8] <= 8'd0;
      else if (wt_b) host_rdata_o[b*8 +: 8] <= 8'hFF;
      else if (cd_b) host_rdata_o[b*8 +: 8] <= rx_data_i[b*8 +: 8];
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i | rx_eop_i;

endmodule
