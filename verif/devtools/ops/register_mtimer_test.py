from pathlib import Path
p=Path('verif/regress/remote/run_hyp8_mc_directed.py')
s=p.read_text()
needle="    # mc_rdtime_trial: Linux random.c trial-loop rdtime discrimination\n"
insert="    # mc_mtimer_wake: CLINT mtimecmp/MTIE must wake WFI and deliver cause 7.\n    ('mc_mtimer_wake',        'mc_mtimer_wake.S',        [], 'pass'),\n"
if insert not in s:
    if needle not in s:
        raise SystemExit('registration anchor missing')
    s=s.replace(needle,insert+needle,1)
# Preserve this file's CRLF convention while changing only the registration.
p.write_bytes(s.replace('\n','\r\n').encode())
