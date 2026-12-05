from pathlib import Path
src=Path('verif/tests/custom/multicore/mc_smode_shootdown.S')
dst=Path('verif/tests/custom/multicore/mc_sfence_addr_shootdown.S')
s=src.read_text()
s=s.replace('S-mode multicore TLB-shootdown (PTE remap + sfence.vma) — OpenWrt-boot cover.',
            'S-mode TLB-shootdown probe using nonzero-vaddr sfence.vma.')
s=s.replace('sfence.vma                 # THE shootdown: drop my stale TLB entry',
            'sfence.vma s4, x0           # THE shootdown: drop my stale TLB entry')
s=s.replace('  sfence.vma\n  li    s4, 0x40000000',
            '  sfence.vma s4, x0\n  li    s4, 0x40000000')
dst.write_text(s)
print('written',dst)

p=Path('verif/regress/remote/run_hyp8_mc_directed.py')
b=p.read_bytes()
nl=b'\r\n' if b.count(b'\r\n') else b'\n'
s=b.decode()
needle="    ('mc_sfence_nonzero_probe','mc_sfence_nonzero_probe.S', [], 'pass'),"+nl.decode()
ins=needle+"    # mc_sfence_addr_shootdown: remap an SV39 leaf and prove nonzero-vaddr"+nl.decode()+"    # sfence.vma rs1,x0 invalidates the stale translation (single-hart NPART)."+nl.decode()+"    ('mc_sfence_addr_shootdown','mc_sfence_addr_shootdown.S', ['-DNPART=1'], 'pass'),"+nl.decode()
if 'mc_sfence_addr_shootdown' not in s:
    if needle not in s: raise SystemExit('anchor missing')
    s=s.replace(needle,ins)
    p.write_bytes(s.encode())
print('registered')
