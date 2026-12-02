-- Copyright 2026 Etienne Cimon
-- SPDX-License-Identifier: MIT
-- Scalar Hyp8 layout policy. Keeps assertions enabled and applies
-- the checked scalar layout transforms without clock-skip caching.
select_verilator_flag("-fdfg-peephole-pack-bitwise-mux")

if model.phase == "overlay" then
    for _, suffix in ipairs({"", "__pi[0-9]*"}) do
        local cls = model.prefix .. "_g6lc_core" .. suffix
        if model.has_marker("u_recover__DOT__") then
            select_rule(cls, "u_recover__DOT__", "packed-mux-rows")
        end
        if model.has_marker("i_sb_commit_bundle__DOT__mem_col") then
            select_rule(cls, "i_sb_commit_bundle__DOT__mem_col", "strided-bit-columns")
        end
        if model.has_marker("__Vfunc_ooo_age_older__") then
            select_rule(cls, "__Vfunc_ooo_age_older__", "circular-age-compare")
        end
        if model.has_marker("i_rob__DOT__rob_d") then
            select_rule(cls, "i_rob__DOT__rob_d", "wide-mux-guard")
        end
        if model.has_marker("i_sb_lifecycle__DOT__mem_n") then
            select_rule(cls, "i_sb_lifecycle__DOT__mem_n", "wide-mux-guard")
        end
        if model.has_marker("->assertOn()") then
            select_rule(cls, "->assertOn()", "assert-guard-hoist")
        elseif model.has_marker("VL_ONEHOT") then
            select_rule(cls, "VL_ONEHOT", "assert-guard-hoist")
        end
    end
end
