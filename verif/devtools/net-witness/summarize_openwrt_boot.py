"""Summarize hyp8 OpenWrt boot witnesses from remote run artifacts."""
import sys,re,json
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th

def main(tags):
    r=th.Remote(th.HOST);r.start_master()
    remote=r'''import re,json,sys
tags=sys.argv[1:]
out={}
for d in tags:
 base='/opt/testharness/runs/'+d+'/output/'
 rec={'tag':d}
 try: log=open(base+'run-hyp8.log',errors='replace').read()
 except: log=''
 try: uart=open(base+'uart.txt',errors='replace').read()
 except: uart=''
 rows=re.findall(r'cyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)',log)
 if rows:
  rec['cycles']=int(rows[-1][0]);rec['retired']=int(rows[-1][1]);rec['last_pc']=rows[-1][2]
 rec['uart_len']=len(uart)
 for name,pat in {
  'opensbi':'OpenSBI v', 'memory':'Memory:', 'slub':'SLUB:', 'crng':'random: crng init done',
  'init':'Run /init', 'procd':'procd: - init -', 'shell':'Please press Enter to activate this console',
  'panic':'Kernel panic', 'oops':'Oops'}.items():
  i=uart.find(pat);rec[name]=i>=0;rec[name+'_pos']=i
 for name,pat in {'verilator_error':'%Error','r68':'g6lc_r68','assert':'ASSERT'}.items():
  rec[name]=pat in log
 rec['uart_tail']=uart[-1200:]
 out[d]=rec
print(json.dumps(out,sort_keys=True))
'''
    import base64
    enc=base64.b64encode(remote.encode()).decode()
    cmd="echo "+enc+" | base64 -d | python3 - "+" ".join(tags)
    p=r.run(cmd,check=False,capture=True,timeout=30)
    r.close()
    if p.returncode or not p.stdout.strip():
        print('remote summary failed',p.stderr[-500:]);return 1
    data=json.loads(p.stdout)
    print(json.dumps(data,indent=2,sort_keys=True))
    return 0
if __name__=='__main__':
    raise SystemExit(main(sys.argv[1:] or ['hyp8-bootwitness-iqkill-norand64','hyp8-bootwitness-iqkill-canonical400','hyp8-bootwitness-iqkill-openwrt-norand']))
