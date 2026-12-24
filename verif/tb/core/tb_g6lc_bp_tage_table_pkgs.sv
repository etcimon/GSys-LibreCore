// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Etienne Cimon
// Minimal stub packages for the isolated g6lc_bp_tage_table USE_SRAM leaf TB.
// The DUT references config_pkg::g6lc_cfg_t / g6lc_cfg_empty only as an unused
// parameter type/default and imports g6lc_core_pkg::* without consuming any of
// its symbols, so the real config/core package closure (g6lc_config_pkg,
// generated l15.tmp.h, ...) is not needed for this unit test.
`timescale 1ns/1ps

package config_pkg;
  typedef struct packed {
    logic _pad;
  } g6lc_cfg_t;
  localparam g6lc_cfg_t g6lc_cfg_empty = '0;
endpackage

package g6lc_core_pkg;
endpackage
