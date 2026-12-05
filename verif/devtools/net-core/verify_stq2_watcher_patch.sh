grep -n -A8 -B3 -E "taskset|paused|witness.json.*write" /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfix2mini64-200/output/watch_launch.py | sed -n '1,120p'
