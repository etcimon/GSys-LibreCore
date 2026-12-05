#!/bin/bash
find /opt/testharness/runs/hyp8-storamic-ckpt-boot-t1 -type f | head -20
echo "=== runner log ==="
cat /opt/testharness/runs/hyp8-storamic-ckpt-boot-t1/output/*.log 2>/dev/null | tail -30
cat /opt/testharness/runs/hyp8-storamic-ckpt-boot-t1/*.log 2>/dev/null | tail -30
