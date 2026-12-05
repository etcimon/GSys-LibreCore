r=/opt/testharness/runs/hyp8-net-netboot10-netprobe/output
echo TIME $(date -Is)
ls -l $r/run-fastprobe.log 2>/dev/null || true
echo PROCS
pgrep -af 'hyp8-net-netboot10-netprobe|fastprobe' | head -8 || true
echo MARKERS
for pat in 'random MAC' 'virtio_net' 'eth0' 'login:' 'Kernel panic' 'Oops' 'BUG:'; do printf '%s=' "$pat"; grep -aci "$pat" $r/run-fastprobe.log 2>/dev/null || echo 0; done
echo TAIL
tail -30 $r/run-fastprobe.log 2>/dev/null || true
