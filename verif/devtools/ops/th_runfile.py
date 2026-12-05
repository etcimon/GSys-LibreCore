import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote('ovh_calltorch')
try:
    script=open(sys.argv[1],'r').read()
    print(r.out(script))
finally:
    r.close()
