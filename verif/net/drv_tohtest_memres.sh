#!/usr/bin/env bash
# driver: isolated tohost test build - memreserved variant (reproduces historical crash)
set -euo pipefail
D=$(dirname "${BASH_SOURCE[0]}")
export OUT=/opt/testharness/runs/fw1cpu-tohtest-memres/output
export PATCH_INITRAMFS=1
export INIT_SCRIPT=$D/netprobe_tohost_test_init.sh
export MEMORY_SIZE=0x1000000
export FDT_ADDR=embedded
export INITCALL_DEBUG=0
export QUIET_BOOT=1
export TOHOST_ADDR=0x807ff000
bash "$D/build_netprobe_fw.sh"
