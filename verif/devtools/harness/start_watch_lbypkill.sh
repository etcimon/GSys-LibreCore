#!/bin/bash
cd /mnt/e/cva6
nohup python3 .devin-tmp/watch_lbypkill_boot.py > .devin-tmp/watch_lbypkill_boot_driver.out 2>&1 < /dev/null &
echo watch pid $!
