import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd=r'''
for tag in fw1cpu-fasttime fw1cpu-stage; do
python3 - "$tag" <<'RP'
import sys,struct
from pathlib import Path
tag=sys.argv[1]; b=Path('/opt/testharness/runs/'+tag+'/output/fw_payload.elf').read_bytes()
o=0x1f000; sz=struct.unpack('>I',b[o+4:o+8])[0]
Path('/tmp/'+tag+'.dtb').write_bytes(b[o:o+sz])
print(tag,'size',sz)
RP
echo ===$tag
(fdtdump /tmp/$tag.dtb 2>/dev/null || dtc -I dtb -O dts /tmp/$tag.dtb 2>/dev/null) | grep -A4 -B2 -E 'timebase-frequency|timer' | head -35
done
'''
p=r.run(cmd,check=False,capture=True,timeout=30);print(p.stdout);print(p.stderr[-300:]);r.close()
