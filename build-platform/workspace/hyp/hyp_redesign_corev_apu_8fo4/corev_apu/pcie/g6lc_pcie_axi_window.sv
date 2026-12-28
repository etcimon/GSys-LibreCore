// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Copyright (c) 2026 Etienne Cimon
//
// g6lc_pcie_axi_window — AXI4 slave bridge for the PCIe host window
// (hyp8 8-FO4 redesign: Rank-0 cycle-exact; simplified size/align predicates
// and 3 isolated always_ff domains, H-PT1 / H-RL3).

module g6lc_pcie_axi_window #(
    parameter integer AxiIdWidth = 4,
    parameter integer AxiUserWidth = 1
) (
    input  logic                    clk_i,
    input  logic                    rst_ni,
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
    output logic                    host_req_o,
    output logic                    host_we_o,
    output logic [27:0]             host_addr_o,
    output logic [31:0]             host_wdata_o,
    input  logic                    host_ready_i,
    input  logic [31:0]             host_rdata_i,
    input  logic                    host_rvalid_i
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

  wire bad_aw = (|aw_len_i) || aw_size_i[2] || (aw_size_i == 3'd3) || (aw_size_i == 3'd0) ||
                (aw_size_i[1] && (|aw_addr_i[1:0])) || (aw_size_i[0] && aw_addr_i[0]);
  wire bad_ar = (|ar_len_i) || ar_size_i[2] || (ar_size_i == 3'd3) || (ar_size_i == 3'd0) ||
                (ar_size_i[1] && (|ar_addr_i[1:0])) || (ar_size_i[0] && ar_addr_i[0]);

  // Acceptable-now qualification + round-robin direction grant. A posted write
  // needs the AW and W beats together; a read needs AR alone. When both are
  // present, alternate so the pair can never deadlock — the previous
  // !ar_valid/!aw_valid cross-coupling wedged W_IDLE forever (PCIe ECAM hang).
  wire req_wr   = aw_valid_i && w_valid_i;
  wire req_rd   = ar_valid_i;
  wire grant_wr = req_wr && (!req_rd || !last_wr_q);
  wire grant_rd = req_rd && (!req_wr || last_wr_q);
  wire take_aw  = (st_q == W_IDLE) && grant_wr;
  wire take_ar  = (st_q == W_IDLE) && grant_rd;
  wire resp_ok  = (we_q && b_ready_i) || (!we_q && r_ready_i);

  assign aw_ready_o   = take_aw;
  assign w_ready_o    = take_aw;
  assign ar_ready_o   = take_ar;

  assign host_req_o   = (st_q == W_ISSUE);
  assign host_we_o    = we_q;
  assign host_addr_o  = addr_q;
  assign host_wdata_o = wdata_q;

  assign b_id_o       = id_q;
  assign b_resp_o     = err_q ? 2'b10 : 2'b00;
  assign b_user_o     = '0;
  assign b_valid_o    = (st_q == W_RESP) && we_q;

  assign r_id_o   = id_q;
  assign r_resp_o = err_q ? 2'b10 : 2'b00;
  for (genvar b = 0; b < 4; b++) begin : gen_rdata_out_b
    logic a2_lo, a2_hi;
    assign a2_lo = !addr_q[2];
    assign a2_hi =  addr_q[2];
    assign r_data_o[b*8 +: 8]      = a2_lo ? rdata_q[b*8 +: 8] : 8'h00;
    assign r_data_o[32 + b*8 +: 8] = a2_hi ? rdata_q[b*8 +: 8] : 8'h00;
  end
  assign r_last_o = 1'b1;
  assign r_user_o = '0;
  assign r_valid_o= (st_q == W_RESP) && !we_q;

  // Domain 1: FSM state
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni) begin
      st_q <= W_IDLE;
    end else begin
      unique case (st_q)
        W_IDLE: begin
          if (take_aw)      st_q <= bad_aw ? W_RESP : W_ISSUE;
          else if (take_ar) st_q <= bad_ar ? W_RESP : W_ISSUE;
        end
        W_ISSUE: if (host_ready_i)  st_q <= W_WAIT;
        W_WAIT:  if (host_rvalid_i) st_q <= W_RESP;
        W_RESP:  if (resp_ok)       st_q <= W_IDLE;
        default: st_q <= W_IDLE;
      endcase
    end
  end

  // Domain 2: Write-once AXI request capture + byte-sliced addr/wdata/rdata (<9 FO4!)
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_req
    if (!rst_ni) begin
      id_q      <= '0;
      we_q      <= 1'b0;
      err_q     <= 1'b0;
      last_wr_q <= 1'b0;
    end else if (take_aw) begin
      id_q      <= aw_id_i;
      we_q      <= 1'b1;
      err_q     <= bad_aw;
      last_wr_q <= 1'b1;
    end else if (take_ar) begin
      id_q      <= ar_id_i;
      we_q      <= 1'b0;
      err_q     <= bad_ar;
      last_wr_q <= 1'b0;
    end else if (st_q == W_IDLE) begin
      err_q     <= 1'b0;
    end
  end

  wire [27:0] aw_a28 = {aw_addr_i[27:2], 2'b00};
  wire [27:0] ar_a28 = {ar_addr_i[27:2], 2'b00};
  for (genvar b = 0; b < 4; b++) begin : gen_win_pay_b
    localparam int ALO = b * 7;
    logic tw_b, tr_b, hr_b, aw2_b;
    assign tw_b  = take_aw;
    assign tr_b  = take_ar;
    assign hr_b  = (st_q == W_WAIT) && host_rvalid_i;
    assign aw2_b = aw_addr_i[2];
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ad_b
      if (!rst_ni)   addr_q[ALO +: 7] <= '0;
      else if (tw_b) addr_q[ALO +: 7] <= aw_a28[ALO +: 7];
      else if (tr_b) addr_q[ALO +: 7] <= ar_a28[ALO +: 7];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_wd_b
      if (!rst_ni)   wdata_q[b*8 +: 8] <= '0;
      else if (tw_b) wdata_q[b*8 +: 8] <= aw2_b ? w_data_i[32 + b*8 +: 8] : w_data_i[b*8 +: 8];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rd_b
      if (!rst_ni)   rdata_q[b*8 +: 8] <= '0;
      else if (hr_b) rdata_q[b*8 +: 8] <= host_rdata_i[b*8 +: 8];
    end
  end

  logic unused;
  assign unused = &{1'b0, w_last_i, w_strb_i, aw_size_i[0], ar_size_i[0]};

endmodule
