echo DTS
sed -n '1,180p' /opt/testharness/smt2pkg/lean/g6lc-hyp8-initblj12.dts 2>/dev/null || echo missing
echo base
sed -n '1,180p' /opt/testharness/smt2pkg/lean/g6lc-hyp8-initfastsstc12.dts 2>/dev/null | head -180
