#!/bin/bash
set -u
RUN=/opt/testharness/runs/hyp8-witness-hpdautopf-mshr12
SRC=/opt/testharness/src/closure-mc-hpdautopf-mshr12
mkdir -p $RUN/output
cd $RUN/output
if [ ! -f build.ninja ] && [ ! -f Makefile ]; then
  cp $SRC/build-platform/workspace/hyp/hyp_redesign_core_8fo4/corev_apu/tb/Makefile.model Makefile 2>/dev/null
fi
echo "LAUNCH $(date -u +%H:%M:%S)" >> $RUN/build.log
nohup make -f $SRC/build-platform/workspace/hyp/hyp_redesign_core_8fo4/corev_apu/tb/Makefile.model \
  -j 16 VERILATOR=/opt/testharness/toolchains/verilator-v5.008/bin/verilator \
  > $RUN/output/build_make.log 2>&1 &
echo "BUILD_PID $!"
