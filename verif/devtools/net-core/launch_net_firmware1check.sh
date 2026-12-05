#!/usr/bin/env bash
set -euo pipefail
cd /mnt/e/cva6
exec python3 verif/regress/remote/testharness_proxy.py --timeout 0 py \
  --tag hyp8-net-firmware-1port-check \
  --data .devin-tmp/hyp8-net-closure-coherent \
  \
  verif/regress/remote/hyp8/build_boot_firmware.py
