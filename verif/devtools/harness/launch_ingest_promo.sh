#!/bin/bash
cd /mnt/e/cva6
setsid nohup python3 .devin-tmp/auto_ingest_directed.py hyp8-witness-promo > .devin-tmp/auto_ingest_promo.out 2>&1 < /dev/null &
echo launched
