from pathlib import Path
p = Path('/mnt/e/cva6/verif/regress/remote/run_hyp8_mc_directed.py')
b = p.read_bytes()
needle = b"    ('mc_scan_epilogue_alias','mc_scan_epilogue_alias.S', ['-DITERS=256'], 'pass'),\r\n"
insert = needle + b"    ('mc_scan_epilogue_alias2','mc_scan_epilogue_alias2.S', ['-DITERS=64'], 'pass'),\r\n"
if b"mc_scan_epilogue_alias2" in b:
    print('already registered')
elif needle not in b:
    raise SystemExit('needle missing')
else:
    p.write_bytes(b.replace(needle, insert, 1))
    print('registered')
