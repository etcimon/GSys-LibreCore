#!/usr/bin/env bash
# usage: remote_script.sh <local-script> [timeout]
cd /mnt/e/cva6
B=$(base64 -w0 "$1")
T=${2:-150}
timeout $((T+20)) python3 verif/regress/remote/testharness_proxy.py --timeout $T shell --allow-overlap "echo $B | base64 -d > /tmp/g6lc_rs_$$.sh && bash /tmp/g6lc_rs_$$.sh; rm -f /tmp/g6lc_rs_$$.sh" 2>&1 | grep -vE "transport init|ssh key|command completed"
