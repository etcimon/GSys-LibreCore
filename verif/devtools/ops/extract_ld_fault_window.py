import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=r'''out=/opt/testharness/runs/hyp8-bootwitness-squashfix3-ldtrace/output
awk '/\[ld-trace\] c=/{x=$0; sub(/^.*c=/,"",x); sub(/ .*/,"",x); if (x+0>=29822000 && x+0<=29824120) print}' "$out/run-hyp8.log" > "$out/fault_window.ld"
wc -l "$out/fault_window.ld"; ls -lh "$out/fault_window.ld"
echo range; head -2 "$out/fault_window.ld"; tail -2 "$out/fault_window.ld"'''
 p=r.run(cmd,check=False,capture=True,timeout=120)
 print(p.stdout[-3000:])
 if p.stderr: print('STDERR',p.stderr[-400:])
finally:r.close()
