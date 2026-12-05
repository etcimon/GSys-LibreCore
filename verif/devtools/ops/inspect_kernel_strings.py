from pathlib import Path
import re
b=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zempty-xrd64-mvmemcpy-a8cpio-skipfree').read_bytes()
for center in [14994258,15307057]:
    print('CENTER',center)
    chunk=b[center-3000:center+5000]
    ss=re.findall(rb'[A-Za-z0-9_.-]{5,}',chunk)
    for x in ss[:240]:
        print(x.decode(errors='ignore'))
