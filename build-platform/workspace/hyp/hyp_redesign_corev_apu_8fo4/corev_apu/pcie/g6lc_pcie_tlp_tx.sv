// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe transaction-layer transmit leaf. Formats TLPs per the base spec
// header layout: fmt/type in dword0 bits [31:24] style fields, length in
// dwords, and the type-specific header dwords. Leaf scope covers the core
// request set the RC/EP roles need: memory read/write 32/64, configuration
// read/write type 0/1, and completions with/without data. Posted writes
// carry payload dwords after the header; all outputs stream at dword
// granularity into the data-link composition.

module g6lc_pcie_tlp_tx (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    // request interface
    input  logic        req_valid_i,
    input  logic [2:0]  req_type_i,    // 0=MRd32 1=MRd64 2=MWr32 3=MWr64 4=CfgRd0 5=CfgWr0 6=CplD
    input  logic [63:0] req_addr_i,
    input  logic [9:0]  req_len_i,     // length in dwords
    input  logic [7:0]  req_tag_i,
    input  logic [15:0] req_rid_i,     // requester/bdf
    input  logic [3:0]  req_first_be_i,
    input  logic [3:0]  req_last_be_i,
    // payload write data stream (for writes/cpld), len dwords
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

  // fmt/type encodings per spec: MRd32 fmt=000 type=00000 -> 8'h00;
  // MRd64 8'h20; MWr32 8'h40; MWr64 8'h60; CfgRd0 8'h04; CfgWr0 8'h44;
  // CplD 8'h4A (fmt 010 type 01010)
  function automatic logic [7:0] fmttype(input logic [2:0] t);
    begin
      case (t)
        3'd0: return 8'h00;
        3'd1: return 8'h20;
        3'd2: return 8'h40;
        3'd3: return 8'h60;
        3'd4: return 8'h04;
        3'd5: return 8'h44;
        default: return 8'h4A;
      endcase
    end
  endfunction

  wire is64 = (req_type_i == 3'd1) || (req_type_i == 3'd3);
  // registered-type view for use after the request is captured
  wire has_data = (type_q == 3'd2) || (type_q == 3'd3) ||
                  (type_q == 3'd5) || (type_q == 3'd6);

  typedef enum logic [2:0] {X_IDLE, X_DW0, X_DW1, X_DW2, X_DW3, X_PAY} xst_e;
  xst_e st_q;
  logic [9:0] paycnt_q;
  logic [2:0] type_q;
  logic [63:0] addr_q;
  logic [9:0] len_q;
  logic [7:0] tag_q;
  logic [15:0] rid_q;
  logic [3:0] fbe_q, lbe_q;
  logic is64_q;

  assign req_ready_o = (st_q == X_IDLE);
  assign pay_ready_o = (st_q == X_PAY) && out_ready_i;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q <= X_IDLE;
      paycnt_q <= 10'd0;
      out_data_o <= 32'd0;
      out_valid_o <= 1'b0;
      out_sop_o <= 1'b0;
      out_eop_o <= 1'b0;
      type_q <= 3'd0; addr_q <= 64'd0; len_q <= 10'd0; tag_q <= 8'd0;
      rid_q <= 16'd0; fbe_q <= 4'd0; lbe_q <= 4'd0; is64_q <= 1'b0;
    end else begin
      out_sop_o <= 1'b0;
      out_eop_o <= 1'b0;
      case (st_q)
        X_IDLE: begin
          out_valid_o <= 1'b0;
          if (req_valid_i) begin
            type_q <= req_type_i;
            addr_q <= req_addr_i;
            len_q <= req_len_i;
            tag_q <= req_tag_i;
            rid_q <= req_rid_i;
            fbe_q <= req_first_be_i;
            lbe_q <= req_last_be_i;
            is64_q <= is64;
            paycnt_q <= 10'd0;
            st_q <= X_DW0;
          end
        end
        X_DW0: begin
          if (out_ready_i) begin
            // dword0: fmt/type[31:24], then TC/attr etc zero, length[9:0]
            out_data_o <= {fmttype(type_q), 14'd0, len_q};
            out_valid_o <= 1'b1;
            out_sop_o <= 1'b1;
            st_q <= X_DW1;
          end
        end
        X_DW1: begin
          if (out_ready_i) begin
            if (type_q == 3'd6) begin
              // completion dword1: completer id + status/byte count simplified
              out_data_o <= {rid_q, 16'd0};
            end else begin
              // requester id + tag + byte enables
              out_data_o <= {rid_q, tag_q, lbe_q, fbe_q};
            end
            out_valid_o <= 1'b1;
            if (type_q == 3'd6) begin
              // completions at leaf: fixed 3-dw header, lower address in dw2
              st_q <= X_DW2;
            end else if (type_q == 3'd4 || type_q == 3'd5) begin
              st_q <= X_DW2;
            end else begin
              st_q <= is64_q ? X_DW2 : X_DW2;
            end
          end
        end
        X_DW2: begin
          if (out_ready_i) begin
            if (type_q == 3'd4 || type_q == 3'd5) begin
              // cfg: dword2 carries ext/reg byte-address fields simplified at leaf
              out_data_o <= {8'd0, addr_q[23:0]};
            end else if (type_q == 3'd6) begin
              out_data_o <= {rid_q, 12'd0, addr_q[6:2], 2'd0}; // lower addr partial, leaf simplification
            end else if (is64_q) begin
              out_data_o <= addr_q[63:32];
            end else begin
              out_data_o <= {addr_q[31:2], 2'b00};
            end
            out_valid_o <= 1'b1;
            if (is64_q && (type_q == 3'd1 || type_q == 3'd3)) st_q <= X_DW3;
            else if (has_data) st_q <= X_PAY;
            else begin
              out_eop_o <= 1'b1;
              st_q <= X_IDLE;
              out_valid_o <= 1'b1;
            end
          end
        end
        X_DW3: begin
          if (out_ready_i) begin
            out_data_o <= {addr_q[31:2], 2'b00};
            out_valid_o <= 1'b1;
            if (has_data) st_q <= X_PAY;
            else begin
              out_eop_o <= 1'b1;
              st_q <= X_IDLE;
            end
          end
        end
        X_PAY: begin
          if (pay_valid_i && out_ready_i) begin
            out_data_o <= pay_data_i;
            out_valid_o <= 1'b1;
            paycnt_q <= paycnt_q + 10'd1;
            if (paycnt_q == len_q - 1) begin
              out_eop_o <= 1'b1;
              st_q <= X_IDLE;
            end
          end else if (!pay_valid_i) begin
            out_valid_o <= 1'b0;
          end
        end
        default: st_q <= X_IDLE;
      endcase
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
