for d in /opt/testharness/repo/tools/verilator /opt/testharness/src/verilator* /opt/testharness/cva6/tools/verilator /opt/testharness/*/tools/verilator; do [ -d "$d" ] && echo "$d $(git -C $d rev-parse --short HEAD 2>/dev/null) dirty=$(git -C $d status --short 2>/dev/null | wc -l) mtime=$(stat -c %y $d | cut -c1-16)"; done
ls /opt/testharness | head -40
