// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

// All raw bit patterns, including non-canonical high bits, and all formats.
module g6lc_ai_fp_widen_miter (
  input logic [31:0] raw_i,
  input logic [2:0] fmt_i,
  output logic mismatch_o
);
  g6lc_ai_fp_pkg::fp_widen_t actual, expected;
  g6lc_ai_fp_widen dut (.raw_i, .fmt_i, .wide_o(actual));
  assign expected = g6lc_ai_fp_pkg::fp_widen(raw_i, fmt_i);
  assign mismatch_o = actual != expected;
endmodule
