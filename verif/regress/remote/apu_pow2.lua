-- Copyright 2026 Etienne Cimon
-- SPDX-License-Identifier: MIT
-- Development overlay companion; also usable as a standalone ablation.
if model.phase == "overlay" and model.has_marker("VL_POWSS_III(") then
    select_rule(model.prefix .. "_*", "VL_POWSS_III(", "pow2-i32")
end
