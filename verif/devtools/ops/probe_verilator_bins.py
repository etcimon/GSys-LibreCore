import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
cmd='''for d in /opt/testharness/src/verilator-g6lc /opt/testharness/src/verilator-g6lc-splitvar /opt/testharness/src/verilator-g6lc-350e57f2-wtd36acfe7; do echo "$d bin=$(test -x $d/bin/verilator && echo yes || echo no) root=$(test -f $d/include/verilated_funcs.h && echo yes || echo no)"; done'''
enc=base64.b64encode(cmd.encode()).decode();r=th.Remote(th.HOST);r.start_master();p=r.run('echo '+enc+'|base64 -d|bash',capture=True,check=False,timeout=15);print(p.stdout);r.close()
