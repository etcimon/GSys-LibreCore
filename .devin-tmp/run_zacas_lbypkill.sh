#!/bin/bash
cd /mnt/e/cva6
nohup python3 .devin-tmp/run_directed_model.py hyp8-integ-poshead-lbypkill mc-lbypkill-zacas-t2 'zacas_amocas_d zacas_amocas_w mini_amocas_d' > .devin-tmp/zacas_lbypkill.out 2>&1 < /dev/null &
echo zacas pid $!
