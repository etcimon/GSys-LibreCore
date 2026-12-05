from pathlib import Path
hits=[]
for p in Path('/opt/testharness/runs').glob('*/output/uart.txt'):
    try:
        b=p.read_bytes()
    except Exception:
        continue
    if b'shpchp' in b and (b'Run /init' in b or b'Freeing unused kernel' in b or b'login:' in b):
        i=b.find(b'shpchp')
        hits.append((str(p),len(b),repr(b[max(0,i-200):i+1000])))
print('HITS',len(hits))
for h in hits[-12:]:
    print('PATH',h[0],'SIZE',h[1])
    print(h[2])
