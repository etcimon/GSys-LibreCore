import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd=r'''set -e
# Stop the canonical-time 160M witness: the HZ/timebase analysis proves it cannot
# reach even the best-case CRNG-ready epoch before its cap. Preserve its files.
if [ -d /proc/3154847 ]; then kill -TERM 3154847 2>/dev/null || true; echo stopped-long1; else echo long1-already-exited; fi
if [ -d /proc/3166125 ]; then kill -TERM 3166125 2>/dev/null || true; echo stopped-old-watcher; fi
cat > /tmp/watch_iqkill_fasttime.py <<'RW'
import time,re,os,signal
base='/opt/testharness/runs/hyp8-bootwitness-iqkill-fasttime/output'
out='/tmp/watch_iqkill_fasttime.out'
start=time.time()
while True:
    try:
        txt=open(base+'/run-hyp8.log',errors='replace').read() if os.path.exists(base+'/run-hyp8.log') else ''
        uart=open(base+'/uart.txt','rb').read() if os.path.exists(base+'/uart.txt') else b''
        ms=re.findall(r'\[cycprog\].*cyc=(\d+).*retired=(\d+).*last_pc=([0-9a-f]+)',txt)
        cyc=ret=0; pc=''
        if ms: cyc=int(ms[-1][0]); ret=int(ms[-1][1]); pc=ms[-1][2]
        pid_alive=os.path.exists('/proc/3184422')
        sig=[]
        for s in [b'Freeing unused kernel image',b'Run /sbin/init',b'login:',b'random: crng init done',b'Oops',b'panic',b'Kernel panic']:
            if s in uart: sig.append(s.decode(errors='replace'))
        for s in ['%Error','assertion','g6lc_r68','cycle budget reached']:
            if s.encode() in txt.encode(): sig.append(s)
        line=f't={int(time.time()-start)} cycle={cyc} retired={ret} pc={pc} uart={len(uart)} alive={pid_alive} sig={"|".join(sig)}\n'
        with open(out,'a') as f: f.write(line)
        if (not pid_alive) or b'login:' in uart or b'Kernel panic' in uart or 'cycle budget reached' in txt:
            with open(out,'a') as f: f.write('WATCH_DONE\n')
            break
    except Exception as e:
        with open(out,'a') as f: f.write('watcherr '+repr(e)+'\n')
    time.sleep(60)
RW
rm -f /tmp/watch_iqkill_fasttime.out
nohup python3 /tmp/watch_iqkill_fasttime.py >/tmp/watch_iqkill_fasttime.nohup 2>&1 & echo watcher=$!
ps -eo pid,stat,etime,cmd | grep -E '3154847|3184422|watch_iqkill' | grep -v grep || true
'''
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()
