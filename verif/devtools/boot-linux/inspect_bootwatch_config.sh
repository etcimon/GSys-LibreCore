sed -n '1,220p' /tmp/bootwatch_active.py 2>/dev/null | head -220
echo ===logtail
ls -l /tmp/bootwatch*.log /opt/testharness/runs/*/output/bootwatch* 2>/dev/null | tail -10
