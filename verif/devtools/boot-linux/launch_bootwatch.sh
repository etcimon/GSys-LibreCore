#!/bin/bash
cd /mnt/e/cva6
setsid nohup python3 .devin-tmp/auto_boot_w20c.py > .devin-tmp/auto_boot_w20c.out 2>&1 < /dev/null &
echo launched
