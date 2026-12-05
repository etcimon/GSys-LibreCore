ls -l /opt/testharness/runs/fw1cpu-stage/output/payload_kernel.bin /opt/testharness/runs/fw1cpu-stage/output/*kernel* 2>&1 || true
find /opt/testharness/runs/fw1cpu-stage/output -maxdepth 2 -type f -name '*kernel*' -ls 2>/dev/null | head
