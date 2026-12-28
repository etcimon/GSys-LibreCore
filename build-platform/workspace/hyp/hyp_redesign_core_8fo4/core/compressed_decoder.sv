// hyp8 provenance: ADAPTED (sv-timing emit at the 8-FO4 budget)
// Copyright 2018 ETH Zurich and University of Bologna.
// Copyright and related rights are licensed under the Solderpad Hardware
// License, Version 0.51 (the "License"); you may not use this file except in
// compliance with the License.  You may obtain a copy of the License at
// http://solderpad.org/licenses/SHL-0.51. Unless required by applicable law
// or agreed to in writing, software, hardware and materials distributed under
// this License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.                                          //
//
// Author:         Florian Zaruba - zarubaf@iis.ee.ethz.ch
// Engineer:       Sven Stucki - svstucki@student.ethz.ch
//
// Design Name:    Compressed instruction decoder
// Project Name:   zero-riscy
// Language:       SystemVerilog
//
// Description:    Decodes RISC-V compressed instructions into their RV32
//                 equivalent. This module is fully combinatorial.
//
// Modifications (c) 2026 Etienne Cimon: kept fully combinational and
// port-identical; it feeds the hyp8 D1 stage register in id_stage
// (HypCfg.DecodeStages == 3).  The decode is already a two-level
// (quadrant -> funct3) unique case; the residual in->out cone (~21.6
// adjusted FO4, T2) still exceeds the 8-FO4 stage budget -- a flat
// opcode-group one-hot expansion is deferred to the decode-timing rework
// (open item, see notes/decisions.md).
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial


