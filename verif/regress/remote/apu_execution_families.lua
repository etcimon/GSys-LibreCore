-- Copyright 2026 Etienne Cimon
-- SPDX-License-Identifier: MIT
-- Analysis only. Use class stems, not instance paths, to avoid charging
-- a shared helper to the first lane named by objdump.
local p = model.prefix
select_symbol_group("cast", p .. "_fpnew_cast")
select_symbol_group("fma", p .. "_fpnew_fma")
select_symbol_group("divsqrt", p .. "_fpnew_divsqrt")
select_symbol_group("sram", p .. "_tc_sram")
select_symbol_group("root_nba_seq", p .. "___024root___nba_sequent")
select_symbol_group("root_nba_comb", p .. "___024root___nba_comb")
select_symbol_group("root_active", p .. "___024root___act_comb")
