import sys,base64
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
code='''from pathlib import Path
for fn in ["/opt/testharness/smt2pkg/Image-openwrt-nohvc-patched","/opt/testharness/smt2pkg/Image-openwrt-nohvc-zrone","/opt/testharness/smt2pkg/Image-openwrt-norand"]:
 try:b=Path(fn).read_bytes()
 except Exception as e: print(fn,e);continue
 base=0xffffffff80000000
 print(fn,len(b))
 for name,va in [("get_random_u32",0xffffffff8036138a),("get_random_u64",0xffffffff803614a0),("below",0xffffffff8036143e)]:
  off=va-base;print(name,hex(off),b[off:off+16].hex())
'''
enc=base64.b64encode(code.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3',capture=True,check=False,timeout=20);print(p.stdout);r.close()
