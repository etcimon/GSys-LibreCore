// Copyright 2020 Thales DIS design services SAS
//
// Licensed under the Solderpad Hardware Licence, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.0
// You may obtain a copy of the License at https://solderpad.org/licenses/
//
// Original Author: Jean-Roch COULON - Thales
// Modified by: Etienne Cimon (void-cast read_symbol; Verilator IGNOREDRETURN)
//
`ifndef READ_SYMBOL_T
`define READ_SYMBOL_T
import "DPI-C" function byte read_symbol (input string symbol_name, inout longint unsigned address);
`endif

`ifndef READ_ELF_T
`define READ_ELF_T
import "DPI-C" function void read_elf(input string filename);
import "DPI-C" function byte get_section(output longint address, output longint len);
import "DPI-C" context function void read_section_sv(input longint address, inout byte buffer[]);
`endif


module rvfi_tracer #(
  parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
  parameter type rvfi_instr_t = logic,
  parameter type rvfi_csr_t = logic,
  //
  parameter logic [7:0] HART_ID      = '0,
  parameter int unsigned DEBUG_START = 0,
  parameter int unsigned DEBUG_STOP  = 0
)(
  input logic                           clk_i,
  input logic                           rst_ni,
  input rvfi_instr_t[G6LCCfg.NrCommitPorts-1:0] rvfi_i,
  input rvfi_csr_t                      rvfi_csr_i,
  // SMT: hart of each retired instruction (0 when NrHarts == 1), printed as `core <h>:`
  input logic [G6LCCfg.NrCommitPorts-1:0][7:0] rvfi_hart_i,
  output logic[31:0]                    end_of_test_o
);

  longint unsigned TOHOST_ADDR;
  string binary;
  int f;
  int unsigned SIM_FINISH;
  // +rvfi_notrace: keep the tohost / end-of-test detection but skip the per-instruction
  // trace writes (3-6 $fwrite per retired instruction, i.e. ~100 GB and a sizeable share
  // of the host time over a kernel-boot-length run). Default: tracing on (unchanged).
  bit trace_en;
  // +rvfi_cycle_stamp: append " @<cycle>" to each "core" line so a retirement
  // named by the program-order oracle (rvfi_memcheck.py, retire index) maps to
  // a cycle for an FST window. Opt-in: the default line stays spike-dasm-exact.
  bit cycle_stamp;
  // +rvfi_trace_lo=<n> +rvfi_trace_hi=<n>: confine per-instruction trace writes to
  // a cycle window, so a Linux-boot-length run can be traced only around an anomaly
  // (e.g. a userspace crash at ~318M cycles) instead of producing ~100 GB and the
  // host-time share of writing it. lo without hi traces to end of run.
  bit trace_win;
  longint unsigned trace_lo, trace_hi;
  initial begin
    TOHOST_ADDR = '0;
    trace_en = !$test$plusargs("rvfi_notrace");
    cycle_stamp = $test$plusargs("rvfi_cycle_stamp");
    trace_win = $value$plusargs("rvfi_trace_lo=%d", trace_lo);
    if (!$value$plusargs("rvfi_trace_hi=%d", trace_hi)) trace_hi = {64{1'b1}};
    f = $fopen($sformatf("trace_rvfi_hart_%h.dasm", HART_ID), "w");
    // Default 40M: rv64ui-v-* vm_boot page-table memset on WT-dcache configs
    // needs ~12–18M cycles (run-to-run variance); the historical 2M default
    // times out a correct run (tohost=0x7fffffff). Override with +time_out=<N>
    // when a tighter bound is wanted (directed unit tests, hang diagnosis).
    if (!$value$plusargs("time_out=%d", SIM_FINISH)) SIM_FINISH = 40000000;
    if (!$value$plusargs("tohost_addr=%h", TOHOST_ADDR)) TOHOST_ADDR = '0;
    if (TOHOST_ADDR == '0) begin
        if (!$value$plusargs("elf_file=%s", binary)) binary = "";
        if (binary != "") begin
            read_elf(binary);
            void'(read_symbol("tohost", TOHOST_ADDR));
        end
        $display("*** [rvf_tracer] INFO: Loading binary : %s", binary);
        $display("*** [rvf_tracer] INFO: tohost_addr: %h", TOHOST_ADDR);
        if (TOHOST_ADDR == '0) begin
            $display("*** [rvf_tracer] WARNING: No valid address of 'tohost' (tohost == 0x%h), termination possible only by timeout or Ctrl-C!\n", TOHOST_ADDR);
            $fwrite(f, "*** [rvfi_tracer] WARNING No valid address of 'tohost' (tohost == 0x%h), termination possible only by timeout or Ctrl-C!\n", TOHOST_ADDR);
        end
    end
  end

  final $fclose(f);

  logic [31:0] cycles;
  // Generate the trace based on RVFI
  logic [63:0] pc64;
  string cause;
  logic[31:0] end_of_test_q;
  logic[31:0] end_of_test_d;

  function automatic logic fp_instr_writes_gpr(logic [31:0] insn);
    logic [6:0] opcode;
    logic [4:0] funct5;
    logic [2:0] rm;

    opcode = insn[6:0];
    funct5 = insn[31:27];
    rm = insn[14:12];

    if (opcode != riscv::OpcodeOpFp) begin
      return 1'b0;
    end

    if (funct5 == 5'b11000) begin
      return 1'b1;
    end

    if (funct5 == 5'b10100) begin
      return 1'b1;
    end

    if (funct5 == 5'b11100) begin
      if ((rm == 3'b000) || (rm == 3'b001)) begin
        return 1'b1;
      end
      if (G6LCCfg.XF16ALT && ((rm == 3'b100) || (rm == 3'b101))) begin
        return 1'b1;
      end
    end

    return 1'b0;
  endfunction

  assign end_of_test_o = end_of_test_d;

  always_ff @(posedge clk_i) begin
    end_of_test_q <= (rst_ni && (end_of_test_d[0] == 1'b1)) ? end_of_test_d : 0;
    for (int i = 0; i < G6LCCfg.NrCommitPorts; i++) begin
      pc64 = {{G6LCCfg.XLEN-G6LCCfg.VLEN{rvfi_i[i].pc_rdata[G6LCCfg.VLEN-1]}}, rvfi_i[i].pc_rdata};
      // print the instruction information if the instruction is valid or a trap is taken
      if (rvfi_i[i].valid) begin
        logic dest_is_fp;
        // End-of-test detection is independent of the trace writes below
        if (rvfi_i[i].mem_wmask != 0 && TOHOST_ADDR != '0 &&
            rvfi_i[i].mem_paddr == TOHOST_ADDR &&
            rvfi_i[i].mem_wdata[0] == 1'b1) begin
          end_of_test_q <= rvfi_i[i].mem_wdata[31:0];
          $display("*** [rvfi_tracer] INFO: end_of_test pc=%h insn=%h mem_addr=%h mem_paddr=%h mem_wmask=%h mem_wdata=%h\n",
                   rvfi_i[i].pc_rdata, rvfi_i[i].insn,
                   rvfi_i[i].mem_addr, rvfi_i[i].mem_paddr,
                   rvfi_i[i].mem_wmask, rvfi_i[i].mem_wdata);
          $display("*** [rvfi_tracer] INFO: Simulation terminated after %d cycles!\n", cycles);
        end
        if (!trace_en || (trace_win && (cycles < trace_lo || cycles > trace_hi))) begin
          // tracing off or outside the +rvfi_trace_lo/hi window: nothing to write
        end else begin
        // Instruction information
        if (rvfi_i[i].intr[2]) begin
           $fwrite(f, "core   INTERRUPT 0: 0x%h (0x%h) DASM(%h)",
             pc64, rvfi_i[i].insn, rvfi_i[i].insn);
        end
        else begin
           $fwrite(f, "core   %0d: 0x%h (0x%h) DASM(%h)", HART_ID + rvfi_hart_i[i],
             pc64, rvfi_i[i].insn, rvfi_i[i].insn);
        end
        if (cycle_stamp) $fwrite(f, " @%0d", cycles);
        $fwrite(f, "\n");
        // Destination register information
        if (rvfi_i[i].insn[1:0] != 2'b11) begin
          $fwrite(f, "%h 0x%h (0x%h)",
            rvfi_i[i].mode, pc64, rvfi_i[i].insn[15:0]);
        end else begin
          $fwrite(f, "%h 0x%h (0x%h)",
            rvfi_i[i].mode, pc64, rvfi_i[i].insn);
        end
        // Decode instruction to know if destination register is FP register.
        // Handle both uncompressed and compressed instructions.
        dest_is_fp = 1'b0;
        if ( rvfi_i[i].insn[6:0] == 7'b1001111 ||
             rvfi_i[i].insn[6:0] == 7'b1001011 ||
             rvfi_i[i].insn[6:0] == 7'b1000111 ||
             rvfi_i[i].insn[6:0] == 7'b1000011 ||
             rvfi_i[i].insn[6:0] == 7'b0000111 ||
            (rvfi_i[i].insn[6:0] == 7'b1010011 && rvfi_i[i].insn[31:26] != 6'b111000
                                               && rvfi_i[i].insn[31:26] != 6'b101000
                                               && rvfi_i[i].insn[31:26] != 6'b110000) ||
            (rvfi_i[i].insn[0] == 1'b0 && ((rvfi_i[i].insn[15:13] == 3'b001 && G6LCCfg.IS_XLEN64) ||
                                           (rvfi_i[i].insn[15:13] == 3'b011 && G6LCCfg.IS_XLEN32) ))) begin
          if (fp_instr_writes_gpr(rvfi_i[i].insn)) begin
            dest_is_fp = 1'b0;
          end else begin
            dest_is_fp = 1'b1;
          end
        end

        if (dest_is_fp) begin
          $fwrite(f, " f%d 0x%h", rvfi_i[i].rd_addr, rvfi_i[i].rd_wdata);
        end else if (rvfi_i[i].rd_addr != 0) begin
          $fwrite(f, " x%d 0x%h", rvfi_i[i].rd_addr, rvfi_i[i].rd_wdata);
          if (rvfi_i[i].mem_rmask != 0) begin
            $fwrite(f, " mem 0x%h", rvfi_i[i].mem_addr);
          end
        end
        // Handle memory writes (including for AMO instructions which have both rd and mem_wmask)
        if (rvfi_i[i].mem_wmask != 0) begin
          $fwrite(f, " mem 0x%h 0x%h", rvfi_i[i].mem_addr, rvfi_i[i].mem_wdata);
        end
        $fwrite(f, "\n");
        end // trace_en
      end else begin
        if (rvfi_i[i].trap) begin
          case (rvfi_i[i].cause)
            32'h0: cause = "INSTR_ADDR_MISALIGNED";
            32'h1: cause = "INSTR_ACCESS_FAULT";
            32'h2: cause = "ILLEGAL_INSTR";
            32'h3: cause = "BREAKPOINT";
            32'h4: cause = "LD_ADDR_MISALIGNED";
            32'h5: cause = "LD_ACCESS_FAULT";
            32'h6: cause = "ST_ADDR_MISALIGNED";
            32'h7: cause = "ST_ACCESS_FAULT";
            32'hb: cause = "ENV_CALL_MMODE";
            32'h8: cause = "ENV_CALL_UMODE";
            32'h9: cause = "ENV_CALL_SMODE";
            32'hc: cause = "INSTR_PAGE_FAULT";
            32'hd: cause = "LOAD_PAGE_FAULT";
            32'hf: cause = "STORE_PAGE_FAULT";
          endcase;
          // G6LC: the trap line carries the hart too (an SMT trace interleaves
          // harts; a hart-less trap line was attributed to the previous
          // `core` line's hart by the trace oracles).
          if (!trace_en) begin
          end else if (rvfi_i[i].insn[1:0] != 2'b11) begin
            $fwrite(f, "%s exception @ 0x%h (0x%h) hart %0d\n", cause, pc64, rvfi_i[i].insn[15:0],
                    HART_ID + rvfi_hart_i[i]);
          end else begin
            $fwrite(f, "%s exception @ 0x%h (0x%h) hart %0d\n", cause, pc64, rvfi_i[i].insn,
                    HART_ID + rvfi_hart_i[i]);
          end
        end
      end
    end

    if (~rst_ni)
      cycles <= 0;
    else
      cycles <= cycles+1;
    if (cycles > SIM_FINISH)
      end_of_test_q <= 32'hffff_ffff;

    end_of_test_d <= end_of_test_q;
  end


  // Trace any custom signals
  // Define signals to be traced by adding them into debug and name arrays
  string name[0:10];
  logic[63:0] debug[0:10], debug_previous[0:10];

  always_ff @(posedge clk_i) begin
    if (cycles > DEBUG_START && cycles < DEBUG_STOP)
      for (int index = 0; index < 100; index++)
        if (debug_previous[index] != debug[index])
          $fwrite(f, "%d %s %x\n", cycles, name[index], debug[index]);
    debug_previous <= debug;
  end

endmodule // rvfi_tracer
