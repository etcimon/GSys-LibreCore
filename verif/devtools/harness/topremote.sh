echo TOPR_BEGIN
ls -lh /opt/testharness | head -100
echo '-- home candidates --'
ls -ld /opt/testharness/*openwrt* /opt/testharness/*build* /opt/testharness/smt2pkg/*openwrt* 2>/dev/null | head -100
echo TOPR_END
