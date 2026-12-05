r=/opt/testharness/runs/hyp8-net-netboot10-netprobe/output
echo UARTSIZE $(stat -c '%s %y' $r/uart.txt 2>/dev/null)
echo UARTTAIL; tail -80 $r/uart.txt 2>/dev/null || true
echo LOGTAIL; tail -12 $r/run-hyp8.log 2>/dev/null || true
echo MARKERS
for pat in 'random MAC' 'virtio' 'eth0' 'login:' 'Kernel panic' 'Oops' 'BUG:' 'NET:' 'virtio_mmio'; do printf '%s=' "$pat"; grep -aci "$pat" $r/run-hyp8.log 2>/dev/null || echo 0; done
