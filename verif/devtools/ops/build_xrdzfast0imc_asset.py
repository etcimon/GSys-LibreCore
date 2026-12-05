import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
prep=r'''
from pathlib import Path
src=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zempty-xrd64')
dst=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zempty-xrd64-mvmemcpy')
b=bytearray(src.read_bytes())
seq=bytes.fromhex('aa8f93360608ddee93f67f0013f77500639ae60a')
pos=[];st=0
while True:
 i=bytes(b).find(seq,st)
 if i<0:break
 pos.append(i);st=i+1
if pos!=[0x657788]:raise SystemExit('unexpected memcpy positions '+repr(pos))
branch=0x657798
old=bytes.fromhex('639ae60a')  # bne a3,a4,+0xb4 (fall back to small memcpy loop)
new=bytes.fromhex('6394e60e')  # bne a3,a4,+0xe8 (__memmove misalignment fixup path)
if bytes(b[branch:branch+4])!=old:raise SystemExit('branch bytes mismatch '+b[branch:branch+4].hex())
b[branch:branch+4]=new
# Sanity: target offset remains the known __memmove entry in this flat image.
if branch+0xe8 != 0x657880:raise SystemExit('target arithmetic mismatch')
dst.write_bytes(b)
print('wrote',dst,'patched_branch',hex(branch),'new',new.hex(),'target',hex(branch+0xe8),'size',len(b))
'''
enc=base64.b64encode(prep.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout)
if p.returncode!=0:r.close();raise SystemExit('patch failed')
build=r'''#!/bin/bash
set -euo pipefail
BASE=/opt/testharness/smt2pkg;SRC=$BASE/out/opensbi-fastmemcpy;OUT=$BASE/out-openwrt-initblj12xrdzfast0imc;BUILD=$OUT/opensbi-build;RUN=/opt/testharness/runs/fw1cpu-openwrt-initblj12xrdzfast0imc/output
mkdir -p "$OUT" "$BUILD" "$RUN"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
make -C "$SRC" O="$BUILD" PLATFORM=generic PLATFORM_DEFCONFIG=hyp8min FW_TEXT_START=0x80000000 FW_PAYLOAD_PATH="$BASE/Image-openwrt-nohvc-zempty-xrd64-mvmemcpy" FW_FDT_PATH="$BASE/lean/g6lc-hyp8-initblj12xrdzfast0i.dtb" CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei -j2 >/tmp/build-initblj12xrdzfast0imc.log 2>&1
cp "$BUILD/platform/generic/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1}' | tee "$RUN/firmware.sha256"
'''
enc=base64.b64encode(build.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/bxrdzfast0imc.sh;bash /tmp/bxrdzfast0imc.sh 2>&1|tail -10',capture=True,check=False,timeout=240);print(p.stdout)
r.close()
