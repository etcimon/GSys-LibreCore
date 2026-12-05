import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
remote_py = r'''
import re,os
for tag in ['hyp8-bootwitness-1cpu','hyp8-bootwitness-miswrap-1cpu','hyp8-bootwitness-squashfix3-1cpu','hyp8-bootwitness-squashfix4-1cpu']:
 path=f'/opt/testharness/runs/{tag}/output/run-hyp8.log'
 print('TAG',tag)
 if not os.path.exists(path): print('missing'); continue
 b=open(path,'rb').read()
 marks=[(m.start(),int(m.group(1))) for m in re.finditer(rb'cyc=(\d+)',b)]
 print('size',len(b),'uart_count',b.count(b'[uart]'),'marks',len(marks))
 chars=[]; poss=[]; pos=0
 while True:
  i=b.find(b'[uart] ',pos)
  if i<0: break
  j=i+len(b'[uart] ')
  if j<len(b): chars.append(bytes([b[j]])); poss.append(i)
  pos=j+1
 text=b''.join(chars)
 def cyc_at(x):
  prev=None
  for off,c in marks:
   if off>x: break
   prev=c
  return prev
 print('reconstructed_len',len(text),'tail',repr(text[-60:]))
 for needle in [b'bootconsole [sbi0] enabled',b'Unable to handle kernel paging request',b'Oops [#1]',b'epc : parameq']:
  q=text.find(needle)
  if q>=0: print(needle.decode(errors='replace'),'uartpos',q,'byteoff',poss[q],'nearest_marker_cycle',cyc_at(poss[q]))
  else: print(needle.decode(errors='replace'),'notyet')
'''
try:
 p=r.run('python3 - <<\'PY2\'\n'+remote_py+'\nPY2',check=False,capture=True,timeout=40)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-400:])
finally:r.close()
