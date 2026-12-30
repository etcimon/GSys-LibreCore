// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright (c) 2018 ETH Zurich, University of Bologna
//
// Copyright and related rights are licensed under the Solderpad Hardware
// License, Version 0.51 (the "License"); you may not use this file except in
// compliance with the License.  You may obtain a copy of the License at
// http://solderpad.org/licenses/SHL-0.51. Unless required by applicable law
// or agreed to in writing, software, hardware and materials distributed under
// this License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.

// AXI RISC-V Atomic Operations (AMOs) ALU
// Modified by: Etienne Cimon
module axi_riscv_amos_alu # (
    parameter int unsigned DATA_WIDTH = 0
) (
    input  logic [5:0]              amo_op_i,
    input  logic [DATA_WIDTH-1:0]   amo_operand_a_i,
    input  logic [DATA_WIDTH-1:0]   amo_operand_b_i,
    output logic [DATA_WIDTH-1:0]   amo_result_o
);

    logic [DATA_WIDTH-1:0] add_res, clr_res, set_res, eor_res, cas_res;
    logic                  lt_signed, lt_unsigned;
    logic                  is_swap, is_cmp, is_ld_st;
    logic                  pick_b_minmax;

    assign add_res     = amo_operand_a_i + amo_operand_b_i;
    assign clr_res     = amo_operand_a_i & (~amo_operand_b_i);
    assign set_res     = amo_operand_a_i | amo_operand_b_i;
    assign eor_res     = amo_operand_a_i ^ amo_operand_b_i;
    assign lt_signed   = $signed(amo_operand_a_i) < $signed(amo_operand_b_i);
    assign lt_unsigned = amo_operand_a_i < amo_operand_b_i;

    if (DATA_WIDTH >= 64) begin : gen_cas64
        wire cas_match = (amo_operand_a_i[31:0] == amo_operand_b_i[63:32]);
        assign cas_res = cas_match ? {amo_operand_a_i[DATA_WIDTH-1:32], amo_operand_b_i[31:0]}
                                   : amo_operand_a_i;
    end else begin : gen_cas32
        wire cas_match = (amo_operand_a_i == amo_operand_b_i);
        assign cas_res = cas_match ? amo_operand_b_i : amo_operand_a_i;
    end

    assign is_swap  = (amo_op_i == axi_pkg::ATOP_ATOMICSWAP);
    assign is_cmp   = (amo_op_i == axi_pkg::ATOP_ATOMICCMP);
    assign is_ld_st = (amo_op_i[5:4] == axi_pkg::ATOP_ATOMICLOAD) ||
                      (amo_op_i[5:4] == axi_pkg::ATOP_ATOMICSTORE);

    always_comb begin
        unique case (amo_op_i[2:0])
            axi_pkg::ATOP_SMAX: pick_b_minmax = lt_signed;
            axi_pkg::ATOP_SMIN: pick_b_minmax = ~lt_signed;
            axi_pkg::ATOP_UMAX: pick_b_minmax = lt_unsigned;
            axi_pkg::ATOP_UMIN: pick_b_minmax = ~lt_unsigned;
            default:            pick_b_minmax = 1'b0;
        endcase
    end

    for (genvar gb = 0; gb < (DATA_WIDTH + 7) / 8; gb++) begin : gen_out_byte
        localparam int unsigned LO = gb * 8;
        localparam int unsigned HI = ((LO + 7) < DATA_WIDTH) ? (LO + 7) : (DATA_WIDTH - 1);
        logic [HI:LO] ld_st_byte;
        always_comb begin
            unique case (amo_op_i[2:0])
                axi_pkg::ATOP_ADD: ld_st_byte = add_res[HI:LO];
                axi_pkg::ATOP_CLR: ld_st_byte = clr_res[HI:LO];
                axi_pkg::ATOP_SET: ld_st_byte = set_res[HI:LO];
                axi_pkg::ATOP_EOR: ld_st_byte = eor_res[HI:LO];
                axi_pkg::ATOP_SMAX,
                axi_pkg::ATOP_SMIN,
                axi_pkg::ATOP_UMAX,
                axi_pkg::ATOP_UMIN: ld_st_byte = pick_b_minmax ? amo_operand_b_i[HI:LO]
                                                               : amo_operand_a_i[HI:LO];
                default:           ld_st_byte = '0;
            endcase
        end
        assign amo_result_o[HI:LO] = is_swap  ? amo_operand_b_i[HI:LO] :
                                     is_cmp   ? cas_res[HI:LO] :
                                     is_ld_st ? ld_st_byte :
                                                amo_operand_a_i[HI:LO];
    end

    // Validate parameters.
// pragma translate_off
`ifndef VERILATOR
    initial begin: validate_params
        assert (DATA_WIDTH > 0)
            else $fatal(1, "DATA_WIDTH must be greater than 0!");
    end
`endif
// pragma translate_on

endmodule
