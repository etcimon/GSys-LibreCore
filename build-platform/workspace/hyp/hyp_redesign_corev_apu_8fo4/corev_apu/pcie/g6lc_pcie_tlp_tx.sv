// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe transaction-layer transmit leaf (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Precomputes fmttype_q, has_data_q, is_cfg_q, is_cpl_q, len_m1_q at X_IDLE
// capture and isolates 4 independent always_ff domains (H-PT1 / A134).

module g6lc_pcie_tlp_tx (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic        req_valid_i,
    input  logic [2:0]  req_type_i,
    input  logic [63:0] req_addr_i,
    input  logic [9:0]  req_len_i,
    input  logic [7:0]  req_tag_i,
    input  logic [15:0] req_rid_i,
    input  logic [3:0]  req_first_be_i,
    input  logic [3:0]  req_last_be_i,

    input  logic [31:0] pay_data_i,
    input  logic        pay_valid_i,
    output logic        pay_ready_o,
    output logic        req_ready_o,

    output logic [31:0] out_data_o,
    output logic        out_valid_o,
    output logic        out_sop_o,
    output logic        out_eop_o,
    input  logic        out_ready_i
);

  typedef enum logic [2:0] {X_IDLE, X_DW0, X_DW1, X_DW2, X_DW3, X_PAY} xst_e;
  xst_e st_q;

  logic [9:0]  paycnt_q;
  logic [7:0]  fmttype_q;
  logic [63:0] addr_q;
  logic [9:0]  len_q;
  logic [9:0]  len_m1_q;
  logic [7:0]  tag_q;
  logic [15:0] rid_q;
  logic [3:0]  fbe_q, lbe_q;
  logic        is64_q, has_data_q, is_cfg_q, is_cpl_q;

  assign req_ready_o = (st_q == X_IDLE);
  assign pay_ready_o = (st_q == X_PAY) && out_ready_i;

  logic [7:0] req_fmttype_w;
  always_comb begin
    case (req_type_i)
      3'd0:    req_fmttype_w = 8'h00;
      3'd1:    req_fmttype_w = 8'h20;
      3'd2:    req_fmttype_w = 8'h40;
      3'd3:    req_fmttype_w = 8'h60;
      3'd4:    req_fmttype_w = 8'h04;
      3'd5:    req_fmttype_w = 8'h44;
      default: req_fmttype_w = 8'h4A;
    endcase
  end

  wire req_is64_w     = (req_type_i == 3'd1) || (req_type_i == 3'd3);
  wire req_has_data_w = (req_type_i == 3'd2) || (req_type_i == 3'd3) ||
                        (req_type_i == 3'd5) || (req_type_i == 3'd6);
  wire req_is_cfg_w   = (req_type_i == 3'd4) || (req_type_i == 3'd5);
  wire req_is_cpl_w   = (req_type_i == 3'd6);

  wire ev_cap  = (st_q == X_IDLE) && req_valid_i;
  wire ev_pay  = (st_q == X_PAY)  && pay_valid_i && out_ready_i;
  wire pay_end = (paycnt_q == len_m1_q);

  // Domain 1: FSM state
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni) begin
      st_q <= X_IDLE;
    end else begin
      unique case (st_q)
        X_IDLE: if (req_valid_i) st_q <= X_DW0;
        X_DW0:  if (out_ready_i) st_q <= X_DW1;
        X_DW1:  if (out_ready_i) st_q <= X_DW2;
        X_DW2:  if (out_ready_i) st_q <= is64_q ? X_DW3 : (has_data_q ? X_PAY : X_IDLE);
        X_DW3:  if (out_ready_i) st_q <= has_data_q ? X_PAY : X_IDLE;
        X_PAY:  if (pay_valid_i && out_ready_i && pay_end) st_q <= X_IDLE;
        default: st_q <= X_IDLE;
      endcase
    end
  end

  // Domain 2: Write-once request metadata
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_req_meta
    if (!rst_ni) begin
      fmttype_q  <= 8'd0;
      addr_q     <= 64'd0;
      len_q      <= 10'd0;
      len_m1_q   <= 10'd0;
      tag_q      <= 8'd0;
      rid_q      <= 16'd0;
      fbe_q      <= 4'd0;
      lbe_q      <= 4'd0;
      is64_q     <= 1'b0;
      has_data_q <= 1'b0;
      is_cfg_q   <= 1'b0;
      is_cpl_q   <= 1'b0;
    end else if (ev_cap) begin
      fmttype_q  <= req_fmttype_w;
      addr_q     <= req_addr_i;
      len_q      <= req_len_i;
      len_m1_q   <= req_len_i - 10'd1;
      tag_q      <= req_tag_i;
      rid_q      <= req_rid_i;
      fbe_q      <= req_first_be_i;
      lbe_q      <= req_last_be_i;
      is64_q     <= req_is64_w;
      has_data_q <= req_has_data_w;
      is_cfg_q   <= req_is_cfg_w;
      is_cpl_q   <= req_is_cpl_w;
    end
  end

  // Domain 3: Payload dword counter
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_paycnt
    if (!rst_ni)      paycnt_q <= 10'd0;
    else if (ev_cap)  paycnt_q <= 10'd0;
    else if (ev_pay)  paycnt_q <= paycnt_q + 10'd1;
  end

  // Domain 4: Output dword stream
  wire [31:0] dw1_word = is_cpl_q ? {rid_q, 16'd0} : {rid_q, tag_q, lbe_q, fbe_q};
  wire [31:0] dw2_word = is_cfg_q ? {8'd0, addr_q[23:0]} :
                         is_cpl_q ? {rid_q, 12'd0, addr_q[6:2], 2'd0} :
                         is64_q   ? addr_q[63:32] : {addr_q[31:2], 2'b00};

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_out
    if (!rst_ni) begin
      out_data_o  <= 32'd0;
      out_valid_o <= 1'b0;
      out_sop_o   <= 1'b0;
      out_eop_o   <= 1'b0;
    end else begin
      out_sop_o <= 1'b0;
      out_eop_o <= 1'b0;
      case (st_q)
        X_IDLE: out_valid_o <= 1'b0;
        X_DW0: if (out_ready_i) begin
          out_data_o  <= {fmttype_q, 14'd0, len_q};
          out_valid_o <= 1'b1;
          out_sop_o   <= 1'b1;
        end
        X_DW1: if (out_ready_i) begin
          out_data_o  <= dw1_word;
          out_valid_o <= 1'b1;
        end
        X_DW2: if (out_ready_i) begin
          out_data_o  <= dw2_word;
          out_valid_o <= 1'b1;
          if (!is64_q && !has_data_q) out_eop_o <= 1'b1;
        end
        X_DW3: if (out_ready_i) begin
          out_data_o  <= {addr_q[31:2], 2'b00};
          out_valid_o <= 1'b1;
          if (!has_data_q) out_eop_o <= 1'b1;
        end
        X_PAY: begin
          if (pay_valid_i && out_ready_i) begin
            out_data_o  <= pay_data_i;
            out_valid_o <= 1'b1;
            if (pay_end) out_eop_o <= 1'b1;
          end else if (!pay_valid_i) begin
            out_valid_o <= 1'b0;
          end
        end
        default: ;
      endcase
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
