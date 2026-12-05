#!/bin/bash
nproc; uptime
echo "=== model thread support ==="
/opt/testharness/runs/hyp8-pipefix-aggregate-t1/output/model/Variane_testharness +help 2>&1 | grep -iE "thread|mtask" | head -10
echo "=== verilated threads in binary ==="
strings /opt/testharness/runs/hyp8-pipefix-aggregate-t1/output/model/Variane_testharness | grep -iE "VL_THREADED|verilator.*thread" | head -5
echo "=== current witness elapsed ==="
ps -o pid,etime,time,%cpu -p 9955 2>/dev/null
