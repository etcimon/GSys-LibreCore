import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
p=Path('/opt/testharness/build-openwrt-fastmem64.sh')
p.write_text(r"""#!/bin/bash
set -euxo pipefail
BASE=/opt/testharness/smt2pkg
SRC0=$BASE/out/opensbi
SRC=$BASE/out/opensbi-fastmemcpy
OUT=$BASE/out-openwrt-fastmem64
RUN=/opt/testharness/runs/fw1cpu-openwrt-fastmem64/output
rm -rf "$SRC"
cp -a "$SRC0" "$SRC"
python3 - <<'PYPATCH'
from pathlib import Path
p=Path('/opt/testharness/smt2pkg/out/opensbi-fastmemcpy/lib/sbi/sbi_string.c')
s=p.read_text()
old="""void *sbi_memcpy(void *dest, const void *src, size_t count)
{
	char *temp1	  = dest;
	const char *temp2 = src;

	while (count > 0) {
		*temp1++ = *temp2++;
		count--;
	}

	return dest;
}
"""
new="""void *sbi_memcpy(void *dest, const void *src, size_t count)
{
	char *temp1	  = dest;
	const char *temp2 = src;

	/*
	 * Diagnostic fast path for the Verilator boot witnesses: the upstream
	 * byte loop dominates large payload copies in simulation.  Use aligned
	 * machine-word copies whenever source and destination have the same
	 * byte offset within a word, then finish the tail bytewise.  Misaligned
	 * or odd-sized callers retain the exact upstream byte-loop semantics.
	 */
	if ((((unsigned long)temp1 ^ (unsigned long)temp2) &
	      (sizeof(unsigned long) - 1)) == 0) {
		while (count > 0 &&
		       ((unsigned long)temp1 & (sizeof(unsigned long) - 1)) != 0) {
			*temp1++ = *temp2++;
			count--;
		}
		while (count >= sizeof(unsigned long)) {
			*(unsigned long *)temp1 = *(const unsigned long *)temp2;
			temp1 += sizeof(unsigned long);
			temp2 += sizeof(unsigned long);
			count -= sizeof(unsigned long);
		}
	}
	while (count > 0) {
		*temp1++ = *temp2++;
		count--;
	}

	return dest;
}
"""
if old not in s: raise SystemExit('memcpy body not found')
p.write_text(s.replace(old,new))
print('patched fast memcpy')
PYPATCH
cd "$BASE"
export G6LC_SMT2=$BASE/software/smt2-linux
export SMT2_LINUX_OUT="$OUT"
export OPENSBI_SRC="$SRC"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
export LINUX_IMAGE=$BASE/Image-openwrt-norand-product
mkdir -p "$OUT" "$RUN"
bash software/smt2-linux/scripts/build-opensbi-smt2.sh --skip-fetch
python3 - <<'PYMEM'
from pathlib import Path
import hashlib,shutil
src=Path('/opt/testharness/smt2pkg/out-openwrt-fastmem64/fw_payload.elf')
dst=Path('/opt/testharness/runs/fw1cpu-openwrt-fastmem64/output/fw_payload.elf')
b=bytearray(src.read_bytes())
off=0x1f000
if bytes(b[off:off+4])!=bytes.fromhex('d00dfeed'): raise SystemExit('fdt magic missing')
size=int.from_bytes(b[off+4:off+8],'big');d=bytes(b[off:off+size])
needle=bytes.fromhex('00000000800000000000000010000000')
pos=[];i=0
while True:
 j=d.find(needle,i)
 if j<0: break
 pos.append(j);i=j+1
if len(pos)!=1: raise SystemExit('ambiguous memory '+repr(pos))
mp=off+pos[0]+12
b[mp:mp+4]=(0x04000000).to_bytes(4,'big')
dst.write_bytes(b)
sha=hashlib.sha256(dst.read_bytes()).hexdigest()
Path(str(dst.parent)+'/firmware.sha256').write_text(sha+'  '+str(dst)+'\n')
print('FASTMEM64_SHA',sha)
PYMEM
echo FASTMEM64_PACKAGE_DONE
""")
p.chmod(0o755)
print('wrote',p)
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=20);print(p.stdout)
# start detached build
p2=r.run('rm -f /opt/testharness/build-logs/openwrt-fastmem64.log; nohup bash /opt/testharness/build-openwrt-fastmem64.sh > /opt/testharness/build-logs/openwrt-fastmem64.log 2>&1 </dev/null & echo $!',check=False,capture=True,timeout=15)
print('buildpid',p2.stdout.strip())
r.close()
