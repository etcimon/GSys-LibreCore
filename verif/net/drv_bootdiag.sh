#!/usr/bin/env bash
# driver: boot-grind pathology diagnostic - fast probe kernel, measures
# cumulative irq counts / uptime / cpu accounting at first userspace.
# See netprobe_bootdiag_init.sh.
set -euo pipefail
D=$(dirname "${BASH_SOURCE[0]}")
export OUT=/opt/testharness/runs/fw1cpu-bootdiag/output
export PATCH_INITRAMFS=1
export INIT_SCRIPT=$D/netprobe_bootdiag_init.sh
export MEMORY_SIZE=0x8000000
export DTS_DIR=${DTS_DIR:-/opt/testharness/hyp8dts}
export FDT_ADDR=embedded
export INITCALL_DEBUG=1
export QUIET_BOOT=0
export NET_STACK=1
bash "$D/build_netprobe_fw.sh"
