import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="echo FWFILES; find /opt/testharness/runs/fw1cpu-stage/output -maxdepth 2 -type f -printf '%p %s\n' 2>/dev/null | head -80; echo BUILD; find /opt/testharness/runs/fw1cpu-stage/output -maxdepth 5 -type f \( -name 'vmlinux*' -o -name 'Image*' -o -name '*.elf' \) -printf '%p %s\n' 2>/dev/null | head -100"
 p=r.run(cmd,check=False,capture=True,timeout=25)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-300:])
finally:r.close()
