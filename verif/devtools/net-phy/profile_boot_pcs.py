import subprocess,sys,re
from collections import Counter
tag=sys.argv[1] if len(sys.argv)>1 else 'hyp8-bootwitness-camref-openwrt64sbi1mup'
lo=float(sys.argv[2]) if len(sys.argv)>2 else 94.0
out=subprocess.run(['python3','.devin-tmp/symbolize_openwrt_pcs.py',tag,'norand'],cwd='/mnt/e/cva6',capture_output=True,text=True).stdout
rows=[]
for l in out.splitlines():
 m=re.match(r'\s*([0-9.]+)M\s+ret=\d+\s+pc=\S+\s+(\S+)',l)
 if m and float(m.group(1))>=lo: rows.append(m.group(2))
c=Counter(x.split('+')[0] for x in rows)
print('samples',len(rows))
for k,v in c.most_common(25): print(v,k)
