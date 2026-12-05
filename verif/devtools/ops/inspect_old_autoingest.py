import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd="readlink /proc/3571923/cwd 2>/dev/null; xargs -0 echo </proc/3571923/cmdline 2>/dev/null; ls -l /proc/3571923/cwd/autoingest.sh 2>/dev/null; sed -n '1,100p' /proc/3571923/cwd/autoingest.sh 2>/dev/null";p=r.run(cmd,capture=True,check=False,timeout=10);print(p.stdout);r.close()
