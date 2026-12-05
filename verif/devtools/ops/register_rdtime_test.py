from pathlib import Path
p=Path('verif/regress/remote/run_hyp8_mc_directed.py')
s=p.read_text()
needle="    # mc_printc_dep: OpenSBI printc-shaped prologue/epilogue, same-line\n"
insert="    # mc_rdtime_trial: Linux random.c trial-loop rdtime discrimination\n    # probe; info-only, encodes num_different+1 in tohost bits [20:8].\n    ('mc_rdtime_trial',       'mc_rdtime_trial.S',       [], 'info'),\n"
if insert not in s:
    if needle not in s:
        raise SystemExit('registration anchor missing')
    s=s.replace(needle,insert+needle,1)
p.write_text(s)
