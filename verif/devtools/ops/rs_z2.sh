E=/opt/testharness/runs/mc-lrscfix-cas-t1/output/elf/zacas_amocas_d.elf
OD=$(ls /opt/testharness/toolchains/*/bin/riscv*-objdump 2>/dev/null | head -1); echo $OD
$OD -d $E | sed -n '/800000[4-9a-f][0-9a-f]:/p;/8000010[0-9a-f]:/p' | head -60
L=/opt/testharness/runs/mc-lrscfix-cas-t1/output/zacas_amocas_d.log
grep -n "LU \|LU state\|ld-port\|wbuf" $L | grep -v "core\[[123]\]" | head -4 | cut -c1-600
