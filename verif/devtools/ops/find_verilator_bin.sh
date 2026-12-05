echo ENV; env | grep -E '^VERILATOR' || true
echo PGO; ls -l /opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo/bin/verilator* /opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo/share/verilator/verilator_bin 2>&1 | head -20
echo HEAD; head -20 /opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo/bin/verilator 2>/dev/null
