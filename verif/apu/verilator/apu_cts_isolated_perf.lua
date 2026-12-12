-- Copyright 2026 Etienne Cimon
-- SPDX-License-Identifier: MIT
--
-- Custom Lua 5.4 Verilator optimization policy tuned specifically for the
-- CTS-0..CTS-5 isolated SV suite (verif/apu/sv/tb_g6lc_apu_cts_runner.sv).
--
-- Grounded in agents/guides/AGENTS-verilator-performance.md + measured APU
-- profiling (verif/regress/remote/apu_vgsys_perf.lua):
--   1. Purely synchronous bench (NO --timing / NO --binary) -> unlocks
--      V3ClkSkip sink-domain deferral (-fclock-skip-sink) on idle RTL leaves
--      (e.g. g6lc_apu_tess_unit & g6lc_apu_doneq while non-matching CTS tests run).
--   2. 1,290-entry constant-result CTS stimulus/oracle dispatch ROMs
--      (cts_rom_meta, cts_rom_stres, cts_rom_arg0..3, 64-bit cts_rom_exp_fnv64)
--      -> lowered from 7 x 1,290-branch binary trees to O(1) static C++ ConstPool
--      tables via tools/verilator V3Case -fcase-table (widened to 64-bit QData).
--   3. Priority-chain OR-accumulation (-fprio-oracc) accelerates unrolled
--      subgroup/cam priority scans.
--   4. --x-initial-fast + --x-assign-fast + --inline-mult-500 +
--      --output-split-cfuncs-2000 shrink I1 instruction-cache misses & init cost.
--   5. Checked overlay pass assert-guard-hoist fires whenever ->assertOn() or
--      VL_ONEHOT appears in emitted DepSet TUs (bit-exact with --assert).

select_verilator_flag("--x-initial-fast")
select_verilator_flag("--x-assign-fast")
select_verilator_flag("--inline-mult-500")
select_verilator_flag("--output-split-cfuncs-2000")

-- O(1) ConstPool static lookup tables for all 31 CTS subgroup ROMs (incl. 64-bit QData digests)
select_verilator_flag("-fcase-table")
select_verilator_flag("-fprio-oracc")

-- Active on non---timing synchronous isolated CTS benches!
if not model.has_flag("--timing") and not model.has_flag("--binary") then
    select_clock_skip("sink", "opportunistic")
end

-- Sentinel DFG introspection + opportunistic peepholes
if sentinel.has_dfg() then
    if sentinel.dfg_count("bit_select_concat") > 0 then
        select_verilator_flag("-fdfg-peephole-pack-byte-plane")
        select_verilator_flag("-fdfg-peephole-pack-bitwise-mux")
        select_verilator_flag("-fdfg-peephole-pack-predicates")
    end
    if sentinel.dfg_count("masked_reduction") > 0 then
        select_verilator_flag("-fdfg-peephole-guard-empty-mask")
    end
    if sentinel.dfg_count("masked_transpose_reductions") > 0 then
        select_verilator_flag("-fdfg-peephole-fuse-transpose-reductions")
    end
end

select_sentinel_probe("packed_rows",       "bit_select_concat",          "*")
select_sentinel_probe("masked_reductions", "masked_reduction",           "*")
select_sentinel_probe("wide_muxes",        "wide_mux_guard",             "*")

if model.phase == "overlay" then
    local cls = model.prefix .. "_*"
    if model.has_marker("->assertOn()") or model.has_marker("VL_ONEHOT") then
        select_rule(cls, "->assertOn()", "assert-guard-hoist")
        select_rule(cls, "VL_ONEHOT",    "assert-guard-hoist")
    end
end
