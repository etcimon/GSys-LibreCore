import json
d=json.load(open('/home/etcim/cva6-remote-runs/mc-directed-poshead-smode-t1/mc-directed-results.json'))
for n,t in d['tests'].items():
    print(n, 'state=', t.get('state'), 'cycles=', t.get('cycles'), 'verdict=', (t.get('verdict') or [''])[:1])
for t in ['mc_smode_parallel','mc_smode_ptprobe','mc_smode_shootdown']:
    try:
        for line in open('/home/etcim/cva6-remote-runs/mc-directed-poshead-smode-t1/%s.log'%t, errors='replace'):
            if 'SUCCESS' in line or 'tohost verdict' in line:
                print(t, '|', line.strip()[:130])
                break
    except Exception as e: print(t, 'err', e)
