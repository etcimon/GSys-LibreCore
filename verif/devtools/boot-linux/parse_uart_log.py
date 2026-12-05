#!/usr/bin/env python3
import sys,re
from pathlib import Path
p=Path(sys.argv[1])
data=p.read_bytes()
out=[]
for line in data.splitlines():
    if b'[uart]' not in line:
        continue
    pre=line.split(b'[uart]',1)[0]
    if pre:
        out.append(pre[:1])
    else:
        out.append(b'\n')
s=b''.join(out).decode('utf-8','replace')
print('uart_len',len(s))
print('TAIL_BEGIN')
print(s[-5000:])
print('TAIL_END')
low=s.lower()
for x in ['opensbi','linux version','virtio','random mac','eth0','login','panic','oops','bug']:
    print('hit',x,low.find(x), 'count', low.count(x))
