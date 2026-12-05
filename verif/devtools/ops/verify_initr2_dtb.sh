which dtc >/dev/null 2>&1 && dtc -I dtb -O dts /opt/testharness/smt2pkg/lean/g6lc-hyp8-initblj12r.dtb 2>/dev/null | grep -o 'initcall_blacklist=[^;]*' | head -1 || strings /opt/testharness/smt2pkg/lean/g6lc-hyp8-initblj12r.dtb | grep -o 'initcall_blacklist=[^ ]*' | head -1
echo reserved
which dtc >/dev/null 2>&1 && dtc -I dtb -O dts /opt/testharness/smt2pkg/lean/g6lc-hyp8-initblj12r.dtb 2>/dev/null | grep -A6 -E 'reserved-memory|firmware@' || true
