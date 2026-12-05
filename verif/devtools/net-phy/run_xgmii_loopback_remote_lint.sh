#!/bin/bash
set -u
VLT=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
BASE=/opt/testharness/runs/hyp8-net-netboot16-counters-pgo-build/output/source
WORK=$(mktemp -d /opt/testharness/runs/xgmii-loopback-lint-src.XXXXXX)
LOG=/opt/testharness/runs/xgmii-loopback-lint.log
echo work=$WORK >$LOG
cp -a $BASE/. $WORK/
tar -xzf /tmp/xgmii-loopback-files.tgz -C $WORK
cd $WORK
export CVA6_REPO_DIR=$WORK
export VERILATOR_ROOT=$VLT/runtime
export VPATH=$VLT/runtime/include:$WORK
$VLT/bin/verilator --lint-only --no-timing --assert \
  -GNetDataWidth=64 -GNetCacheInvalEn=1 "-GNetXgmiiLoopback=1'b1" \
  -Wall -Werror-PINMISSING -Werror-IMPLICIT -Wno-fatal \
  -Wno-PINCONNECTEMPTY -Wno-ASSIGNDLY -Wno-DECLFILENAME \
  -Wno-UNUSED -Wno-UNOPTFLAT -Wno-BLKANDNBLK -Wno-style \
  --top-module g6lc_testharness \
  -f verif/regress/remote/hyp8/Flist.hyp8_sim verilator_config.vlt >>$LOG 2>&1
rc=$?
echo rc=$rc errors=$(grep -c '%Error' $LOG 2>/dev/null || echo 0) warnings=$(grep -c '%Warning' $LOG 2>/dev/null || echo 0) $(date -Is) >>$LOG
exit $rc
