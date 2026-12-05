import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''O=/opt/testharness/runs/hyp8-net-coherent-firmware2/output; echo REPORT; grep -E '"status"|linux-scalar|firmwareSha256|dtbSha256|payloadSha256' $O/firmware-build.json 2>/dev/null | head -30; echo FILES; find $O -path '*linux-scalar*fw_payload.elf' -o -name fw_payload.elf 2>/dev/null | head -10; sha256sum $O/build-linux-scalar/platform/generic/firmware/fw_payload.elf 2>/dev/null'''
p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
