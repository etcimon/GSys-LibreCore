import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
cmd='''D=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo; ls -l $D/bin/verilator $D/runtime/include/verilated_funcs.h 2>&1; sha256sum $D/runtime/include/verilated_funcs.h 2>/dev/null; sha256sum $D/bin/verilator_bin 2>/dev/null'''
enc=base64.b64encode(cmd.encode()).decode();r=th.Remote(th.HOST);r.start_master();p=r.run('echo '+enc+'|base64 -d|bash',capture=True,check=False,timeout=15);print(p.stdout);r.close()
