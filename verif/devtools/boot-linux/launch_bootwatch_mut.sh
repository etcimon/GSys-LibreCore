#!/bin/bash
cd /mnt/e/cva6
setsid nohup python3 .devin-tmp/auto_boot_mutserial.py > .devin-tmp/auto_boot_mutserial.out 2>&1 < /dev/null &
echo launched
