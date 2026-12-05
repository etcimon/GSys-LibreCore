import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 cmd="python3 - <<'R'\nimport gzip\np='/opt/testharness/runs/fw1cpu-fasttime/output/fw_payload.elf'\nb=open(p,'rb').read()\nfor magic in (b'IKCFG_ST',b'IKCFG_ED'):\n print(magic,b.find(magic))\ns=b.find(b'IKCFG_ST')\nif s>=0:\n st=s+8; e=b.find(b'IKCFG_ED',st)\n try:\n  cfg=gzip.decompress(b[st:e]).decode(errors='replace')\n  for x in cfg.splitlines():\n   if 'CONFIG_HZ' in x or 'CONFIG_RANDOM' in x or 'CONFIG_PRINTK' in x: print(x)\n except Exception as x: print('decompress err',x)\nR"
 p=r.run(cmd,check=False,capture=True,timeout=20); print(p.stdout)
finally:r.close()
