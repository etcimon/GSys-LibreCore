import importlib.util
from pathlib import Path
spec=importlib.util.spec_from_file_location('inj','/opt/testharness/smt2pkg/netboot-netbootw26patch/inject_initramfs_init.py')
inj=importlib.util.module_from_spec(spec);spec.loader.exec_module(inj)
entries,_=inj.parse_newc(Path('/opt/testharness/smt2pkg/netboot-netbootw26patch/initramfs_netboot.cpio').read_bytes())
items=[]
for e in entries:
 if e['name']!='TRAILER!!!': items.append((len(e['data']),e['name'],oct(e['vals'][1])))
for size,name,mode in sorted(items,reverse=True)[:80]:
 print(f'{size:9d} {mode:>8s} {name}')
print('totalfiledata',sum(x[0] for x in items),'entries',len(items))
