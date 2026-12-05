import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd=r'''for tag in hyp8-net-netboot3-linuxboot hyp8-net-netboot2-linuxboot; do
  d=/opt/testharness/runs/$tag/output
  echo TAG=$tag
  test -f $d/run-hyp8.log && wc -c $d/run-hyp8.log || echo no-log
  grep -aE 'virtio|virtio_net|eth0|panic|Oops|BUG|%Error' $d/run-hyp8.log 2>/dev/null | tail -20 || true
  tail -8 $d/run-hyp8.log 2>/dev/null || true
done
echo SOCLINT; tail -80 /opt/testharness/runs/hyp8-soc-net-lint/lint.log 2>/dev/null || true'''
p=r.run(cmd,capture=True,check=False,timeout=30)
print(p.stdout)
r.close()
