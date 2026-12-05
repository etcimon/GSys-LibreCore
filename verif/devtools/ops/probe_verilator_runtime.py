import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
cmd='''for d in /opt/testharness/toolchains/verilator-v5.008* /opt/testharness/src/verilator*; do f="$d/include/verilated_funcs.h"; if [ -f "$f" ]; then h=$(sha256sum "$f"|awk '{print $1}'); echo "$h $d"; fi; done'''
enc=base64.b64encode(cmd.encode()).decode()
r=th.Remote(th.HOST);r.start_master()
p=r.run('echo '+enc+'|base64 -d|bash',capture=True,check=False,timeout=20)
print(p.stdout)
print('rc',p.returncode,p.stderr[-200:])
r.close()
