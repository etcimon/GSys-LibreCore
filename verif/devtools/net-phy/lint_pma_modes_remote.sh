set -u
VLT=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
work=/opt/testharness/runs/pma16-soc-mode4-lint-src
cd $work
export CVA6_REPO_DIR=$work
export VERILATOR_ROOT=$VLT/runtime
export VPATH=$VLT/runtime/include:$work
for mode in 3 2 0; do
 log=/opt/testharness/runs/pma16-soc-mode${mode}-lint.log
 echo mode${mode}-lint-start $(date -Is) >$log
 $VLT/bin/verilator --lint-only --no-timing --assert \
  -GNetDataWidth=64 -GNetPhyMode=$mode \
  -Wall -Werror-PINMISSING -Werror-IMPLICIT -Wno-fatal \
  -Wno-PINCONNECTEMPTY -Wno-ASSIGNDLY -Wno-DECLFILENAME \
  -Wno-UNUSED -Wno-UNOPTFLAT -Wno-BLKANDNBLK -Wno-style \
  --top-module g6lc_soc_top \
  -f verif/regress/remote/hyp8/Flist.hyp8_sim verilator_config.vlt >>$log 2>&1
 rc=$?
 err=$(grep -c '%Error' $log 2>/dev/null || echo 0)
 echo mode${mode}_rc=$rc errors=$err
done
