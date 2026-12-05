#!/bin/bash
cd /mnt/e/cva6
nohup python3 verif/regress/remote/testharness_proxy.py py --tag hyp8-integ-poshead-squashfix4 --data .devin-tmp/closure-poshead \
  --env HYP8_ALLOW_OVERLAP=1 \
  --env HYP8_RUNTIME_DIR=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo/runtime \
  --env HYP8_RUNTIME_DIGEST=1248bcd5fbaec2640ef0ef0422a54d948618bb154c0f16a881b78b09b47786a4 \
  --env HYP8_VERILATOR_DIR=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo \
  verif/regress/remote/run_hyp8_integration.py > .devin-tmp/integ_poshead_squashfix4.out 2>&1 < /dev/null &
echo launched pid $!
