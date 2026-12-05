python3 - <<'PY'
import re, os
p='/opt/testharness/runs/hyp8-net-netboot10-netprobe/output/run-hyp8.log'
data=open(p,'rb').read()
out=[]
for line in data.splitlines():
 q=line.find(b'[uart] ')
 if q>=0 and line[q+7:q+8]: out.append(line[q+7:q+8])
s=b''.join(out).decode(errors='replace')
low=s.lower()
print('logbytes',len(data),'uartchars',len(s),'lines',s.count('\n'))
for key in ['opensbi','linux version','bootconsole','virtio','random mac','eth0','login:','panic','oops','bug','freeing unused kernel','initcall','clocksource','net:']:
 print(key,low.find(key),'count',low.count(key))
print('TAIL_START')
print(s[-3500:])
print('TAIL_END')
# cycle progress and simulation speed markers from raw log
for pat in [b'[cycprog]',b'[stall]',b'[hang']:
 idx=data.rfind(pat)
 print('raw marker',pat,idx, data[idx:idx+300].decode(errors='replace') if idx>=0 else '')
PY
