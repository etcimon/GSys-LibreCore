#!/bin/bash
cd /mnt/e/cva6 || exit 1
nohup python3 verif/regress/remote/testharness_proxy.py --timeout 0 py \
  --tag hyp8-integ-poshead-camref2-storamic-bopt5 \
  --data .devin-tmp/closure-poshead-storamic \
  --env HYP8_ALLOW_OVERLAP=1 \
  --env HYP8_RUNTIME_DIR=/opt/testharness/toolchains/verilator-v5.008-g6lc-clkskip/runtime \
  --env HYP8_RUNTIME_DIGEST=1248bcd5fbaec2640ef0ef0422a54d948618bb154c0f16a881b78b09b47786a4 \
  --env HYP8_VERILATOR_DIR=/opt/testharness/toolchains/verilator-v5.008-g6lc-clkskip \
  --env HYP8_BUILD_TARGET=g6lc64_hyp8 \
  --env HYP8_BUILD_JOBS=2 \
  --env HYP8_VERILATOR_THREADS=2 \
  --env HYP8_BUILD_TIMEOUT=14400 \
  --env HYP8_BUILD_TUNING_PLUGIN=hyp8_scalar_layout.lua \
  --env HYP8_BUILD_CLOCK_SKIP=off \
  --env HYP8_STORAMIC_CKPT=1 \
  --env HYP8_STORAMIC_MODEL=1 \
  --env HYP8_STORAMIC_CKPT_WORDS=33554432 \
  --env HYP8_STORAMIC_CKPT_NO_BOOT_CLEAR=1 \
  --env HYP8_BUILD_PGO_TRAIN=/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf@0x80041730 \
  --env HYP8_BUILD_PGO_CYCLES=2000000 \
  verif/regress/remote/run_hyp8_integration.py \
  > .devin-tmp/integ_poshead_camref2_storamic_bopt4.out 2>&1 < /dev/null &
echo $! > .devin-tmp/integ_poshead_camref2_storamic_bopt4.pid
echo launched local pid $(cat .devin-tmp/integ_poshead_camref2_storamic_bopt4.pid)
