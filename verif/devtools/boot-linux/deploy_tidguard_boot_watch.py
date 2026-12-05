import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 script=r'''#!/usr/bin/env python3
import time,re,os,subprocess
out='/opt/testharness/runs/hyp8-bootwitness-tidguard-1cpu/output/run-hyp8.log'
snap='/opt/testharness/runs/hyp8-bootwitness-tidguard-1cpu/output/tidguard-verdict.txt'
pat=re.compile(r'cyc=(\d+)')
failpat=re.compile(r'bad/missing|invalid opcode|Store/AMO access fault|Load access fault|Load page fault|Store/AMO page fault|UNEXPECTED|ASSERT|%Error')
start=time.time()
while time.time()-start<5*3600:
    txt=''
    try: txt=open(out,errors='replace').read()
    except: pass
    cyc=0
    for m in pat.finditer(txt): cyc=max(cyc,int(m.group(1)))
    fail=failpat.search(txt)
    proc=subprocess.run(['sh','-c',"ps -eo cmd | grep 'hyp8-bootwitness-tidguard-1cpu\|fw_payload.elf' | grep -v grep | head -1"],capture_output=True,text=True)
    alive=bool(proc.stdout.strip())
    if fail or cyc>=35500000 or not alive:
        verdict='FAIL' if fail else ('WINDOW_PASS' if cyc>=35500000 else 'EXIT')
        line=(fail.group(0) if fail else '')
        tail='\n'.join(txt.splitlines()[-180:])
        open(snap,'w').write(f'verdict={verdict} cycle={cyc} signature={line}\n'+tail)
        break
    time.sleep(20)
else:
    open(snap,'w').write('verdict=TIMEOUT cycle=%d\n'%cyc)
'''
 cmd="cat > /tmp/watch_tidguard_boot.py <<'EOF'\n"+script+"\nEOF\nchmod +x /tmp/watch_tidguard_boot.py; nohup python3 /tmp/watch_tidguard_boot.py >/tmp/watch_tidguard_boot.out 2>&1 </dev/null & echo watcher:$!"
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout,p.stderr[-300:])
finally:r.close()
