-- Copyright 2026 Etienne Cimon
-- SPDX-License-Identifier: MIT
-- Analysis only. Match generated class stems, not the instance path of a caller.
if model.prefix == "Vtb_g6lc_apu_vgsys" then
    select_symbol_group("arithmetic", model.prefix .. "_fpnew_")
    select_symbol_group("root", model.prefix .. "___024root")
elseif model.prefix == "Vg6lc_testharness" then
    select_symbol_group("core", model.prefix .. "_g6lc_core")
    select_symbol_group("arithmetic", model.prefix .. "_fpnew_")
    select_symbol_group("root", model.prefix .. "___024root")
end
