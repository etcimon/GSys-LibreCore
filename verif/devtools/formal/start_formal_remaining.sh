kill 1821519 1821885 1821893 2>/dev/null || true
# Kill any leftover solver/process of this formal-only workdir without matching
# this shell's own command text.
ps -eo pid,args | awk '/g6lc-formal-run\/manual-parallel/ && /(sby|yosys|z3)/ && !/awk/ {print $1}' | xargs -r kill 2>/dev/null || true
sleep 1
nohup python3 /opt/testharness/runs/formal-remaining-remote.py > /opt/testharness/runs/formal-remaining-remote.log 2>&1 < /dev/null & echo PID:$!
sleep 4
cat /opt/testharness/runs/formal-remaining-remote.log
ps -eo pid,args | grep -E 'formal-remaining-remote|bin/sby|yosys-abc|z3 -smt2' | grep -v grep | head -18
