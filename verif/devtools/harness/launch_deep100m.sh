#!/bin/bash
cd /mnt/e/cva6
setsid nohup python3 .devin-tmp/run_deep100m.py > .devin-tmp/deep100m.out 2>&1 < /dev/null &
echo started
