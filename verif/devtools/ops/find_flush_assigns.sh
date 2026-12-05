cd /opt/testharness/runs/hyp8-integ-poshead-camref2/output/model 2>/dev/null || exit 0
echo ===flush_ctrl_id assignments
grep -R -n '__PVT__flush_ctrl_id *=' Vg6lc_testharness_g6lc_core*.cpp 2>/dev/null | head -20
echo ===flush_ctrl_ex assignments
grep -R -n '__PVT__flush_ctrl_ex *=' Vg6lc_testharness_g6lc_core*.cpp 2>/dev/null | head -20
echo ===st_valid assignments
grep -R -n 'st_valid *=' Vg6lc_testharness_g6lc_core*.cpp 2>/dev/null | grep lsu | head -30
echo ===ldhead assignments/refs
grep -R -n 'ld_head_checked' Vg6lc_testharness_g6lc_core*.cpp 2>/dev/null | head -30
