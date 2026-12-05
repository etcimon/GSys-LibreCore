cd /mnt/e/cva6
bash verif/regress/remote/hyp8/run_tsel_t0_leaf.sh 2>&1 | tail -3
HYP=build-platform/workspace/hyp/hyp_redesign_core_8fo4/core
for t in tb_thread_select tb_thread_select_fence tb_thread_select_starve; do
  top=$(grep -m1 -oE "^module +[a-zA-Z0-9_]+" .devin-tmp/$t.sv | awk '{print $2}')
  O=/tmp/tsreg/$t; rm -rf $O; mkdir -p $O
  verilator --binary --timing --assert -Wno-fatal -Wno-TIMESCALEMOD -Wno-UNUSED -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-PINCONNECTEMPTY -Wno-CASEINCOMPLETE -Wno-UNOPTFLAT -Wno-DECLFILENAME -DG6LC_FETCH_B -I$HYP/include \
   $HYP/include/config_pkg.sv $HYP/include/build_config_pkg.sv $HYP/include/g6lc_hyp_pkg.sv $HYP/include/g6lc64_hyp8_mc_config_pkg.sv $HYP/smt/g6lc_thread_select.sv .devin-tmp/$t.sv --top-module $top -Mdir $O -o tb > $O/build.log 2>&1 || { echo "$t BUILD FAIL"; grep -m5 %Error $O/build.log; continue; }
  echo "== $t: $($O/tb 2>&1 | grep -E 'PASS|FAIL|fatal|Error' | head -3 | tr '\n' ' ')"
done
