python3 - <<'PY'
p='/opt/testharness/runs/hyp8-net-netboot10-netprobe/output/run-hyp8.log'
data=open(p,'rb').read(); out=[]
for line in data.splitlines():
 q=line.find(b'[uart] ')
 if q>=0 and line[q+7:q+8]: out.append(line[q+7:q+8])
s=b''.join(out).decode(errors='replace')
print(s[-1200:])
print('---cyc---')
for ln in data.splitlines()[-80:]:
 if b'[cycprog]' in ln or b'[ptw-err]' in ln: print(ln.decode(errors='replace')[:220])
PY
