import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''from pathlib import Path
A=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf').read_bytes()
B=Path('/opt/testharness/smt2pkg/out/fw_payload.elf').read_bytes()
n=65943560
x=A[0x27000:0x27000+n];y=B[0x27000:0x27000+n]
print('payload prefix same',x==y,'extra',B[0x27000+n:0x27000+n+32].hex())
print('firstdiff',next((i for i,(a,b) in enumerate(zip(x,y)) if a!=b),None))
'''
r=th.Remote(th.HOST);r.start_master()
p=r.run('python3 -c '+repr(remote),check=False,capture=True,timeout=20)
print(p.stdout);print(p.stderr[-300:])
r.close()
