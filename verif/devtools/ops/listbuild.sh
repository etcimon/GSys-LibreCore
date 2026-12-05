echo LB_BEGIN
find /opt/testharness/smt2pkg/out-openwrt-initblj12xrdzfast0imcr8sf -maxdepth 3 -type f -printf '%p %s\n' 2>/dev/null | head -80
echo LB_END
