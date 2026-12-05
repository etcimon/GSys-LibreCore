"""Extract and interpret [l2svc]/[hwpf]/[hwpft] census lines from a directed-run scan log.
Usage: python extract_census_verdict.py <tag>   (tag e.g. mc-directed-hwpfcensus-t1)"""
import subprocess, sys, os, re

def run(cmd):
    env = dict(os.environ, PYTHONUTF8='1')
    r = subprocess.run(['python', 'verif/regress/remote/testharness_proxy.py', 'shell', cmd],
                       capture_output=True, text=True, env=env, cwd=r'E:\cva6')
    return r.stdout

tag = sys.argv[1] if len(sys.argv) > 1 else 'mc-directed-hwpfcensus-t1'
log = f'/opt/testharness/runs/{tag}/output/mc_l3_stride_scan.log'
out = run(f'grep -hE "\[l2svc\]|\[hwpf\]|\[hwpft\]|mc_cache|stall-census. final cyc|tohost" {log} 2>/dev/null | tail -60')
lines = [l for l in out.splitlines() if l.startswith('[') or l.startswith('***')]
print(f'== {tag} scan census extraction ==')
for l in lines:
    print(l[:230])

# interpretation
txt = '\n'.join(lines)
m = re.findall(r'\[l2svc\] final \S+ cyc=(\d+) serve=(\d+)/(\d+) hit=(\d+)/(\d+) idleP=(\d+) npNF=(\d+) npF=(\d+) tag=(\d+) hw=(\d+) oth=(\d+) sdone=(\d+) hdone=(\d+)', txt)
if m:
    cyc, serve, sstall, hit, hstall, idlep, npnf, npf, tagc, hw, oth, sdone, hdone = [int(x) for x in m[0]]
    print(f'\n[l2svc verdict] cyc={cyc}')
    print(f'  serve occupancy: {serve}/{cyc} = {100*serve/max(cyc,1):.1f}%  (stall-within-serve {100*sstall/max(serve,1):.1f}%)')
    if sdone: print(f'  per-serve: {serve/max(sdone,1):.1f} cy/burst over {sdone} serves (8 beats ideal)')
    print(f'  idle+serve-pending (arbitration bubbles): {100*idlep/max(cyc,1):.2f}%')
    print(f'  idle, nothing pending, fills in flight (fill starvation): {100*npf/max(cyc,1):.2f}%')
    print(f'  idle, nothing in flight at all (demand starvation): {100*npnf/max(cyc,1):.2f}%')
    print(f'  tag-lookup occupancy: {100*tagc/max(cyc,1):.1f}%  other: {100*oth/max(cyc,1):.1f}%')
mm = re.findall(r'\[hwpf\] final \S+ cyc=(\d+) trig=(\d+) req=(\d+) rsp=(\d+) done=(\d+) snoopwait=(\d+) capwait=(\d+) idle=(\d+)', txt)
if mm:
    print(f'\n[hwpf verdict] {len(mm)} engine(s):')
    for e in mm[:4]:
        cyc, trig, req, rsp, done, swait, capwait, idle = [int(x) for x in e]
        print(f'  trig={trig} req={req} rsp={rsp} done={done} snoopwait={100*swait/max(cyc,1):.0f}% capwait={capwait} idle={100*idle/max(cyc,1):.0f}%')
        if trig == 0: print('    -> NEVER TRIGGERED: match path or trainer broken')
        elif req == 0: print('    -> triggers but never issues: arbitration starvation')
        elif int(swait) > int(cyc)//2 and done > 0: print('    -> retrigger race signature: completes programs then waits in SNOOP')
mt = re.findall(r'\[hwpft\] final \S+ cyc=(\d+) fire=(\d+) fwd=(\d+) arm=(\d+) disarm=(\d+)', txt)
if mt:
    cyc, fire, fwd, arm, disarm = [int(x) for x in mt[0]]
    print(f'\n[hwpft verdict] fire={fire} fwd={fwd} arm={arm} disarm={disarm}')
    if arm == 0 and fire > 1000: print('  -> TRAINER NEVER ARMS: stride detection fails (OoO scrambling?)')
    elif arm > 0: print(f'  -> trainer arms; compare with engine trig')
