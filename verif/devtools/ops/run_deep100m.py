import subprocess, sys, os
sys.path.insert(0, 'verif/regress/remote')
WIT = 'hyp8-bootwitness-deep100m'
INT = 'hyp8-integ-mutserial'
cp = subprocess.run([
    'python3', 'verif/regress/remote/testharness_proxy.py', '--timeout', '0', 'py',
    '--tag', WIT, '--threads', '1',
    '--env', 'HYP8_ALLOW_OVERLAP=1',
    '--env', f'HYP8_INT_TAG={INT}',
    '--env', 'HYP8_FW_SHA256=04f3b24b2320987a783bafaad9cd276b121362a815b37fd633552c9fe081631b',
    '--env', 'HYP8_TOHOST=0x80041730',
    '--env', 'HYP8_MAX_CYCLES=100000000',
    '--env', 'HYP8_PLUSARGS=+time_out=100000000 +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=500000 +stall_census +hang_dump=2000 +smt_stats',
    'verif/regress/remote/run_hyp8_witness.py'],
    cwd=os.getcwd(), check=False)
print(f'DEEP100M_LAUNCH rc={cp.returncode}', flush=True)
cp2 = subprocess.run(['python3', '.devin-tmp/ingest_mc_tag.py', '--force', WIT], cwd=os.getcwd(), check=False)
print(f'DEEP100M_INGEST rc={cp2.returncode}', flush=True)
