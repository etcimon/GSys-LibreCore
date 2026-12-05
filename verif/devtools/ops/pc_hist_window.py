import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
if len(sys.argv)<4:
 print('usage: pc_hist_window.py TAG START_CYCLE END_CYCLE [TOP]');raise SystemExit(2)
tag,start,end=sys.argv[1],int(sys.argv[2]),int(sys.argv[3]);top=int(sys.argv[4]) if len(sys.argv)>4 else 20
remote=r"""
import sqlite3,subprocess,bisect,collections
TAG=__TAG__;START=__START__;END=__END__;TOP=__TOP__
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite');cur=con.cursor()
row=cur.execute('select id,last_cycle,verdict from run where tag=?',(TAG,)).fetchone()
print('run',row,'window',START,END)
if not row:raise SystemExit
rid=row[0]
rows=cur.execute('select pc,count(*) from pc_sample where run_id=? and cycle>=? and cycle<? group by pc order by count(*) desc limit 300',(rid,START,END)).fetchall()
total=cur.execute('select count(*) from pc_sample where run_id=? and cycle>=? and cycle<?',(rid,START,END)).fetchone()[0]
print('samples',total,'unique_returned',len(rows))
base='/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux'
out=subprocess.run(['/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm','-n',base],capture_output=True,text=True).stdout
sy=[]
for ln in out.splitlines():
 p=ln.split()
 if len(p)>=3:
  try:sy.append((int(p[0],16),p[2]))
  except:pass
sy.sort();ad=[x[0] for x in sy]
def sym(pc):
 i=bisect.bisect_right(ad,pc)-1
 if i<0:return ('?',0)
 return (sy[i][1],pc-sy[i][0])
agg=collections.Counter()
exact=[]
for hx,n in rows:
 try:pc=int(hx,16)
 except:continue
 s,off=sym(pc);agg[s]+=n;exact.append((hx,s,off,n))
print('top_symbols')
for s,n in agg.most_common(TOP):print(n,s)
print('top_exact')
for hx,s,off,n in exact[:TOP]:print(n,hx,s,hex(off))
"""
for a,b in [('__TAG__',repr(tag)),('__START__',str(start)),('__END__',str(end)),('__TOP__',str(top))]:remote=remote.replace(a,b)
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=25);print(p.stdout);r.close()
