import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 script=r'''#!/usr/bin/env python3
import time,re,subprocess,os
log='/opt/testharness/runs/hyp8-bootwitness-sfencefix-1cpu/output/run-hyp8.log'
uart='/opt/testharness/runs/hyp8-bootwitness-sfencefix-1cpu/output/uart.txt'
snap='/opt/testharness/runs/hyp8-bootwitness-sfencefix-1cpu/output/sfencefix-status.txt'
cycpat=re.compile(r'cyc=(\d+)')
failpat=re.compile(r'Oops|Kernel panic|bad/missing|invalid opcode|Store/AMO access fault|Load access fault|Load page fault|Store/AMO page fault|UNEXPECTED|ASSERT|%Error')
successpat=re.compile(r'Welcome to|Please press Enter|OpenWrt|reboot: Restarting|Run /sbin/init|init:')
start=time.time(); last=''
while time.time()-start<8*3600:
    txt=''
    try: txt=open(log,errors='replace').read()
    except: pass
    ut=''
    try: ut=open(uart,errors='replace').read()
    except: pass
    cyc=0
    for m in cycpat.finditer(txt): cyc=max(cyc,int(m.group(1)))
    fail=failpat.search(txt+('\nUART\n'+ut))
    succ=successpat.search(ut)
    proc=subprocess.run(['sh','-c',"ps -eo cmd | grep 'hyp8-integ-poshead-sfencefix/output/model/Variane_testharness' | grep fw_payload | grep -v grep | head -1"],capture_output=True,text=True)
    alive=bool(proc.stdout.strip())
    status='BOOTING'
    sig=''
    if succ: status='SUCCESS_SIG'; sig=succ.group(0)
    if fail: status='FAULT_SIG'; sig=fail.group(0)
    if not alive: status='EXIT'
    cur=f'status={status} cycle={cyc} signature={sig} uart_bytes={len(ut)}\n'
    if cur!=last:
        tail='\n'.join((txt.splitlines()[-80:]+['---UART---']+ut.splitlines()[-80:]))
        open(snap,'w').write(cur+tail)
        last=cur
    if status in ('FAULT_SIG','SUCCESS_SIG','EXIT') and cyc>1000000:
        break
    time.sleep(20)
'''
 cmd="cat > /tmp/watch_sfencefix_boot.py <<'EOF'\n"+script+"\nEOF\nchmod +x /tmp/watch_sfencefix_boot.py; nohup python3 /tmp/watch_sfencefix_boot.py >/tmp/watch_sfencefix_boot.out 2>&1 </dev/null & echo watcher:$!"
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout,p.stderr[-300:])
finally:r.close()
