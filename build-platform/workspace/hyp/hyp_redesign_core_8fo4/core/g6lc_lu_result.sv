// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// g6lc_lu_result — the load unit's L4 result formation (r81 caller-purpose
// segment): byte realign of the published word by its offset, big-endian
// byte reversal (mbe), sign/zero extension per load operation. Extracted
// verbatim from load_unit.sv so the cone is measured as its own module and
// so a registered publish record (LoadPubStages==2) can feed it from a
// register without touching load_unit's L5 select. Pure combinational.

module g6lc_lu_result
  import g6lc_core_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty
) (
    input  logic [G6LCCfg.XLEN-1:0]              load_rdata,
    input  logic [G6LCCfg.XLEN_ALIGN_BYTES-1:0]  load_addr_offset,
    input  fu_op                                 load_operation,
    input  logic                                 mbe_i,
    output logic [G6LCCfg.XLEN-1:0]              result_o
);
  logic [G6LCCfg.XLEN-1:0] shifted_data;

  // Constant-shift byte mux replaces 64-bit variable `>>` barrel shifter (<20 FO4)
  generate
    if (G6LCCfg.IS_XLEN64) begin : gen_shift64
      wire [63:0] sh_s0 = load_addr_offset[0] ? {8'h00,  load_rdata[63:8]}  : load_rdata;
      wire [63:0] sh_s1 = load_addr_offset[1] ? {16'h00, sh_s0[63:16]}      : sh_s0;
      assign shifted_data = load_addr_offset[2] ? {32'h00, sh_s1[63:32]}    : sh_s1;
    end else begin : gen_shift32
      wire [31:0] sh_s0 = load_addr_offset[0] ? {8'h00,  load_rdata[31:8]}  : load_rdata;
      assign shifted_data = load_addr_offset[1] ? {16'h00, sh_s0[31:16]}    : sh_s0;
    end
  endgenerate

  // The code here is legacy - from the days before G6LC was Big Endian Capable :)
  /*// result mux (leaner code, but more logic stages.
    // can be used instead of the code below (in between //result mux fast) if timing is not so critical)
    always_comb begin
        unique case (ldbuf_rdata.operation)
            LWU:        result_o = shifted_data[31:0];
            LHU:        result_o = shifted_data[15:0];
            LBU:        result_o = shifted_data[7:0];
            LW:         result_o = 64'(signed'(shifted_data[31:0]));
            LH:         result_o = 64'(signed'(shifted_data[15:0]));
            LB:         result_o = 64'(signed'(shifted_data[ 7:0]));
            default:    result_o = shifted_data;
        endcase
    end  */

  /*
  // BIG ENDIAN CAPABLE result mux
  // Can be used instead of the code below (in between "BIG ENDIAN CAPABLE result mux fast" and "end BIG ENDIAN CAPABLE result mux fast") if timing is not so critical.
  // This code has been tested and is functionally identical to "BIG ENDIAN CAPABLE result mux fast", and while commented out it still aids in the readability of load_unit.sv.
  always_comb begin
      unique case (ldbuf_rdata.operation)
          LWU:        result_o = 64'(unsigned'(mbe_i ? {<<8{shifted_data[31:0]}} : shifted_data[31:0]));
          LHU:        result_o = 64'(unsigned'(mbe_i ? {<<8{shifted_data[15:0]}} : shifted_data[15:0]));
          LBU:        result_o = 64'(unsigned'(shifted_data[7:0]));
          LW:         result_o = 64'(signed'(mbe_i ? {<<8{shifted_data[31:0]}} : shifted_data[31:0]));
          LH:         result_o = 64'(signed'(mbe_i ? {<<8{shifted_data[15:0]}} : shifted_data[15:0]));
          LB:         result_o = 64'(signed'(shifted_data[ 7:0]));
          default:    result_o = mbe_i ? {<<8{shifted_data}} : shifted_data;
      endcase
  end
  */

  // Single-label unique case (log2 exclusive_case_mux) + 2-hop wire mux (<20 FO4)
  localparam int unsigned NB_LU = G6LCCfg.XLEN / 8;
  logic [NB_LU-1:0] rdata_sign_bits;
  logic rdata_sign_bit;
  logic [7:0] op_fmt;
  // op_fmt = {is_op_b, is_op_h, is_op_w, is_mbe_w, is_signed, is_fp_signed, add3_op, add1_op}
  always_comb begin : p_lu_op_fmt
    unique case (load_operation)
      g6lc_core_pkg::LB:        op_fmt = 8'b1000_1000;
      g6lc_core_pkg::HLV_B:     op_fmt = 8'b1000_1000;
      g6lc_core_pkg::LBU:       op_fmt = 8'b1000_0000;
      g6lc_core_pkg::HLV_BU:    op_fmt = 8'b1000_0000;
      g6lc_core_pkg::FLB:       op_fmt = {G6LCCfg.FpPresent, 3'b000, 1'b0, G6LCCfg.FpPresent, 2'b00};
      g6lc_core_pkg::LH:        op_fmt = 8'b0100_1001;
      g6lc_core_pkg::HLV_H:     op_fmt = 8'b0100_1001;
      g6lc_core_pkg::LHU:       op_fmt = 8'b0100_0000;
      g6lc_core_pkg::HLV_HU:    op_fmt = 8'b0100_0000;
      g6lc_core_pkg::HLVX_HU:   op_fmt = 8'b0100_0000;
      g6lc_core_pkg::FLH:       op_fmt = {1'b0, G6LCCfg.FpPresent, 2'b00, 1'b0, G6LCCfg.FpPresent, 2'b01};
      g6lc_core_pkg::LW:        op_fmt = {2'b00, 2'b11, 2'b10, G6LCCfg.IS_XLEN64, 1'b0};
      g6lc_core_pkg::HLV_W:     op_fmt = {2'b00, 2'b11, 2'b10, G6LCCfg.IS_XLEN64, 1'b0};
      g6lc_core_pkg::LWU:       op_fmt = 8'b0011_0000;
      g6lc_core_pkg::HLV_WU:    op_fmt = 8'b0011_0000;
      g6lc_core_pkg::HLVX_WU:   op_fmt = 8'b0011_0000;
      g6lc_core_pkg::FLW:       op_fmt = {2'b00, {2{G6LCCfg.FpPresent}}, 1'b0, G6LCCfg.FpPresent, G6LCCfg.IS_XLEN64, 1'b0};
      g6lc_core_pkg::AMO_LRW:   op_fmt = 8'b0001_0000;
      g6lc_core_pkg::AMO_SCW:   op_fmt = 8'b0001_0000;
      g6lc_core_pkg::AMO_SWAPW: op_fmt = 8'b0001_0000;
      g6lc_core_pkg::AMO_ADDW:  op_fmt = 8'b0001_0000;
      g6lc_core_pkg::AMO_ANDW:  op_fmt = 8'b0001_0000;
      g6lc_core_pkg::AMO_ORW:   op_fmt = 8'b0001_0000;
      g6lc_core_pkg::AMO_XORW:  op_fmt = 8'b0001_0000;
      g6lc_core_pkg::AMO_MAXW:  op_fmt = 8'b0001_0000;
      g6lc_core_pkg::AMO_MAXWU: op_fmt = 8'b0001_0000;
      g6lc_core_pkg::AMO_MINW:  op_fmt = 8'b0001_0000;
      g6lc_core_pkg::AMO_MINWU: op_fmt = 8'b0001_0000;
      default:                  op_fmt = 8'b0000_0000;
    endcase
  end

  logic [NB_LU-1:0] sbit_p0, sbit_p1, sbit_p3;
  for (genvar i = 0; i < NB_LU; i++) begin : gen_sign_bits
    assign rdata_sign_bits[i] = load_rdata[(i+1)*8-1];
    assign sbit_p0[i]         = load_rdata[(i+1)*8-1];
    assign sbit_p1[i]         = load_rdata[(((i+1) % NB_LU)+1)*8-1];
    assign sbit_p3[i]         = load_rdata[(((i+3) % NB_LU)+1)*8-1];
  end
  wire chosen_sbit = (!mbe_i & op_fmt[1]) ? sbit_p3[load_addr_offset] :
                     ((!mbe_i & op_fmt[0]) ? sbit_p1[load_addr_offset] : sbit_p0[load_addr_offset]);
  assign rdata_sign_bit = (op_fmt[3] & chosen_sbit) | (G6LCCfg.FpPresent & op_fmt[2]);

  logic [G6LCCfg.XLEN-1:0] d_swapped;
  for (genvar b = 0; b < NB_LU; b++) begin : gen_d_swap_bytes
    assign d_swapped[8*b +: 8] = shifted_data[8*(NB_LU - 1 - b) +: 8];
  end
  wire [15:0] h_val = mbe_i ? {shifted_data[7:0], shifted_data[15:8]} : shifted_data[15:0];
  wire [31:0] w_val = mbe_i ? {shifted_data[7:0], shifted_data[15:8], shifted_data[23:16], shifted_data[31:24]}
                            : shifted_data[31:0];

  always_comb begin : p_lu_res_mux
    unique casez (op_fmt[7:4])
      4'b1???: result_o = {{G6LCCfg.XLEN - 8{rdata_sign_bit}},  shifted_data[7:0]};
      4'b01??: result_o = {{G6LCCfg.XLEN - 16{rdata_sign_bit}}, h_val};
      4'b001?: result_o = {{G6LCCfg.XLEN - 32{rdata_sign_bit}}, w_val};
      4'b0001: result_o = mbe_i ? {shifted_data[G6LCCfg.XLEN-1:32], w_val} : shifted_data;
      default: result_o = mbe_i ? d_swapped : shifted_data;
    endcase
  end
  // end BIG ENDIAN CAPABLE result mux fast

  ///////////////////////////////////////////////////////
  // assertions

endmodule
