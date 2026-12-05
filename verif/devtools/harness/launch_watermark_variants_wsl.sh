#!/bin/bash
cd /mnt/e/cva6 || exit 1
python3 /mnt/e/cva6/verif/regress/remote/testharness_proxy.py py /mnt/e/cva6/.devin-tmp/run_pf_watermark_variants_remote.py --tag hyp8-l3pf-wmvars-t1 --data /mnt/e/cva6/.devin-tmp/coh-l2-hitmax-wmv --pull --pull-exclude-build --dest /mnt/e/cva6/.devin-tmp/hyp8-l3pf-wmvars-t1-out > /mnt/e/cva6/.devin-tmp/wmvars_geom_launch.out 2>&1
