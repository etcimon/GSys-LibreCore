python3 - <<'PY'
from pathlib import Path
p=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf')
b=p.read_bytes();magic=bytes.fromhex('d00dfeed');pos=[];i=0
while 1:
 i=b.find(magic,i)
 if i<0: break
 pos.append(i);i+=1
print('magic_offsets',pos[:20])
for n,x in enumerate(pos[:3]):
 out=Path(f'/tmp/fwstage-fdt{n}.dtb');out.write_bytes(b[x:x+65536]);print(out,x)
PY
for f in /tmp/fwstage-fdt*.dtb; do echo ===$f; dtc -I dtb -O dts "$f" 2>/dev/null | grep -A12 -E 'reserved-memory|memory@' | head -50 || echo parse-fail; done
