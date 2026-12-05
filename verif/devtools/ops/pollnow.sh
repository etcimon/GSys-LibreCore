echo FORMAL
ps aux | grep -E "install-formal|cmake --build|ninja -j|cc1plus" | grep -v grep | head -5
tail -3 /opt/testharness/runs/formal-provision-manual/build.log 2>/dev/null
echo WITNESS
for tag in netbootw20quietstrict netbootw21diag8 netbootw22nozero netbootw23nog_nl; do
 d=/opt/testharness/runs/hyp8-netwitness-$tag/output
 echo ===$tag
 ls -l $d 2>/dev/null | grep -E 'uart|run-hyp8' | head -4
 tail -20 $d/uart.log 2>/dev/null | sed -e 's/\x1b\[[0-9;]*m//g' | tail -8
 grep -aE 'NETWIT_|Run /init|virtio_net|virtio_mmio|Kernel panic|Oops|BUG:' $d/uart.log 2>/dev/null | tail -8
 tail -2 $d/run-hyp8.log 2>/dev/null | tail -1
done
