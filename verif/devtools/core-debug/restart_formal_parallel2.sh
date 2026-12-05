kill 1805351 2>/dev/null
pkill -f '/opt/testharness/toolchains/formal/bin/sby' 2>/dev/null || true
pkill -f 'yosys-smtbmc' 2>/dev/null || true
pkill -f '^z3 -smt2' 2>/dev/null || true
pkill -f '^yosys-abc' 2>/dev/null || true
sleep 1
cp /opt/testharness/runs/formal-parallel-stage2/scripts/run_formal_parallel_remote2.py /opt/testharness/runs/formal-parallel-remote2.py
nohup python3 /opt/testharness/runs/formal-parallel-remote2.py > /opt/testharness/runs/formal-parallel-remote2.log 2>&1 < /dev/null & echo PID:$!
sleep 4
cat /opt/testharness/runs/formal-parallel-remote2.log
ps -eo args | grep -E 'bin/sby|yosys-abc|z3 -smt2' | grep -v grep | head -15
