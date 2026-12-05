import sys,re
for tag in sys.argv[1:]:
    L=f'/opt/testharness/runs/{tag}/output/run-hyp8.log'
    try:
        d=open(L,'rb').read().replace(bytes([0]),b'').decode('latin1')
    except Exception as e:
        print(tag,'nolog');continue
    ls=[l for l in d.splitlines() if 'cycprog' in l]
    print('==',tag)
    print('prog:',ls[-1][-60:] if ls else 'boot')
    term=[l[-100:] for l in d.splitlines() if 'SUCCESS' in l or 'FAILED' in l or 'TERMINATED' in l]
    print('term:',term[-1] if term else 'running')
    out=[]
    for l in d.splitlines():
        m=re.match(r'^.*\[uart\] (.+)$',l)
        if m and not m.group(1).startswith('axi'): out.append(m.group(1)[-1])
    s=''.join(out)
    print('uart:',repr(s[-500:]))
