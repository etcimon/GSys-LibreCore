M=/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt3/output/model
for pat in 'u_recover__DOT__' 'i_release__DOT__t1_alloc_older' 'i_sb_commit_bundle__DOT__mem_col' 'i_vio_red__DOT__age_col' '__Vfunc_ooo_age_older__' 'i_stl_red__DOT__dwait_d' 'i_rob__DOT__rob_d' 'i_sb_lifecycle__DOT__mem_n' 'gen_gm__BRA__' 'VL_ONEHOT' 'assertOn()'; do printf '%-45s ' "$pat"; grep -R -l -m1 "$pat" "$M"/Vg6lc_testharness*.{cpp,h} 2>/dev/null | head -1 || echo NONE; done
echo classes
ls "$M"/Vg6lc_testharness_g6lc_core*.h 2>/dev/null | head -10
