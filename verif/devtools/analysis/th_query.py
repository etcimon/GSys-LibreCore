import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote('ovh_calltorch')
try:
    print(r.out(sys.argv[1]))
finally:
    r.close()
