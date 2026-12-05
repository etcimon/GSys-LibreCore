import os, subprocess, time
for tag in ['mc-directed-l3pf4xpgq-t1','mc-directed-l3pf4xpgqr-t1']:
    print('TAG',tag)
    for test in ['mc_l3_stride_scan','mc_l2_write_read']:
        path=f'/opt/testharness/runs/{tag}/output/{test}.log'
        print(test,'exists',os.path.exists(path),'size',os.path.getsize(path) if os.path.exists(path) else 0)
        if os.path.exists(path):
            lines=open(path,errors='replace').read().splitlines()
            cyc=[x for x in lines if 'cycprog' in x or 'cyc_progress' in x]
            cache=[x for x in lines if '[mc_cache]' in x]
            print(' lastcyc',cyc[-1][-160:] if cyc else '-')
            print(' cache',cache[-1][-240:] if cache else '-')
print('RUNNING')
subprocess.run("pgrep -af 'run_hyp8_mc_directed.py|Variane_testharness|make -C /opt/testharness/runs/hyp8-witness-l3pf4xpgqr' | head -20",shell=True)
