// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// Policy-bound model control seam, not a qualified native/software PMEM ABI.
// Authorization comes from the transaction's protection-domain provider, never
// AXI PROT alone or a key written by the requester. All ports share clk_i.
module g6lc_storamic_checkpoint_service #(
  parameter logic [63:0] BaseAddr = 0,
  parameter type req_t = g6lc_storamic_pkg::axil_req_t,
  parameter type resp_t = g6lc_storamic_pkg::axil_resp_t
) (
  input logic clk_i, rst_ni,
  input req_t req_i,
  output resp_t resp_o,
  input logic service_enable_i, command_admit_i, aw_authorized_i, ar_authorized_i,
  input logic [31:0] policy_epoch_i,
  output logic command_valid_o, command_restore_o, command_authorized_o,
  output logic [31:0] command_cookie_o,
  input logic command_ready_i,
  input logic result_valid_i,
  input logic [31:0] result_cookie_i,
  input g6lc_storamic_pkg::checkpoint_result_e result_i,
  output logic result_ready_o,
  input logic initialized_i, busy_i, recovery_locked_i,
  input logic metadata_ok_i, protection_ok_i, checkpoint_valid_i,
  input logic [63:0] checkpoint_generation_i,
  output logic issue_event_o, refuse_event_o, revoke_event_o, policy_hold_o
);
  import g6lc_storamic_pkg::*;
  localparam logic [1:0] RespOkay = 2'b00;
  localparam bit ConfigLegal = BaseAddr[1:0] == 0 &&
                               BaseAddr <= 64'hFFFF_FFFF_FFFF_FFDB;
  localparam logic [63:0] A_CMD0 = BaseAddr;
  localparam logic [63:0] A_CMD1 = BaseAddr + 64'h04;
  localparam logic [63:0] A_ACK  = BaseAddr + 64'h08;
  localparam logic [63:0] A_STAT = BaseAddr + 64'h10;
  localparam logic [63:0] A_RCOK = BaseAddr + 64'h14;
  localparam logic [63:0] A_RRES = BaseAddr + 64'h18;
  localparam logic [63:0] A_GLO  = BaseAddr + 64'h20;
  localparam logic [63:0] A_GHI  = BaseAddr + 64'h24;

  logic aw_q, w_q, b_q, r_q, aw_auth_q, aw_revoked_q, cmd_q, cmd_restore_q, cmd_revoked_q;
  logic aw_is_cmd0_q, aw_is_cmd1_q, aw_is_ack_q;
  logic [31:0] aw_epoch_q, w_data_q, cmd_cookie_q, cmd_epoch_q, read_data_q;
  logic [3:0] w_strb_q;
  logic [1:0] b_resp_q, r_resp_q;
  logic generation_valid_q, generation_revoked_q;
  logic [63:0] generation_q;
  logic [31:0] generation_epoch_q;
  logic aw_command_admit_q;
  logic write_allowed, read_allowed;

  // H-PT3 16-bit chunked equality helper (eliminates 64-bit serial compares).
  function automatic logic eq64_c(input logic [63:0] x, input logic [63:0] y);
    return (x[15:0]  == y[15:0])  && (x[31:16] == y[31:16]) &&
           (x[47:32] == y[47:32]) && (x[63:48] == y[63:48]);
  endfunction
  function automatic logic eq32_c(input logic [31:0] x, input logic [31:0] y);
    return (x[15:0] == y[15:0]) && (x[31:16] == y[31:16]);
  endfunction

  wire aw_ep_eq  = eq32_c(aw_epoch_q, policy_epoch_i);
  wire cmd_ep_eq = eq32_c(cmd_epoch_q, policy_epoch_i);
  wire gen_ep_eq = eq32_c(generation_epoch_q, policy_epoch_i);
  wire cookie_eq = eq32_c(result_cookie_i, w_data_q);

  assign policy_hold_o = aw_q || w_q || b_q || r_q || cmd_q ||
                         busy_i || result_valid_i || result_ready_o;
  assign write_allowed = ConfigLegal && service_enable_i && aw_auth_q &&
                         !aw_revoked_q && aw_ep_eq && (&w_strb_q);
  assign read_allowed  = ConfigLegal && service_enable_i && ar_authorized_i;
  assign command_valid_o      = cmd_q;
  assign command_cookie_o     = cmd_cookie_q;
  assign command_restore_o    = cmd_restore_q;
  assign command_authorized_o = service_enable_i && !cmd_revoked_q && cmd_ep_eq;

  wire aw_rdy_w = !aw_q && !b_q;
  wire w_rdy_w  = !w_q  && !b_q;
  wire ar_rdy_w = !r_q;

  always_comb begin : p_resp
    resp_o          = '0;
    resp_o.aw_ready = aw_rdy_w;
    resp_o.w_ready  = w_rdy_w;
    resp_o.b_valid  = b_q;
    resp_o.b.resp   = b_resp_q;
    resp_o.ar_ready = ar_rdy_w;
    resp_o.r_valid  = r_q;
    resp_o.r.data   = read_data_q;
    resp_o.r.resp   = r_resp_q;
  end

  // pragma translate_off
  initial begin
    if (!ConfigLegal || $bits(req_i.aw.addr) > 64 || $bits(req_i.ar.addr) > 64 ||
        $bits(req_i.w.data) != 32 || $bits(req_i.w.strb) != 4)
      $fatal(1, "STORAMIC_CHECKPOINT_SERVICE_CONFIG");
  end
  // pragma translate_on

  // Pre-decode AW target at AW acceptance (A136: saves storing 64-bit aw_addr_q and
  // removes all three 64-bit comparators from the write-execute cycle!).
  wire [63:0] aw_a64 = 64'(req_i.aw.addr);
  wire [63:0] ar_a64 = 64'(req_i.ar.addr);
  wire aw_hs   = aw_rdy_w && req_i.aw_valid;
  wire w_hs    = w_rdy_w  && req_i.w_valid;
  wire ar_hs   = ar_rdy_w && req_i.ar_valid;
  wire wr_exec = aw_q && w_q && !b_q;

  wire wr_cmd_hit = wr_exec && write_allowed && (aw_is_cmd0_q || aw_is_cmd1_q);
  wire wr_cmd_ok  = wr_cmd_hit && aw_command_admit_q && !cmd_q && command_ready_i && !result_valid_i;
  wire wr_ack_hit = wr_exec && write_allowed && aw_is_ack_q;
  wire wr_ack_ok  = wr_ack_hit && result_valid_i && cookie_eq;
  wire wr_ok_any  = wr_cmd_ok || wr_ack_ok;

  wire ar_is_stat = eq64_c(ar_a64, A_STAT);
  wire ar_is_rcok = eq64_c(ar_a64, A_RCOK);
  wire ar_is_rres = eq64_c(ar_a64, A_RRES);
  wire ar_is_glo  = eq64_c(ar_a64, A_GLO);
  wire ar_is_ghi  = eq64_c(ar_a64, A_GHI);
  wire gen_hi_ok  = generation_valid_q && !generation_revoked_q && gen_ep_eq;
  wire ar_ok_any  = read_allowed && (ar_is_stat || ar_is_rcok || ar_is_rres || ar_is_glo || (ar_is_ghi && gen_hi_ok));

  wire [31:0] ar_rdata_mux =
      ar_is_stat ? {24'd0, checkpoint_valid_i, protection_ok_i, metadata_ok_i, initialized_i,
                    recovery_locked_i, busy_i, result_valid_i, command_admit_i && command_ready_i && !cmd_q} :
      ar_is_rcok ? result_cookie_i :
      ar_is_rres ? 32'(result_i) :
      ar_is_glo  ? checkpoint_generation_i[31:0] :
      (ar_is_ghi && gen_hi_ok) ? generation_q[63:32] : 32'd0;

  // H-PT1 Domain 1: AW/W/B write channel
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_wr_ch
    if (!rst_ni) begin
      aw_q <= 1'b0; w_q <= 1'b0; b_q <= 1'b0;
      aw_auth_q <= 1'b0; aw_revoked_q <= 1'b0; aw_command_admit_q <= 1'b0;
      aw_is_cmd0_q <= 1'b0; aw_is_cmd1_q <= 1'b0; aw_is_ack_q <= 1'b0;
      aw_epoch_q <= '0; w_data_q <= '0; w_strb_q <= '0; b_resp_q <= '0;
      result_ready_o <= 1'b0;
    end else begin
      result_ready_o <= wr_ack_ok;
      if (aw_hs) begin
        aw_q               <= 1'b1;
        aw_is_cmd0_q       <= eq64_c(aw_a64, A_CMD0);
        aw_is_cmd1_q       <= eq64_c(aw_a64, A_CMD1);
        aw_is_ack_q        <= eq64_c(aw_a64, A_ACK);
        aw_auth_q          <= aw_authorized_i && service_enable_i;
        aw_command_admit_q <= command_admit_i;
        aw_epoch_q         <= policy_epoch_i;
        aw_revoked_q       <= 1'b0;
      end else if (aw_q && (!aw_ep_eq || !service_enable_i)) begin
        aw_revoked_q <= 1'b1;
      end
      if (w_hs) begin
        w_q <= 1'b1; w_data_q <= req_i.w.data; w_strb_q <= req_i.w.strb;
      end
      if (b_q && req_i.b_ready) b_q <= 1'b0;
      if (wr_exec) begin
        aw_q <= 1'b0; w_q <= 1'b0; b_q <= 1'b1;
        b_resp_q <= wr_ok_any ? RespOkay : RespSlvErr;
      end
    end
  end

  // H-PT1 Domain 2: Command offer & events
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_cmd_ch
    if (!rst_ni) begin
      cmd_q <= 1'b0; cmd_restore_q <= 1'b0; cmd_revoked_q <= 1'b0;
      cmd_cookie_q <= '0; cmd_epoch_q <= '0;
      issue_event_o <= 1'b0; refuse_event_o <= 1'b0; revoke_event_o <= 1'b0;
    end else begin
      issue_event_o  <= cmd_q && command_ready_i && command_authorized_o;
      revoke_event_o <= cmd_q && (!cmd_ep_eq || !service_enable_i) && !cmd_revoked_q;
      refuse_event_o <= (wr_exec && !wr_ok_any) || (ar_hs && !ar_ok_any);
      if (cmd_q && (!cmd_ep_eq || !service_enable_i)) cmd_revoked_q <= 1'b1;
      if (cmd_q && command_ready_i) cmd_q <= 1'b0;
      if (wr_cmd_ok) begin
        cmd_q         <= 1'b1;
        cmd_restore_q <= aw_is_cmd1_q;
        cmd_cookie_q  <= w_data_q;
        cmd_epoch_q   <= aw_epoch_q;
        cmd_revoked_q <= 1'b0;
      end
    end
  end

  // H-PT1 Domain 3: AR/R read channel + generation snapshot
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rd_ch
    if (!rst_ni) begin
      r_q <= 1'b0; r_resp_q <= '0; read_data_q <= '0;
      generation_valid_q <= 1'b0; generation_revoked_q <= 1'b0;
      generation_q <= '0; generation_epoch_q <= '0;
    end else begin
      if (generation_valid_q && (!gen_ep_eq || !service_enable_i))
        generation_revoked_q <= 1'b1;
      if (r_q && req_i.r_ready) r_q <= 1'b0;
      if (ar_hs) begin
        r_q         <= 1'b1;
        r_resp_q    <= ar_ok_any ? RespOkay : RespSlvErr;
        read_data_q <= ar_ok_any ? ar_rdata_mux : 32'd0;
        if (read_allowed && ar_is_glo) begin
          generation_q         <= checkpoint_generation_i;
          generation_valid_q   <= 1'b1;
          generation_epoch_q   <= policy_epoch_i;
          generation_revoked_q <= 1'b0;
        end
      end
    end
  end
endmodule
