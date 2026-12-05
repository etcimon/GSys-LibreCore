import sys, time, subprocess, os
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th

def log(m):
    line=f'{time.strftime("%H:%M:%S")} {m}'
    print(line, flush=True)
    with open('.devin-tmp/chain2.log','a') as f: f.write(line+'\n')

def ssh(cmd, tries=5):
    for i in range(tries):
        try:
            r=th.Remote(th.HOST); r.start_master()
            try:
                st=r.run(cmd,check=False,capture=True,timeout=30)
                return st.stdout or ''
            finally:
                try: r.close()
                except Exception: pass
        except Exception as e:
            time.sleep(15)
    return ''

WD24='hyp8-witness-hpdautopf-mshr12l3m8d24'
mw_launched=False
d24_launched=False
log('chain2 start')
dl=time.time()+6*3600
while time.time()<dl:
    # 1. when l3m8 composite measurement finishes (write_read log exists with results), launch multi_writer validation
    if not mw_launched:
        out=ssh("ls /opt/testharness/runs/mc-directed-mshr16l3m8-t1/output/ 2>/dev/null")
        if 'mc_l2_write_read' in out:
            log('l3m8 composite present, checking completion via driver log')
            d=ssh("tail -3 /opt/testharness/runs/mc-directed-mshr16l3m8-t1/driver.log 2>/dev/null")
            if 'done' in d.lower() or 'all tests' in d.lower() or out.count('mc_l2_write_read') and 'PASS' in d or 'write_read' in d:
                pass
        # simpler: launch multi_writer once scan test output exists (measurement is sequential; multiwriter is independent binary use anyway)
        # actually run it as soon as composite write_read log appears AND shows tohost/completion
        comp=ssh("grep -l . /opt/testharness/runs/mc-directed-mshr16l3m8-t1/output/*write_read* 2>/dev/null | head -1; tail -2 /opt/testharness/runs/mc-directed-mshr16l3m8-t1/output/*write_read*.log 2>/dev/null | grep -iE 'tohost|progExit' | head -1")
        if comp.strip() and ('tohost' in comp or 'progExit' in comp):
            log('composite write_read complete; launching mc_multi_writer_line on l3m8')
            subprocess.Popen(['python','.devin-tmp/run_directed_model.py','hyp8-witness-hpdautopf-mshr12l3m8','mc-fixval-l3m8-t1','mc_multi_writer_line'],
                stdout=open('.devin-tmp/fixval-l3m8.log','w'),stderr=subprocess.STDOUT)
            mw_launched=True
    # 2. when dist24 build completes, launch its measurement
    if not d24_launched:
        res=ssh(f"cat /opt/testharness/runs/{WD24}/results.json 2>/dev/null")
        if 'BUILD_COMPLETE' in res:
            log('dist24 build complete; launching measurement')
            subprocess.Popen(['python','.devin-tmp/run_directed_model.py',WD24,'mc-directed-dist24-t1','mc_boot_sanity mc_l3_stride_scan mc_l2_write_read'],
                stdout=open('.devin-tmp/mc-directed-dist24-manual.log','w'),stderr=subprocess.STDOUT)
            d24_launched=True
    if mw_launched and d24_launched:
        log('both chains launched; watcher exits')
        break
    time.sleep(240)
log('chain2 done')
