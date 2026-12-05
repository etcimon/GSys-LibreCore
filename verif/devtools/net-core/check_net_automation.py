import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''ps auxww | grep -E "hyp8-net|linuxboot|ingest|witness|watch" | grep -v grep | sed -n "1,80p"
ls -la /opt/testharness/runs/hyp8-net-netboot2-linuxboot/output 2>/dev/null | sed -n "1,80p"
'''
p=r.run(cmd,capture=True,check=False,timeout=30);print(p.stdout);r.close()
