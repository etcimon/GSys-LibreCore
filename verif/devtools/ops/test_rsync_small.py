import sys,pathlib
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
p=pathlib.Path('/mnt/e/cva6/.devin-tmp/rsync-small-test'); p.mkdir(exist_ok=True); (p/'x.txt').write_text('x')
r=th.Remote(th.HOST); r.start_master()
try:
 r.run('mkdir -p /tmp/rsync-small-test')
 r.rsync(str(p)+'/',f'{r.host}:/tmp/rsync-small-test/')
 print('rsync small ok')
finally:r.close()
