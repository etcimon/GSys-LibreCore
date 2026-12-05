#!/bin/bash
set -u
VLT=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
BASE=/opt/testharness/runs/hyp8-net-netboot17-xgmii-pgo-build/data/hyp8-net-closure-netboot17-xgmii
WORK=$(mktemp -d /opt/testharness/runs/pcs-soc-mode3-lint-src.XXXXXX)
LOG=/opt/testharness/runs/pcs-soc-mode3-lint.log
echo work=$WORK >$LOG
cp -a $BASE/. $WORK/
tar -xzf /tmp/pcs-soc-mode3-lint-files.tgz -C $WORK
cd $WORK
export CVA6_REPO_DIR=$WORK
export VERILATOR_ROOT=$VLT/runtime
export VPATH=$VLT/runtime/include:$WORK
$VLT/bin/verilator --lint-only --no-timing --assert \
  -GNetDataWidth=64 -GNetPhyMode=3 \
  -Wall -Werror-PINMISSING -Werror-IMPLICIT -Wno-fatal \
  -Wno-PINCONNECTEMPTY -Wno-ASSIGNDLY -Wno-DECLFILENAME \
  -Wno-UNUSED -Wno-UNOPTFLAT -Wno-BLKANDNBLK -Wno-style \
  --top-module g6lc_soc_top \
  -f verif/regress/remote/hyp8/Flist.hyp8_sim verilator_config.vlt >>$LOG 2>&1
rc=$?
err=$(grep -c '%Error' $LOG 2>/dev/null || echo 0)
warn=$(grep -c '%Warning' $LOG 2>/dev/null || echo 0)
echo rc=$rc errors=$err warnings=$warn $(date -Is) >>$LOG
exit $rc
