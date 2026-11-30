// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Etienne Cimon
// Minimal stub packages for the isolated lsu_bypass leaf TB. They provide
// ONLY the symbols lsu_bypass.sv references (config_pkg::g6lc_cfg_t fields and
// g6lc_core_pkg fu_t / LOAD / STORE), so the real config/core package closure
// (g6lc_config_pkg, generated l15.tmp.h, ...) is not needed for this unit test.
`timescale 1ns/1ps

package config_pkg;
  typedef struct packed {
    int unsigned NR_SB_ENTRIES;
    int unsigned TRANS_ID_BITS;
    int unsigned XLEN;
    int unsigned VLEN;
    bit          OoOEn;
  } g6lc_cfg_t;
  // all-zero constant; benches override the fields they need via a cfg() fn
  // (same pattern as tb_g6lc_lsq.sv which starts from g6lc_cfg_empty).
  localparam g6lc_cfg_t g6lc_cfg_empty = '0;
endpackage

package g6lc_core_pkg;
  typedef enum logic [3:0] {
    NONE, LOAD, STORE, ALU, CTRL_FLOW, MULT, CSR, FPU, FPU_VEC, CVXIF, ACCEL, AES
  } fu_t;
endpackage
