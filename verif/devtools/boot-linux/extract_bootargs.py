import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd=r'''
for t in hyp8-bootwitness-camref-openwrtinitblj12-800 hyp8-bootwitness-camref-openwrtinitxrd64-800 hyp8-bootwitness-camref-openwrtinitxrdl7-800; do echo ===$t; grep -m1 'Kernel command line' /opt/testharness/runs/$t/output/uart.txt 2>/dev/null|sed 's/^.*Kernel command line: //';done
'''
p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
