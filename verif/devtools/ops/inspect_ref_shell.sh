ls -la /opt/testharness/runs/hyp8-osbi-scalar-r127m/output 2>/dev/null | head -30
for f in witness.json run-metadata.json metadata.json results.json; do [ -f /opt/testharness/runs/hyp8-osbi-scalar-r127m/output/$f ] && { echo ===$f; cat /opt/testharness/runs/hyp8-osbi-scalar-r127m/output/$f | head -80; }; done
grep -a -E 'Please press Enter|procd|Run /init|login|shell' /opt/testharness/runs/hyp8-osbi-scalar-r127m/output/uart.txt 2>/dev/null | tail -20
sha256sum /opt/testharness/runs/hyp8-osbi-scalar-r127m/output/fw_payload.elf 2>/dev/null || true
