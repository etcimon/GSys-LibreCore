echo files
find /opt/testharness/runs/fw1cpu-stage/output -maxdepth 2 -type f -printf '%f %s\n' 2>/dev/null | head -30
echo metadata
for f in /opt/testharness/runs/fw1cpu-stage/output/*.json /opt/testharness/runs/fw1cpu-stage/output/*.txt; do echo ===$f; head -40 "$f" 2>/dev/null; done
echo dtstrings
strings /opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf 2>/dev/null | grep -E 'reserved-memory|memory@|initcall_blacklist|console=' | head -30
