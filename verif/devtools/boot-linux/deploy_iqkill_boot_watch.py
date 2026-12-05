import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 script=r'''#!/usr/bin/env python3
import time,re,subprocess,os
watch=[
 ('hyp8-bootwitness-iqkill-1cpu',3132714,80000000),
 ('hyp8-bootwitness-iqkill-long1',3154847,160000000),
]
cycpat=re.compile(r'\[cycprog\].*cyc=(\d+).*retired=(\d+).*last_pc=([0-9a-f]+)')
failpat=re.compile(r'Oops|Kernel panic|bad/missing|invalid opcode|Store/AMO access fault|Load access fault|Load page fault|Store/AMO page fault|UNEXPECTED|ASSERT|%Error|Assertion failed|g6lc_r68_iqleg_head_only')
successpat=re.compile(r'Welcome to|Please press Enter|reboot: Restarting|Run /sbin/init|\ninit:|\nlogin:')
start=time.time(); last={}
while time.time()-start<10*3600:
    anylive=False
    for tag,pid,budget in watch:
        base=f'/opt/testharness/runs/{tag}/output'
        log=base+'/run-hyp8.log'; uart=base+'/uart.txt'; snap=base+'/iqkill-status.txt'
        try: txt=open(log,errors='replace').read()
        except: txt=''
        try: ut=open(uart,errors='replace').read()
        except: ut=''
        ms=list(cycpat.finditer(txt))
        cyc,ret,pc=(int(ms[-1].group(1)),int(ms[-1].group(2)),ms[-1].group(3)) if ms else (0,0,'0')
        fail=failpat.search(txt+'\nUART\n'+ut)
        succ=successpat.search(ut)
        alive=os.path.exists(f'/proc/{pid}')
        anylive = anylive or alive
        status='BOOTING' if alive else 'EXIT'
        sig=''
        if succ: status='SUCCESS_SIG'; sig=succ.group(0).strip()
        if fail: status='FAULT_SIG'; sig=fail.group(0)
        if alive and cyc>=budget: status='CAP_REACHED'
        cur=f'tag={tag} status={status} cycle={cyc} retired={ret} pc={pc} signature={sig} uart_bytes={len(ut)} pid_alive={alive}\n'
        if cur!=last.get(tag):
            tail='\n'.join(txt.splitlines()[-60:]+['---UART---']+ut.splitlines()[-80:])
            open(snap,'w').write(cur+tail)
            last[tag]=cur
    if not anylive:
        break
    time.sleep(20)
'''
 cmd="cat > /tmp/watch_iqkill_boot.py <<'EOF'\n"+script+"\nEOF\nchmod +x /tmp/watch_iqkill_boot.py; nohup python3 /tmp/watch_iqkill_boot.py >/tmp/watch_iqkill_boot.out 2>&1 </dev/null & echo watcher:$!"
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-300:])
finally:r.close()
