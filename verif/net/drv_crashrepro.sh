#!/usr/bin/env bash
# driver: isolated crash-reproduction build - fast probe kernel, busybox
# crash-region loop after traffic start. See netprobe_crashrepro_init.sh.
set -euo pipefail
D=$(dirname "${BASH_SOURCE[0]}")
export OUT=/opt/testharness/runs/fw1cpu-crashrepro/output
export PATCH_INITRAMFS=1
export INIT_SCRIPT=$D/netprobe_crashrepro_init.sh
export MEMORY_SIZE=0x1000000
export FDT_ADDR=embedded
export INITCALL_DEBUG=0
export QUIET_BOOT=1
export NET_STACK=1
bash "$D/build_netprobe_fw.sh"