module compressed_decoder #(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty
) (
    // Input instruction coming from fetch stage - FRONTEND
    input  logic [31:0] instr_i,
    // Output instruction in uncompressed format - decoder
    output logic [31:0] instr_o,
    // Input instruction is illegal - decoder
    output logic        illegal_instr_o,
    // Output instruction is macro - decoder
    output logic        is_macro_instr_o,
    // Output instruction is compressed - decoder
    output logic        is_compressed_o,
    // Output instruction is macro - decoder
    output logic        is_zcmt_instr_o
);

  // -------------------
  // Compressed Decoder
  // -------------------
  logic [31:0] ins_c0;
  logic        ill_c0, mac_c0, zcm_c0, cmp_c0;
  always_comb begin : p_cdec_c0
    ins_c0 = instr_i;
    ill_c0 = 1'b0;
    mac_c0 = 1'b0;
    zcm_c0 = 1'b0;
    cmp_c0 = 1'b1;
        unique case (instr_i[15:13])
          riscv::OpcodeC0Addi4spn: begin
            // c.addi4spn -> addi rd', x2, imm
            ins_c0 = {
              2'b0,
              instr_i[10:7],
              instr_i[12:11],
              instr_i[5],
              instr_i[6],
              2'b00,
              5'h02,
              3'b000,
              2'b01,
              instr_i[4:2],
              riscv::OpcodeOpImm
            };
            if (instr_i[12:5] == 8'b0) ill_c0 = 1'b1;
          end

          riscv::OpcodeC0Fld: begin
            if (G6LCCfg.FpPresent) begin
              // c.fld -> fld rd', imm(rs1')
              // CLD: | funct3 | imm[5:3] | rs1' | imm[7:6] | rd' | C0 |
              ins_c0 = {
                4'b0,
                instr_i[6:5],
                instr_i[12:10],
                3'b000,
                2'b01,
                instr_i[9:7],
                3'b011,
                2'b01,
                instr_i[4:2],
                riscv::OpcodeLoadFp
              };
            end else begin
              ill_c0 = 1'b1;
            end
          end

          riscv::OpcodeC0Lw: begin
            // c.lw -> lw rd', imm(rs1')
            ins_c0 = {
              5'b0,
              instr_i[5],
              instr_i[12:10],
              instr_i[6],
              2'b00,
              2'b01,
              instr_i[9:7],
              3'b010,
              2'b01,
              instr_i[4:2],
              riscv::OpcodeLoad
            };
          end

          riscv::OpcodeC0Ld: begin
            // RV64
            //   c.ld -> ld rd', imm(rs1')
            // RV32
            //   c.flw -> flw fprd', imm(rs1')
            if (G6LCCfg.IS_XLEN64) begin
              // CLD: | funct3 | imm[5:3] | rs1' | imm[7:6] | rd' | C0 |
              ins_c0 = {
                4'b0,
                instr_i[6:5],
                instr_i[12:10],
                3'b000,
                2'b01,
                instr_i[9:7],
                3'b011,
                2'b01,
                instr_i[4:2],
                riscv::OpcodeLoad
              };
            end else begin
              if (G6LCCfg.FpPresent) begin
                // CFLW: | funct3 (change to LW) | imm[5:3] | rs1' | imm[2|6] | rd' | C0 |
                ins_c0 = {
                  5'b0,
                  instr_i[5],
                  instr_i[12:10],
                  instr_i[6],
                  2'b00,
                  2'b01,
                  instr_i[9:7],
                  3'b010,
                  2'b01,
                  instr_i[4:2],
                  riscv::OpcodeLoadFp
                };
              end else begin
                ill_c0 = 1'b1;
              end
            end
          end

          riscv::OpcodeC0Zcb: begin
            if (G6LCCfg.RVZCB) begin
              unique case (instr_i[12:10])
                3'b000: begin
                  // c.lbu -> lbu rd', uimm(rs1')
                  ins_c0 = {
                    10'b0,
                    instr_i[5],
                    instr_i[6],
                    2'b01,
                    instr_i[9:7],
                    3'b100,
                    2'b01,
                    instr_i[4:2],
                    riscv::OpcodeLoad
                  };
                end

                3'b001: begin
                  if (instr_i[6]) begin
                    // c.lh -> lh rd', uimm(rs1')
                    ins_c0 = {
                      10'b0,
                      instr_i[5],
                      1'b0,
                      2'b01,
                      instr_i[9:7],
                      3'b001,
                      2'b01,
                      instr_i[4:2],
                      riscv::OpcodeLoad
                    };
                  end else begin
                    // c.lhu -> lhu rd', uimm(rs1')
                    ins_c0 = {
                      10'b0,
                      instr_i[5],
                      1'b0,
                      2'b01,
                      instr_i[9:7],
                      3'b101,
                      2'b01,
                      instr_i[4:2],
                      riscv::OpcodeLoad
                    };
                  end
                end

                3'b010: begin
                  // c.sb -> sb rs2', uimm(rs1')
                  ins_c0 = {
                    7'b0,
                    2'b01,
                    instr_i[4:2],
                    2'b01,
                    instr_i[9:7],
                    3'b000,
                    3'b0,
                    instr_i[5],
                    instr_i[6],
                    riscv::OpcodeStore
                  };
                end

                3'b011: begin
                  // c.sh -> sh rs2', uimm(rs1')
                  ins_c0 = {
                    7'b0,
                    2'b01,
                    instr_i[4:2],
                    2'b01,
                    instr_i[9:7],
                    3'b001,
                    3'b0,
                    instr_i[5],
                    1'b0,
                    riscv::OpcodeStore
                  };
                  if (instr_i[6] == 1'b1) ill_c0 = 1'b1;
                end

                default: begin
                  ill_c0 = 1'b1;
                end
              endcase

            end else begin
              ins_c0 = instr_i;
              ill_c0 = 1'b1;
            end
          end

          riscv::OpcodeC0Fsd: begin
            if (G6LCCfg.FpPresent) begin
              // c.fsd -> fsd rs2', imm(rs1')
              ins_c0 = {
                4'b0,
                instr_i[6:5],
                instr_i[12],
                2'b01,
                instr_i[4:2],
                2'b01,
                instr_i[9:7],
                3'b011,
                instr_i[11:10],
                3'b000,
                riscv::OpcodeStoreFp
              };
            end else begin
              ill_c0 = 1'b1;
            end
          end

          riscv::OpcodeC0Sw: begin
            // c.sw -> sw rs2', imm(rs1')
            ins_c0 = {
              5'b0,
              instr_i[5],
              instr_i[12],
              2'b01,
              instr_i[4:2],
              2'b01,
              instr_i[9:7],
              3'b010,
              instr_i[11:10],
              instr_i[6],
              2'b00,
              riscv::OpcodeStore
            };
          end

          riscv::OpcodeC0Sd: begin
            // RV64
            //   c.sd -> sd rs2', imm(rs1')
            // RV32
            //   c.fsw -> fsw fprs2', imm(rs1')
            if (G6LCCfg.IS_XLEN64) begin
              ins_c0 = {
                4'b0,
                instr_i[6:5],
                instr_i[12],
                2'b01,
                instr_i[4:2],
                2'b01,
                instr_i[9:7],
                3'b011,
                instr_i[11:10],
                3'b000,
                riscv::OpcodeStore
              };
            end else begin
              if (G6LCCfg.FpPresent) begin
                ins_c0 = {
                  5'b0,
                  instr_i[5],
                  instr_i[12],
                  2'b01,
                  instr_i[4:2],
                  2'b01,
                  instr_i[9:7],
                  3'b010,
                  instr_i[11:10],
                  instr_i[6],
                  2'b00,
                  riscv::OpcodeStoreFp
                };
              end else begin
                ill_c0 = 1'b1;
              end
            end
          end

          default: begin
            ill_c0 = 1'b1;
          end
        endcase
  end

  logic [31:0] ins_c1;
  logic        ill_c1, mac_c1, zcm_c1, cmp_c1;
  always_comb begin : p_cdec_c1
    ins_c1 = instr_i;
    ill_c1 = 1'b0;
    mac_c1 = 1'b0;
    zcm_c1 = 1'b0;
    cmp_c1 = 1'b1;
        unique case (instr_i[15:13])
          riscv::OpcodeC1Addi: begin
            // c.addi -> addi rd, rd, nzimm
            // c.nop -> addi 0, 0, 0
            ins_c1 = {
              {6{instr_i[12]}},
              instr_i[12],
              instr_i[6:2],
              instr_i[11:7],
              3'b0,
              instr_i[11:7],
              riscv::OpcodeOpImm
            };
          end


          riscv::OpcodeC1Addiw: begin  // or riscv::OpcodeC1Jal for RV32IC
            if (G6LCCfg.IS_XLEN64) begin
              // c.addiw -> addiw rd, rd, nzimm for RV64IC
              if (instr_i[11:7] != 5'h0) begin  // only valid if the destination is not r0
                ins_c1 = {
                  {6{instr_i[12]}},
                  instr_i[12],
                  instr_i[6:2],
                  instr_i[11:7],
                  3'b0,
                  instr_i[11:7],
                  riscv::OpcodeOpImm32
                };
              end else begin
                ill_c1 = 1'b1;
              end
            end else begin
              // c.jal -> jal x1, imm for RV32IC only
              ins_c1 = {
                instr_i[12],
                instr_i[8],
                instr_i[10:9],
                instr_i[6],
                instr_i[7],
                instr_i[2],
                instr_i[11],
                instr_i[5:3],
                {9{instr_i[12]}},
                5'b1,
                riscv::OpcodeJal
              };



            end
          end

          riscv::OpcodeC1Li: begin
            // c.li -> addi rd, x0, nzimm
            ins_c1 = {
              {6{instr_i[12]}},
              instr_i[12],
              instr_i[6:2],
              5'b0,
              3'b0,
              instr_i[11:7],
              riscv::OpcodeOpImm
            };
          end

          riscv::OpcodeC1LuiAddi16sp: begin
            if ({instr_i[12], instr_i[6:2]} == 6'b0) begin
              if (G6LCCfg.RVZcmop && (instr_i[11:7] != 5'd0) && instr_i[7]) begin
                ins_c1 = 32'h00000013;
              end else begin
                ill_c1 = 1'b1;
              end
            end else if (instr_i[11:7] == 5'h02) begin
              ins_c1 = {
                {3{instr_i[12]}}, instr_i[4:3], instr_i[5], instr_i[2], instr_i[6],
                4'b0, 5'h02, 3'b000, 5'h02, riscv::OpcodeOpImm
              };
            end else begin
              ins_c1 = {{15{instr_i[12]}}, instr_i[6:2], instr_i[11:7], riscv::OpcodeLui};
            end
          end

          riscv::OpcodeC1MiscAlu: begin
            unique case (instr_i[11:10])
              2'b00, 2'b01: begin
                // 00: c.srli -> srli rd, rd, shamt
                // 01: c.srai -> srai rd, rd, shamt
                ins_c1 = {
                  1'b0,
                  instr_i[10],
                  4'b0,
                  instr_i[12],
                  instr_i[6:2],
                  2'b01,
                  instr_i[9:7],
                  3'b101,
                  2'b01,
                  instr_i[9:7],
                  riscv::OpcodeOpImm
                };
              end

              2'b10: begin
                // c.andi -> andi rd, rd, imm
                ins_c1 = {
                  {6{instr_i[12]}},
                  instr_i[12],
                  instr_i[6:2],
                  2'b01,
                  instr_i[9:7],
                  3'b111,
                  2'b01,
                  instr_i[9:7],
                  riscv::OpcodeOpImm
                };
              end

              2'b11: begin
                unique case ({
                  instr_i[12], instr_i[6:5]
                })
                  3'b000: begin
                    // c.sub -> sub rd', rd', rs2'
                    ins_c1 = {
                      2'b01,
                      5'b0,
                      2'b01,
                      instr_i[4:2],
                      2'b01,
                      instr_i[9:7],
                      3'b000,
                      2'b01,
                      instr_i[9:7],
                      riscv::OpcodeOp
                    };
                  end

                  3'b001: begin
                    // c.xor -> xor rd', rd', rs2'
                    ins_c1 = {
                      7'b0,
                      2'b01,
                      instr_i[4:2],
                      2'b01,
                      instr_i[9:7],
                      3'b100,
                      2'b01,
                      instr_i[9:7],
                      riscv::OpcodeOp
                    };
                  end

                  3'b010: begin
                    // c.or  -> or  rd', rd', rs2'
                    ins_c1 = {
                      7'b0,
                      2'b01,
                      instr_i[4:2],
                      2'b01,
                      instr_i[9:7],
                      3'b110,
                      2'b01,
                      instr_i[9:7],
                      riscv::OpcodeOp
                    };
                  end

                  3'b011: begin
                    // c.and -> and rd', rd', rs2'
                    ins_c1 = {
                      7'b0,
                      2'b01,
                      instr_i[4:2],
                      2'b01,
                      instr_i[9:7],
                      3'b111,
                      2'b01,
                      instr_i[9:7],
                      riscv::OpcodeOp
                    };
                  end

                  3'b100: begin
                    if (G6LCCfg.IS_XLEN64) begin
                      // c.subw -> subw rd', rd', rs2'
                      ins_c1 = {
                        2'b01,
                        5'b0,
                        2'b01,
                        instr_i[4:2],
                        2'b01,
                        instr_i[9:7],
                        3'b000,
                        2'b01,
                        instr_i[9:7],
                        riscv::OpcodeOp32
                      };
                    end else begin
                      ill_c1 = 1'b1;
                    end
                  end

                  3'b101: begin
                    if (G6LCCfg.IS_XLEN64) begin
                      // c.addw -> addw rd', rd', rs2'
                      ins_c1 = {
                        2'b00,
                        5'b0,
                        2'b01,
                        instr_i[4:2],
                        2'b01,
                        instr_i[9:7],
                        3'b000,
                        2'b01,
                        instr_i[9:7],
                        riscv::OpcodeOp32
                      };
                    end else begin
                      ill_c1 = 1'b1;
                    end
                  end

                  3'b110: begin
                    if (G6LCCfg.RVZCB) begin
                      // c.mul -> mul rd', rd', rs2'
                      ins_c1 = {
                        6'b0,
                        1'b1,
                        2'b01,
                        instr_i[4:2],
                        2'b01,
                        instr_i[9:7],
                        3'b000,
                        2'b01,
                        instr_i[9:7],
                        riscv::OpcodeOp
                      };
                    end else begin
                      ins_c1 = instr_i;
                      ill_c1 = 1'b1;
                    end
                  end

                  3'b111: begin
                    if (G6LCCfg.RVZCB) begin

                      unique case (instr_i[4:2])
                        3'b000: begin
                          // c.zext.b -> andi rd', rd', 0xff
                          ins_c1 = {
                            4'b0,
                            8'hFF,
                            2'b01,
                            instr_i[9:7],
                            3'b111,
                            2'b01,
                            instr_i[9:7],
                            riscv::OpcodeOpImm
                          };
                        end

                        3'b001: begin
                          if (G6LCCfg.RVB) begin
                            // c.sext.b -> sext.b rd', rd'
                            ins_c1 = {
                              7'h30,
                              5'h4,
                              2'b01,
                              instr_i[9:7],
                              3'b001,
                              2'b01,
                              instr_i[9:7],
                              riscv::OpcodeOpImm
                            };
                          end else ill_c1 = 1'b1;
                        end

                        3'b010: begin
                          if (G6LCCfg.RVB) begin
                            // c.zext.h -> zext.h rd', rd'
                            if (G6LCCfg.IS_XLEN64) begin
                              ins_c1 = {
                                7'h4,
                                5'h0,
                                2'b01,
                                instr_i[9:7],
                                3'b100,
                                2'b01,
                                instr_i[9:7],
                                riscv::OpcodeOp32
                              };
                            end else begin
                              ins_c1 = {
                                7'h4,
                                5'h0,
                                2'b01,
                                instr_i[9:7],
                                3'b100,
                                2'b01,
                                instr_i[9:7],
                                riscv::OpcodeOp
                              };
                            end
                          end else ill_c1 = 1'b1;
                        end

                        3'b011: begin
                          if (G6LCCfg.RVB) begin
                            // c.sext.h -> sext.h rd', rd'
                            ins_c1 = {
                              7'h30,
                              5'h5,
                              2'b01,
                              instr_i[9:7],
                              3'b001,
                              2'b01,
                              instr_i[9:7],
                              riscv::OpcodeOpImm
                            };
                          end else ill_c1 = 1'b1;
                        end

                        3'b100: begin
                          if (G6LCCfg.RVB) begin
                            // c.zext.w -> add.uw
                            if (G6LCCfg.IS_XLEN64) begin
                              ins_c1 = {
                                7'h4,
                                5'h0,
                                2'b01,
                                instr_i[9:7],
                                3'b000,
                                2'b01,
                                instr_i[9:7],
                                riscv::OpcodeOp32
                              };
                            end else begin
                              ill_c1 = 1'b1;
                            end
                          end else ill_c1 = 1'b1;
                        end

                        3'b101: begin
                          // c.not -> xori rd', rd', -1
                          ins_c1 = {
                            12'hFFF,
                            2'b01,
                            instr_i[9:7],
                            3'b100,
                            2'b01,
                            instr_i[9:7],
                            riscv::OpcodeOpImm
                          };
                        end

                        default: begin
                          ins_c1 = instr_i;
                          ill_c1 = 1;
                        end
                      endcase
                    end
                  end
                endcase
              end
            endcase
          end

          riscv::OpcodeC1J: begin
            // 101: c.j   -> jal x0, imm
            ins_c1 = {
              instr_i[12],
              instr_i[8],
              instr_i[10:9],
              instr_i[6],
              instr_i[7],
              instr_i[2],
              instr_i[11],
              instr_i[5:3],
              {9{instr_i[12]}},
              4'b0,
              ~instr_i[15],
              riscv::OpcodeJal
            };
          end

          riscv::OpcodeC1Beqz, riscv::OpcodeC1Bnez: begin
            // 0: c.beqz -> beq rs1', x0, imm
            // 1: c.bnez -> bne rs1', x0, imm
            ins_c1 = {
              {4{instr_i[12]}},
              instr_i[6:5],
              instr_i[2],
              5'b0,
              2'b01,
              instr_i[9:7],
              2'b00,
              instr_i[13],
              instr_i[11:10],
              instr_i[4:3],
              instr_i[12],
              riscv::OpcodeBranch
            };
          end
        endcase
  end

  logic [31:0] ins_c2;
  logic        ill_c2, mac_c2, zcm_c2, cmp_c2;
  always_comb begin : p_cdec_c2
    ins_c2 = instr_i;
    ill_c2 = 1'b0;
    mac_c2 = 1'b0;
    zcm_c2 = 1'b0;
    cmp_c2 = 1'b1;
        unique case (instr_i[15:13])
          riscv::OpcodeC2Slli: begin
            // c.slli -> slli rd, rd, shamt
            ins_c2 = {
              6'b0,
              instr_i[12],
              instr_i[6:2],
              instr_i[11:7],
              3'b001,
              instr_i[11:7],
              riscv::OpcodeOpImm
            };
          end

          riscv::OpcodeC2Fldsp: begin
            if (G6LCCfg.FpPresent) begin
              // c.fldsp -> fld rd, imm(x2)
              ins_c2 = {
                3'b0,
                instr_i[4:2],
                instr_i[12],
                instr_i[6:5],
                3'b000,
                5'h02,
                3'b011,
                instr_i[11:7],
                riscv::OpcodeLoadFp
              };
            end else begin
              ill_c2 = 1'b1;
            end
          end

          riscv::OpcodeC2Lwsp: begin
            // c.lwsp -> lw rd, imm(x2)
            ins_c2 = {
              4'b0,
              instr_i[3:2],
              instr_i[12],
              instr_i[6:4],
              2'b00,
              5'h02,
              3'b010,
              instr_i[11:7],
              riscv::OpcodeLoad
            };
            if (instr_i[11:7] == 5'b0) ill_c2 = 1'b1;
          end

          riscv::OpcodeC2Ldsp: begin
            // RV64
            //   c.ldsp -> ld rd, imm(x2)
            // RV32
            //   c.flwsp -> flw fprd, imm(x2)
            if (G6LCCfg.IS_XLEN64) begin
              ins_c2 = {
                3'b0,
                instr_i[4:2],
                instr_i[12],
                instr_i[6:5],
                3'b000,
                5'h02,
                3'b011,
                instr_i[11:7],
                riscv::OpcodeLoad
              };
              if (instr_i[11:7] == 5'b0) ill_c2 = 1'b1;
            end else begin
              if (G6LCCfg.FpPresent) begin
                ins_c2 = {
                  4'b0,
                  instr_i[3:2],
                  instr_i[12],
                  instr_i[6:4],
                  2'b00,
                  5'h02,
                  3'b010,
                  instr_i[11:7],
                  riscv::OpcodeLoadFp
                };
              end else begin
                ill_c2 = 1'b1;
              end
            end
          end

          riscv::OpcodeC2JalrMvAdd: begin
            if (instr_i[12] == 1'b0) begin
              if (instr_i[6:2] == 5'b0) begin
                ins_c2         = {12'b0, instr_i[11:7], 3'b0, 5'b0, riscv::OpcodeJalr};
                ill_c2 = (instr_i[11:7] == '0);
              end else begin
                ins_c2 = {7'b0, instr_i[6:2], 5'b0, 3'b0, instr_i[11:7], riscv::OpcodeOp};
              end
            end else begin
              if (instr_i[6:2] == 5'b0) begin
                ins_c2 = (instr_i[11:7] == 5'b0)
                          ? 32'h00_10_00_73
                          : {12'b0, instr_i[11:7], 3'b000, 5'b00001, riscv::OpcodeJalr};
              end else begin
                ins_c2 = {7'b0, instr_i[6:2], instr_i[11:7], 3'b0, instr_i[11:7], riscv::OpcodeOp};
              end
            end
          end

          riscv::OpcodeC2Fsdsp: begin
            if (G6LCCfg.FpPresent) begin
              // c.fsdsp -> fsd rs2, imm(x2)
              ins_c2 = {
                3'b0,
                instr_i[9:7],
                instr_i[12],
                instr_i[6:2],
                5'h02,
                3'b011,
                instr_i[11:10],
                3'b000,
                riscv::OpcodeStoreFp
              };
            end else if (G6LCCfg.RVZCMP && (instr_i[12:10] == 3'b110 || instr_i[12:10] == 3'b111 || instr_i[12:10] == 3'b011)) begin
              mac_c2 = 1;
              ins_c2 = instr_i;
            end else if (G6LCCfg.RVZCMT && (instr_i[12:10] == 3'b000))  //jt/jalt instruction
              zcm_c2 = 1'b1;
            else ill_c2 = 1'b1;
          end
          riscv::OpcodeC2Swsp: begin
            // c.swsp -> sw rs2, imm(x2)
            ins_c2 = {
              4'b0,
              instr_i[8:7],
              instr_i[12],
              instr_i[6:2],
              5'h02,
              3'b010,
              instr_i[11:9],
              2'b00,
              riscv::OpcodeStore
            };
          end

          riscv::OpcodeC2Sdsp: begin
            // RV64
            //   c.sdsp -> sd rs2, imm(x2)
            // RV32
            //   c.fswsp -> fsw fprs2, imm(x2)
            if (G6LCCfg.IS_XLEN64) begin
              ins_c2 = {
                3'b0,
                instr_i[9:7],
                instr_i[12],
                instr_i[6:2],
                5'h02,
                3'b011,
                instr_i[11:10],
                3'b000,
                riscv::OpcodeStore
              };
            end else begin
              if (G6LCCfg.FpPresent) begin
                ins_c2 = {
                  4'b0,
                  instr_i[8:7],
                  instr_i[12],
                  instr_i[6:2],
                  5'h02,
                  3'b010,
                  instr_i[11:9],
                  2'b00,
                  riscv::OpcodeStoreFp
                };
              end else begin
                ill_c2 = 1'b1;
              end
            end
          end

          default: begin
            ill_c2 = 1'b1;
          end
        endcase
  end

  logic [31:0] ins_c3;
  logic        ill_c3, mac_c3, zcm_c3, cmp_c3;
  always_comb begin : p_cdec_c3
    ins_c3 = instr_i;
    ill_c3 = 1'b0;
    mac_c3 = 1'b0;
    zcm_c3 = 1'b0;
    cmp_c3 = 1'b1;
        cmp_c3 = 1'b0;
        // E5: G1ba/G1gu mash recover in g6lc_rvc_enc (bit-identical).
        // G1gt any-RVI — MINI-FAIL. Do not re-land.
        // I1: B never rewrites a 32-bit word as a mashed C encoding.
`ifndef G6LC_FETCH_B
        if (g6lc_rvc_enc::mash_c1li(G6LCCfg, instr_i)) begin
          cmp_c3 = 1'b1;
          ins_c3         = g6lc_rvc_enc::expand_c1li(instr_i);
        end else if (g6lc_rvc_enc::mash_cjalr(G6LCCfg, instr_i)) begin
          cmp_c3 = 1'b1;
          ins_c3         = g6lc_rvc_enc::expand_cjalr(instr_i);
        end
`endif
  end

  wire [1:0] q_op = instr_i[1:0];
  wire q_is_c0 = (q_op == riscv::OpcodeC0);
  wire q_is_c1 = (q_op == riscv::OpcodeC1);
  wire q_is_c2 = (q_op == riscv::OpcodeC2);
  wire q_is_c3 = (q_op == 2'b11);
  wire ill_w   = (q_is_c0 & ill_c0) | (q_is_c1 & ill_c1) | (q_is_c2 & ill_c2) | (q_is_c3 & ill_c3);

  assign illegal_instr_o  = ill_w;
  assign is_compressed_o  = q_is_c3 ? cmp_c3 : 1'b1;
  assign is_macro_instr_o = (q_is_c1 & mac_c1) | (q_is_c2 & mac_c2);
  assign is_zcmt_instr_o  = (q_is_c2 & zcm_c2);

  for (genvar bg = 0; bg < 4; bg++) begin : gen_cdec_out_b
    logic s0, s1, s2, s3;
    assign s0 = q_is_c0 & ~ill_c0;
    assign s1 = q_is_c1 & ~ill_c1;
    assign s2 = q_is_c2 & ~ill_c2;
    assign s3 = q_is_c3 & ~ill_c3;
    assign instr_o[bg*8 +: 8] = s0 ? ins_c0[bg*8 +: 8] :
                                s1 ? ins_c1[bg*8 +: 8] :
                                s2 ? ins_c2[bg*8 +: 8] :
                                s3 ? ins_c3[bg*8 +: 8] : instr_i[bg*8 +: 8];
  end
endmodule
