import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
cmd=r'''
echo ===WITNESS_OUTPUT_LOGS===
for tag in hyp8-witness-zicclsmfix hyp8-witness-zicclsm-all3 hyp8-witness-zicclsm-all4; do
  echo ---$tag---
  for f in /opt/testharness/runs/$tag/output/run-hyp8.log /opt/testharness/runs/$tag/output/*.log; do
    [ -f "$f" ] || continue
    echo FILE $f $(stat -c '%s bytes mtime=%y' "$f")
    grep -E '\[cycprog\]|\[mc_verdict\]|\[uart\]|OpenSBI|Linux version|TERMINATED|FAILED|SUCCESS' "$f" | tail -8 || true
  done
done
echo ===SMODE_OUTPUT_FILES===
for d in mc-smode-tlb-t1 mc-smode-diag-t1 mc-smode-npart1-t1; do
 echo ---$d---
 find /opt/testharness/runs/$d/output -maxdepth 2 -type f -printf '%p %s\n' 2>/dev/null | head -20
 for f in /opt/testharness/runs/$d/output/*.log /opt/testharness/runs/$d/output/*/*.log; do
   [ -f "$f" ] || continue
   echo FILE $f
   tail -30 "$f" | grep -E 'PASS|FAIL|SUCCESS|Error|assert|TERMINATED|mismatch|tohost|exception|ptw|tlb' || true
 done
done
'''
rem=th.Remote(th.HOST)
try:
 rem.start_master(); p=rem.run(cmd,check=False,capture=True,timeout=50)
 print(p.stdout)
 if p.stderr: print(p.stderr,file=sys.stderr)
finally: rem.close()
