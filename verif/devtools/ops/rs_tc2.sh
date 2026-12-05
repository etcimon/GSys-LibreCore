for d in verilator-v5.008-g6lc-dev verilator-v5.008-g6lc-dev-simd verilator-v5.008-g6lc-6fa24f6f-pgo; do D=/opt/testharness/toolchains/$d; echo "== $d $(stat -c %y $D | cut -c1-16)"; ls $D | tr '\n' ' '; echo; ls $D/bin | tr '\n' ' '; echo; (VERILATOR_ROOT=$D/share/verilator $D/bin/verilator_bin --version 2>&1 || $D/bin/verilator --version 2>&1) | head -2; cat $D/*.txt $D/*.json $D/.g6lc* 2>/dev/null | head -5; done
ls -dt /opt/testharness/work/* 2>/dev/null | head -5
ls -dt /opt/testharness/*/sentinel* /opt/testharness/work/*sentinel* /opt/testharness/runs/*/sentinel* 2>/dev/null | head
