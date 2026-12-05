from pathlib import Path
p=Path('.devin-tmp/run_directed_model.py')
s=p.read_text()
old="'--env','HYP8_MAX_CYCLES=1200000',"
new="'--env','HYP8_MAX_CYCLES='+os.environ.get('HYP8_MAX_CYCLES','1200000'),"
if old in s:
    s=s.replace(old,new,1)
p.write_text(s)

base=Path('verif/tests/custom/multicore/mc_sstc_timer.S').read_text()
s=base.replace('smode_main:\n  csrr t1, time\n  addi t1, t1, DELTA\n  csrw stimecmp, t1\n', 'smode_main:\n')
s=s.replace('Sstc supervisor timer probe: program stimecmp in S-mode and require the\n// comparator-generated STIP interrupt to reach the S-mode handler.', 'Sstc reset-hit probe: stimecmp reset is zero, so comparator-generated STIP must fire without any rearm.')
Path('verif/tests/custom/multicore/mc_sstc_reset_hit.S').write_text(s)

s=base.replace('  csrw stimecmp, t1\n  li   t1, 0x20', '  csrw stimecmp, t1\n  csrr t2, stimecmp\n  bne  t1, t2, bad_rw\n  li   t1, 0x20')
s=s.replace('bad_scause:', 'bad_rw:\n  li a0, 7\n  la t0, tohost\n  sw a0, 0(t0)\n1: j 1b\n\nbad_scause:')
s=s.replace('Sstc supervisor timer probe: program stimecmp in S-mode and require the\n// comparator-generated STIP interrupt to reach the S-mode handler.', 'Sstc readback probe: verify stimecmp write visibility, then require the comparator interrupt.')
Path('verif/tests/custom/multicore/mc_sstc_rw.S').write_text(s)

p=Path('verif/regress/remote/run_hyp8_mc_directed.py')
b=p.read_bytes()
anchor=b"    ('mc_sstc_poll',          'mc_sstc_poll.S',          [], 'pass'),\r\n"
if anchor not in b:
    anchor=anchor.replace(b'\r\n',b'\n')
add=anchor+b"    ('mc_sstc_reset_hit',     'mc_sstc_reset_hit.S',     [], 'pass'),\r\n    ('mc_sstc_rw',            'mc_sstc_rw.S',            [], 'pass'),\r\n"
if b'mc_sstc_reset_hit' not in b:
    b=b.replace(anchor,add,1)
    p.write_bytes(b)
print('ready', 'reset', Path('verif/tests/custom/multicore/mc_sstc_reset_hit.S').exists(), 'rw', Path('verif/tests/custom/multicore/mc_sstc_rw.S').exists())
