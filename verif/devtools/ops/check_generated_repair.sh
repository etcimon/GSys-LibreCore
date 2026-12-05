base=/opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix2/output/model
echo files; ls "$base"/Vg6lc_testharness_g6lc_core__pi28__DepSet_h30577657__*.cpp 2>/dev/null | wc -l
echo stvalid_assigns
grep -RsnI --include='Vg6lc_testharness_g6lc_core*.cpp' 'lsu_i__DOT__st_valid *=' "$base" 2>/dev/null | head -20
echo zic_related
grep -RsnI --include='Vg6lc_testharness_g6lc_core*.cpp' 'st_valid.*flush_ctrl_ex\|flush_ctrl_ex.*st_valid' "$base" 2>/dev/null | head -20
