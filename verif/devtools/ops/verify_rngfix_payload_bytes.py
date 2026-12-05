import sys,base64
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
code='''from pathlib import Path
b=Path("/opt/testharness/runs/fw1cpu-openwrt-initrngfix12/output/fw_payload.elf").read_bytes()
orig=bytes.fromhex("397122f806fc800097c7170183a76731")
zero=bytes.fromhex("130500006780000097c7170183a76731")
print("len",len(b),"orig_scalar_context",b.count(orig),"zero_scalar_context",b.count(zero),"sha_ok")
'''
enc=base64.b64encode(code.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3',capture=True,check=False,timeout=20);print(p.stdout);r.close()
