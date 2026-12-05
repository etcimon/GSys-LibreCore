import sys, re
sys.path.insert(0,'.devin-tmp')
from qsql_helper import run_remote_py

def fetch(tag):
    code = r'''
import re,sys,os
p='/opt/testharness/runs/%s/output/mc_l3_stride_scan.log'
if not os.path.exists(p):
 print('missing')
 raise SystemExit
cyc=[]
for line in open(p,errors='ignore'):
 if '[cycprog]' in line and 'hart=0 ' in line:
  m=re.search(r'cyc=(\d+).*retired=(\d+)',line)
  if m and int(m.group(2))>1000:
   cyc.append((int(m.group(1)),int(m.group(2))))
print(' '.join('%%d:%%d'%%x for x in cyc))
''' % tag
    out = run_remote_py(code, capture=True) if False else None

# qsql_helper.run_remote_py prints directly; use it inside remote execution instead.
if len(sys.argv) > 1:
    tag=sys.argv[1]
    code = "import re,os\n" + \
        "p='/opt/testharness/runs/%s/output/mc_l3_stride_scan.log'\n" % tag + \
        "cyc=[]\n" + \
        "txt=open(p,errors='ignore').read() if os.path.exists(p) else ''\n" + \
        "for line in txt.splitlines():\n" + \
        " if '[cycprog]' in line and 'hart=0 ' in line:\n" + \
        "  m=re.search(r'cyc=(\d+).*retired=(\d+)',line)\n" + \
        "  if m and int(m.group(2))>1000: cyc.append((int(m.group(1)),int(m.group(2))))\n" + \
        "print('ckpts',' '.join('%d:%d'%x for x in cyc),'pass',('PASS' in txt))\n"
    run_remote_py(code)
else:
    print('usage: scan_ckpts.py TAG')
