import re, os
for tag in ['hyp8-net-netboot7-linuxboot','hyp8-net-netboot6-linuxboot','hyp8-net-netboot4-linuxboot']:
    path=f'/opt/testharness/runs/{tag}/output/run-hyp8.log'
    print('TAG',tag)
    if not os.path.exists(path): print('missing'); continue
    data=open(path,'rb').read()
    out=[]
    for line in data.splitlines():
        p=line.find(b'[uart] ')
        if p>=0:
            rest=line[p+7:p+8]
            if rest: out.append(rest)
    s=b''.join(out).decode(errors='replace')
    print('logbytes',len(data),'uartchars',len(s),'lines',s.count('\n'))
    low=s.lower()
    for key in ['linux version','virtio','eth0','network interface','registered protocol family','panic','oops','bug:','openwrt','login:']:
        print(key,low.find(key))
    print('HEAD'); print(s[:1500])
    print('TAIL'); print(s[-3000:])
