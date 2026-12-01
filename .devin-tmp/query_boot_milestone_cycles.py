import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG=sys.argv[1] if len(sys.argv)>1 else 'hyp8-bootwitness-camref-openwrtblshzfast500'
remote='''
import sqlite3,re
TAG=TAGREP
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
rows=con.execute("select u.cycle,u.text from uart u join run r on u.run_id=r.id where r.tag=? order by u.line_no",(TAG,)).fetchall()
pats=['SLUB:','smp: Brought','clocksource: jiffies','futex','NET: Registered PF_NETLINK','unaligned','EDAC','vgaarb','Switched to clocksource','PF_UNIX','PCI: CLS','Unpacking initramfs','Run /init','Please press Enter']
for pat in pats:
 hit=[(c,t.strip()) for c,t in rows if pat.lower() in t.lower()]
 print(pat, hit[:2])
'''.replace('TAGREP',repr(TAG))
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>/dev/null',capture=True,check=False,timeout=15);print(p.stdout);r.close()
