from pathlib import Path
p=Path('verif/regress/remote/run_hyp8_mc_directed.py')
s=p.read_text()
needle="    ('mc_zicclsm_nonwrap_probe','mc_zicclsm_nonwrap_probe.S', [], 'pass'),\n"
ins=needle+"    # mc_sfence_nonzero_probe: sfence.vma rs1 is an architectural vaddr\n    # operand; nonzero rs1 must not trip the generic SYSTEM encoding check.\n    ('mc_sfence_nonzero_probe','mc_sfence_nonzero_probe.S', [], 'pass'),\n"
if 'mc_sfence_nonzero_probe' not in s:
    if needle not in s: raise SystemExit('registration anchor missing')
    p.write_text(s.replace(needle,ins))
print('registered')
