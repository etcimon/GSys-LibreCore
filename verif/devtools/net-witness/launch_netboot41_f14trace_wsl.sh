#!/usr/bin/env bash
set -euo pipefail
cd /mnt/e/cva6
export TAG=hyp8-net-netboot41-f14trace-pgo-build
export CLOSURE=.devin-tmp/hyp8-net-closure-netboot41-f14trace
export HYP8_NET_DATA_WIDTH=64
export HYP8_NET_CACHE_INVAL_EN=1
export HYP8_NET_SERIAL_LOOPBACK=1
export PYTHON=python3
exec bash verif/net/launch_netboot_model.sh
