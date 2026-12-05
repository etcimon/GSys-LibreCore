import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''from pathlib import Path
p=Path("/opt/testharness/runs/fw1cpu-openwrt-norand/output/fw_payload.elf").read_bytes()
magic=bytes.fromhex("d00dfeed")
pos=[];i=0
while len(pos)<10:
 j=p.find(magic,i)
 if j<0: break
 pos.append(j);i=j+1
print("fdt magic positions",list(map(hex,pos)))
for j in pos[:5]:
 if j+8<=len(p): print(hex(j),"size",hex(int.from_bytes(p[j+4:j+8],"big")))
print("timebase125 count",p.count((12500000).to_bytes(4,"big")),"timebase32768 count",p.count((32768).to_bytes(4,"big")))
print("mem256 count",p.count(bytes.fromhex("00000000800000000000000010000000")))
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+' | base64 -d | python3',capture=True,check=False,timeout=20);print(p.stdout);r.close()
