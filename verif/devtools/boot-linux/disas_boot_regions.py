import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 regions=[('r80142800',0xffffffff80142800,0xffffffff80142920),('r80657980',0xffffffff80657980,0xffffffff80657c80),('r8065f5f0',0xffffffff8065f5f0,0xffffffff8065f6a0),('r802c2700',0xffffffff802c2700,0xffffffff802c2860)]
 lines=[]
 for name,a,b in regions:
  lines.append(f"python3 - <<'RP'\nfrom pathlib import Path\nbb=Path('/opt/testharness/runs/fw1cpu-fasttime/output/fw_payload.elf').read_bytes()\nstart=0x27000+({a:#x}-0xffffffff80000000); end=0x27000+({b:#x}-0xffffffff80000000)\nPath('/tmp/{name}.bin').write_bytes(bb[start:end])\nRP\n$OBJ -D -b binary -m riscv:rv64 --adjust-vma={a:#x} /tmp/{name}.bin 2>/dev/null | sed -n '7,130p'")
 cmd='OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump; '+'; echo ====NEXT; '.join(lines)
 p=r.run(cmd,check=False,capture=True,timeout=35)
 print(p.stdout)
finally:r.close()
