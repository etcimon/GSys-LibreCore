ls -d /opt/testharness/runs/fw1cpu*mini* /opt/testharness/runs/fw1cpu*blsh* 2>/dev/null
for d in /opt/testharness/runs/fw1cpu*mini* /opt/testharness/runs/fw1cpu*blsh*; do [ -d "$d" ] || continue; echo ===$d; sha256sum $d/output/fw_payload.elf 2>/dev/null; ls -l $d/output/fw_payload.elf 2>/dev/null; done
cat /opt/testharness/runs/hyp8-bootwitness-camref-openwrtblshzmini64-500/output/witness.json 2>/dev/null
