import sys,time,re
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAGS=['hyp8-bootwitness-camref-openwrt64sbi1mup','hyp8-bootwitness-camref-openwrt64sbi4mupzrnlvc1','hyp8-bootwitness-camref-canonical800r']
PATS=['unaligned accesses are','SCSI','usb','pps','PTP','EDAC','vgaarb','clocksource: Switched','PF_INET','Run /init','init: Console is alive','procd:','Please press Enter',"can't access tty",'Kernel panic','Oops','BUG:']
minutes=float(sys.argv[1]) if len(sys.argv)>1 else 10
r=th.Remote(th.HOST);r.start_master()
def snap():
    out={}
    for d in TAGS:
        p=r.run("grep cycprog /opt/testharness/runs/%s/output/run-hyp8.log|tail -1"%d,capture=True,check=False,timeout=10)
        m=re.search(r"cyc=(\d+).*retired=(\d+).*last_pc=(\S+)",p.stdout)
        u=r.run("cat /opt/testharness/runs/%s/output/uart.txt 2>/dev/null"%d,capture=True,check=False,timeout=10).stdout
        lines=[x.strip() for x in u.splitlines() if x.strip()]
        out[d]={'cyc':int(m.group(1)) if m else 0,'ret':int(m.group(2)) if m else 0,'pc':m.group(3) if m else '?','uart':u,'lines':lines}
    return out
cur=snap(); seen={(d,pat) for d in TAGS for pat in PATS if pat in cur[d]['uart']}
start=time.time();lastcyc={d:cur[d]['cyc'] for d in TAGS}
print('start',time.strftime('%T'),{d:cur[d]['cyc'] for d in TAGS},flush=True)
while time.time()-start < minutes*60:
    time.sleep(30)
    try: cur=snap()
    except Exception as e:
        print('poll-error',repr(e),flush=True);continue
    now=[]
    for d in TAGS:
        x=cur[d]; short=d.replace('hyp8-bootwitness-camref-','')
        rate=(x['cyc']-lastcyc.get(d,x['cyc']))/30/1000
        lastcyc[d]=x['cyc']
        last=x['lines'][-1][:95] if x['lines'] else '-'
        now.append('%s %.2fM %.1fk/s %s'%(short,x['cyc']/1e6,rate,last))
        for pat in PATS:
            if (d,pat) not in seen and pat in x['uart']:
                line=next((z for z in reversed(x['lines']) if pat in z),'')
                print('MILESTONE',time.strftime('%T'),d,pat,'cyc',x['cyc'],line[:180],flush=True)
                seen.add((d,pat))
    print('STATUS',time.strftime('%T'),' | '.join(now),flush=True)
r.close()
