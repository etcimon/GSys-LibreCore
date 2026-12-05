import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 r.push(__import__('pathlib').Path('verif/regress/remote/hyp8/tracedb/ingest.py'),'/opt/testharness/tracedb/ingest.py')
 p=r.run('python3 -m py_compile /opt/testharness/tracedb/ingest.py && sha256sum /opt/testharness/tracedb/ingest.py',check=False,capture=True,timeout=20)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-300:])
finally:r.close()
