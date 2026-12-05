set -x
for p in $(pgrep -f 'hyp8-integ-poshead-camref2-storamic-bopt4' || true); do taskset -pc 5,11 $p 2>/dev/null || true; done
set -eu
WTAG=hyp8-bootwitness-camref-storamicbopt4-2500
ITAG=hyp8-integ-poshead-camref2-storamic-bopt4
WD=/opt/testharness/runs/$WTAG/output
mkdir -p "$WD"
cat > "$WD/watch_launch.py" <<'PY'
#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
import hashlib, json, os, shutil, subprocess, time
from pathlib import Path
RUNS=Path('/opt/testharness/runs')
ITAG='hyp8-integ-poshead-camref2-storamic-bopt4'
WTAG='hyp8-bootwitness-camref-storamicbopt4-2500'
INT=RUNS/ITAG/'output'
OUT=RUNS/WTAG/'output'
FW_SHA='46f7fbe3e10e0f1a55c62ddb58fd114b8e207cb1d65a83a8f69c5bddf7e43efc'
TOHOST='0x80041730'
BUDGET='2500000000'

def sha(p):
    h=hashlib.sha256()
    with p.open('rb') as f:
        for b in iter(lambda:f.read(1<<20),b''):
            h.update(b)
    return h.hexdigest()

def integration_running():
    try:
        out=subprocess.check_output(['pgrep','-af','run_hyp8_integration.py'],text=True)
    except subprocess.CalledProcessError:
        return False
    return ITAG in out

def main():
    OUT.mkdir(parents=True,exist_ok=True)
    deadline=time.time()+8*3600
    model=INT/'model'/'Variane_testharness'
    results_p=INT/'results.json'
    while time.time()<deadline:
        if (OUT/'witness.json').exists():
            print('witness already launched',flush=True)
            return 0
        results=None
        if results_p.is_file():
            try:
                results=json.loads(results_p.read_text())
            except Exception as e:
                print('results not ready:',e,flush=True)
                time.sleep(20)
                continue
        if results and results.get('status')=='build_complete' and results.get('build',{}).get('rc')==0 and model.is_file():
            msha=results['build'].get('modelSha256')
            got=sha(model)
            if got!=msha:
                print('model sha mismatch',got,msha,flush=True)
                return 2
            elf=None
            for cand in sorted(RUNS.glob('*/output/**/fw_payload.elf')):
                try:
                    if sha(cand)==FW_SHA:
                        elf=cand
                        break
                except OSError:
                    pass
            if elf is None:
                print('canonical firmware missing',flush=True)
                return 3
            exe=[str(model)]
            if shutil.which('stdbuf'):
                exe=['stdbuf','-oL',str(model)]
            if shutil.which('taskset'):
                exe=['taskset','-c','5,11',*exe]
            cmd=[*exe,f'+tohost_addr={TOHOST}','+debug_disable',f'+max-cycles={BUDGET}',
                 f'+time_out={BUDGET}','+rvfi_notrace','+core_notrace','+smt_progress',
                 '+smt_cyc_progress=50000','+stall_census','+hang_dump=2000','+smt_stats',
                 '+storamic_ckpt_trace','+storamic_ckpt_report',str(elf)]
            env=dict(os.environ)
            env['G6LC_SIM_THREADS']='2'
            p=subprocess.Popen(cmd,stdout=(OUT/'run-hyp8.log').open('w'),stderr=subprocess.STDOUT,
                               cwd=OUT,start_new_session=True,env=env)
            rec={'intTag':ITAG,'modelSha256':msha,'elf':str(elf),'elfSha256':FW_SHA,
                 'argv':cmd,'pid':p.pid,'budget':BUDGET,'variant':'native-checkpoint-full-memory-scalar-clkskip-lua-pgo',
                 'storamic':{'checkpoint':True,'io':True,'model':True,'words':33554432,
                             'memoryBytes':268435456,'timeout':'saturated-32bit','initialBootPowerCut':False},
                 'pgo':{'trainingTrace':False,'trainingCycles':2000000},'simulatorOptimization':{'luaPolicy':'hyp8_scalar_perf.lua','clockSkip':'sink','assertions':'enabled'}}
            (OUT/'witness.json').write_text(json.dumps(rec,indent=2))
            print('launched pid=%d model=%s elf=%s'%(p.pid,msha,elf),flush=True)
            return 0
        if results and results.get('status') not in (None,'running','build_complete') and not integration_running():
            print('integration ended with status',results.get('status'),flush=True)
            return 7
        if not integration_running() and not model.is_file():
            print('integration process exited before model appeared',flush=True)
            return 5
        time.sleep(60)
    print('watcher deadline expired',flush=True)
    return 6
if __name__=='__main__':
    raise SystemExit(main())
PY
chmod +x "$WD/watch_launch.py"
if ! pgrep -f "$WD/watch_launch.py" >/dev/null 2>&1; then
  nohup python3 "$WD/watch_launch.py" > "$WD/watch.log" 2>&1 < /dev/null &
  echo $! > "$WD/watch.pid"
fi
echo watcher_pid=$(cat "$WD/watch.pid" 2>/dev/null || echo unknown)
ls -l "$WD/watch_launch.py" "$WD/watch.log" 2>/dev/null || true
