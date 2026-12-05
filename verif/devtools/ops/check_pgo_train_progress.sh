find /opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix2/output -maxdepth 2 -type f -name '*train*' -o -name '*pgo*' 2>/dev/null | head -20
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix2/output/model/pgo 2>/dev/null | head -5
for f in /opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix2/output/model/*train* /opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix2/output/model/pgo*.log; do [ -f "$f" ] && echo ===$f && tail -10 "$f"; done
