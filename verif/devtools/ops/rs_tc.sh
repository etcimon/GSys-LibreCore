ls -dt /opt/testharness/toolchains/verilator* | head -20
for d in $(ls -dt /opt/testharness/toolchains/verilator* | head -8); do echo "== $d: $($d/bin/verilator --version 2>/dev/null) $(cat $d/BUILD_INFO* $d/*.json 2>/dev/null | head -c 300 | tr '\n' ' ')"; done
ls /opt/testharness/sentinel-v1 2>/dev/null | head; ls -d /opt/testharness/*sentinel* /opt/testharness/runs/*sentinel* 2>/dev/null | head
grep -n "VLT_HOME\|VERILATOR" /opt/testharness/env.sh | head
