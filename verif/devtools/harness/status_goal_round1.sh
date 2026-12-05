echo ===BOPT2===
python3 - <<'PY'
import json,os,time
p='/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/results.json'
try:
 r=json.load(open(p));print('status',r.get('status'),'sourceFiles',r.get('sourceFiles'),'buildrc',r.get('build',{}).get('rc'),'sha',r.get('build',{}).get('modelSha256'))
 print('keys',sorted(r.keys()))
except Exception as e: print('no/invalid results',e)
print('mtime_age',time.time()-os.path.getmtime(p) if os.path.exists(p) else None)
PY
ps auxww | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt2|Vg6lc_testharness|verilator_bin' | grep -v grep | sed -n '1,20p' || true
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/lint-hyp8*.log /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/build-harness.log 2>/dev/null || true
for f in /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/lint-hyp8.log /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/build-harness.log; do [ -f "$f" ] && { echo ---$f; tail -8 "$f"; }; done
echo ===WITNESSES===
python3 - <<'PY'
import json,os,re,glob,time
for tag in ['hyp8-bootwitness-camref-storamicbopt2500','hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-openwrtinitblj12-800','hyp8-bootwitness-camref-openwrtblshzmini64-500']:
 out=f'/opt/testharness/runs/{tag}/output'
 print('\n',tag)
 try:
  txt=open(out+'/run-hyp8.log',errors='replace').read()
  ms=re.findall(r'\[cycprog\].*cyc=(\d+).*retired=(\d+)',txt)
  print('cycles',ms[-1] if ms else 'none','size',os.path.getsize(out+'/run-hyp8.log'))
  errs=re.findall(r'(%Error[^\n]*|Kernel panic[^\n]*|BUG:|Oops|STORAMIC_CKPT[^\n]*error=1[^\n]*)',txt)
  print('errors',errs[-3:] if errs else 'none')
 except Exception as e: print('runlog missing',e)
 try:
  uart=open(out+'/uart.txt',errors='replace').read()
  print('uart tail',repr(uart[-500:]))
 except Exception as e: print('uart missing')
PY
echo ===PROCS===
ps -eo pid,psr,pcpu,etime,args | grep 'Variane_testharness' | grep -v grep | sed -n '1,20p'
