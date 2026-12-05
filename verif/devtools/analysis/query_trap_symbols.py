import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote=r'''
import sqlite3,subprocess,bisect,collections
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite');cur=con.cursor()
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
 return (sy[i][1],pc-sy[i][0]) if i>=0 else ('?',0)
for tag in ['hyp8-bootwitness-camref-canonical2500r','hyp8-osbi-scalar-r127m']:
 rid=cur.execute('select id,last_cycle,verdict from run where tag=?',(tag,)).fetchone()[0]
 print('TAG',tag)
 for lo,hi in [(0,99999999999),(1230000000,1331000000),(1331000000,1400000000)]:
  rows=cur.execute('select pc,min(cycle),max(cycle),count(*) from pc_sample where run_id=? and cycle>=? and cycle<? group by pc',(rid,lo,hi)).fetchall()
  agg=collections.Counter(); examples=[]
  for hx,mn,mx,n in rows:
   pc=int(hx,16);s,off=sym(pc)
   if s in ['do_trap_unknown','ret_from_exception','do_page_fault','handle_exception','do_trap_break','do_trap_insn_fault','do_trap_load_fault','do_trap_store_fault','do_trap_insn_misaligned','do_trap_load_misaligned','do_trap_store_misaligned']:
    agg[s]+=n;examples.append((hx,s,off,n,mn,mx))
  print(' window',lo,hi,'agg',dict(agg))
  print(' examples',examples[:20])
'''
enc=base64.b64encode(remote.encode()).decode();r=th.Remote(th.HOST);r.start_master();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=25);print(p.stdout);r.close()
