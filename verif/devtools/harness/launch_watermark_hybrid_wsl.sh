#!/bin/bash
cd /mnt/e/cva6 || exit 1
nohup python3 /mnt/e/cva6/verif/regress/remote/testharness_proxy.py py /mnt/e/cva6/.devin-tmp/run_pf_watermark_geometry_remote.py --tag hyp8-l3pf-wmhybrid-t1 --data /mnt/e/cva6/.devin-tmp/coh-l2-hitmax --pull --pull-exclude-build --dest /mnt/e/cva6/.devin-tmp/hyp8-l3pf-wmhybrid-t1-out > /mnt/e/cva6/.devin-tmp/wmhybrid_geom_launch.out 2>&1 &
echo $! > /mnt/e/cva6/.devin-tmp/wmhybrid_geom_launch.pid
