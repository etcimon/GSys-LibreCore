#!/bin/bash
cd /mnt/e/cva6
nohup python3 .devin-tmp/auto_validate_lbypkill.py > .devin-tmp/auto_validate_lbypkill.out 2>&1 < /dev/null &
echo auto_validate_lbypkill pid $!
