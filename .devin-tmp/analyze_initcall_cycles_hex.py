import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG=sys.argv[1] if len(sys.argv)>1 else 'hyp8-bootwitness-camref-openwrtinitxsstc12-800'
remote=r'''
import sqlite3,re,bisect,subprocess
TAG=TAGREP
base='/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93'
nm='/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm'
out=subprocess.run([nm,'-n',base+'/vmlinux'],capture_output=True,text=True).stdout
syms=[]
for ln in out.splitlines():
 p=ln.split()
 if len(p)>=3:
  try:syms.append((int(p[0],16),p[2]))
  except:pass
syms.sort();addrs=[x[0] for x in syms]
def sym(a):
 i=bisect.bisect_right(addrs,a)-1
 if i<0:return '?'
 n=syms[i][1];d=a-syms[i][0]
 return n+(('+'+hex(d)) if d else '')
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
rows=con.execute("select u.cycle,u.ktime,u.text from uart u join run r on u.run_id=r.id where r.tag=? order by u.line_no",(TAG,)).fetchall()
print('uart_rows',len(rows))
calls={};done=[]
for cyc,kt,text in rows:
 m=re.search(r'calling\s+((?:0x)?[0-9a-fA-F]{8,16})\s+@\s+(\d+)',text)
 if m:
  calls[int(m.group(1),16)]=(cyc,kt,text);continue
 m=re.search(r'initcall\s+((?:0x)?[0-9a-fA-F]{8,16}) returned (-?\d+) after (\d+) usecs',text)
 if m:
  a=int(m.group(1),16);start=calls.get(a);dc=cyc-start[0] if start else -1
  done.append((dc,int(m.group(3)),sym(a),int(m.group(2)),cyc,start[0] if start else 0,hex(a)))
# derive pending by tracking returned addresses
# derive pending by tracking returned addresses separately
retset=set()
for cyc,kt,text in rows:
 m=re.search(r'initcall\s+((?:0x)?[0-9a-fA-F]{8,16}) returned',text)
 if m:retset.add(int(m.group(1),16))
print('pending_count',len(set(calls)-retset))
print('top by core cycles: dcyc usecs symbol rc endcyc startcyc addr')
for x in sorted(done,reverse=True)[:35]:print(*x)
print('pending oldest: startcyc symbol addr')
for a,st in sorted((a,v) for a,v in calls.items() if a not in retset)[:20]:print(st[0],sym(a),hex(a))
'''.replace('TAGREP',repr(TAG))
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>/dev/null',capture=True,check=False,timeout=25);print(p.stdout);r.close()
