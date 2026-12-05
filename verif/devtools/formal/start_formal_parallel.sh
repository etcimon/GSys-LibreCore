cp /opt/testharness/runs/formal-parallel-probe/scripts/run_formal_parallel_remote.py /opt/testharness/runs/formal-parallel-remote.py
nohup python3 /opt/testharness/runs/formal-parallel-remote.py > /opt/testharness/runs/formal-parallel-remote.log 2>&1 < /dev/null & echo PID:$!
sleep 3
cat /opt/testharness/runs/formal-parallel-remote.log
ps aux | grep -E 'sby|z3|yosys' | grep -v grep | head -12
