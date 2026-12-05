import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''set -e
cd /opt/testharness/smt2pkg
export G6LC_SMT2=/opt/testharness/smt2pkg/software/smt2-linux
export SMT2_LINUX_OUT=/opt/testharness/smt2pkg/out
export OPENSBI_SRC=/opt/testharness/smt2pkg/out/opensbi
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
export LINUX_IMAGE=/opt/testharness/runs/fw1cpu-fasttime/output/payload_kernel.bin
bash software/smt2-linux/scripts/build-opensbi-smt2.sh --skip-fetch > /opt/testharness/smt2pkg/package-test.log 2>&1
sha256sum /opt/testharness/smt2pkg/out/fw_payload.elf
'''
p=r.run(cmd,check=False,capture=True,timeout=240)
print('OUT',p.stdout[-1200:]);print('ERR',p.stderr[-800:])
if p.returncode!=0:
 q=r.run('tail -80 /opt/testharness/smt2pkg/package-test.log 2>&1',check=False,capture=True,timeout=20);print('LOG',q.stdout[-4000:])
r.close()
