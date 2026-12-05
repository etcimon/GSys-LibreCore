#!/usr/bin/env bash
set -euo pipefail
cd /mnt/e/cva6
export TAG=hyp8-net-netboot43-legacyfix-pgo-build
export CLOSURE=.devin-tmp/hyp8-net-closure-netboot43-legacyfix
export HYP8_NET_DATA_WIDTH=8
export HYP8_NET_CACHE_INVAL_EN=1
export PYTHON=python3
exec bash verif/net/launch_netboot_model.sh
