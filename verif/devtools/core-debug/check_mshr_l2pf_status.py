import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd='''uptime
for w in hyp8-witness-l3pf4xpgqr-mshr4only hyp8-witness-l3pf4xpgqr-l2pfonly; do
  printf "$w objs="; find /opt/testharness/runs/$w/output/model -name '*.o' 2>/dev/null | wc -l
  printf " bin="; test -f /opt/testharness/runs/$w/output/model/Variane_testharness && echo yes || echo no
  printf " proc="; pgrep -f "$w" >/dev/null && echo yes || echo no
done
pgrep -af 'mc-directed-l2pfm4-t1' | grep -v pgrep | head -2
'''
p=r.run(cmd,check=False,capture=True,timeout=35)
print(p.stdout,end='')
if p.stderr: print('STDERR',p.stderr[:500])
r.close()
