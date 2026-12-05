for f in /opt/testharness/runs/hyp8-net-netboot6-pgo-build/output/command-lint-*.json; do echo $f; cat $f; echo; done 2>/dev/null | head -100
