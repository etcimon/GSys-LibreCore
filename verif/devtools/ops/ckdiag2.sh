#!/bin/bash
for t in neg cold boot flow mh; do
  d=/opt/testharness/runs/hyp8-storamic-ckpt-$t-t1
  echo "=== $t ==="
  ls -la $d/data/env/encoding.h $d/data/common/util.h 2>&1 | head -3
  stat -c "%y %n" $d/output/*.gcc.log $d/output/*.log 2>/dev/null | head -8
  date
done
