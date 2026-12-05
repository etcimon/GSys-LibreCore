python3 - <<'PY'
import re, os
for tag in ['hyp8-net-netboot6-linuxboot','hyp8-net-netboot5-linuxboot','hyp8-net-netboot4-linuxboot','hyp8-net-netboot3-linuxboot','hyp8-net-netboot2-linuxboot']:
    path=f'/opt/testharness/runs/{tag}/output/run-hyp8.log'
    print('TAG',tag)
    if not os.path.exists(path):
        print('missing')
        continue
    data=open(path,'rb').read()
    out=[]
    for m in re.finditer(rb'\[uart\] (.)',data,re.DOTALL): out.append(m.group(1))
    s=b''.join(out).decode(errors='replace')
    print('bytes',len(data),'uartchars',len(s),'lines',s.count('\n'))
    low=s.lower()
    for key in ['virtio','eth0','network interface','registered protocol family','panic','oops','bug:','openwrt','login:']:
        print(key,low.find(key))
    print('TAIL_START')
    print(s[-5000:])
    print('TAIL_END')
PY
