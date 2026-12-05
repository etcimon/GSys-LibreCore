from pathlib import Path
p=Path('.devin-tmp/coh-l2-test/tb/tb_g6lc_l3_pf_xpage_hyp8.sv')
s=p.read_text()
old="""      if (h) stream_hits++;
      repeat (spacing) tick();  // runtime compute spacing diagnostic"""
new="""      if (h) stream_hits++;
      $display("L3PF_XPAGE_K k=%0d off=%0d hit=%0d", k, aa[11:6], h);
      repeat (spacing) tick();  // runtime compute spacing diagnostic"""
if old not in s:
    raise SystemExit('pattern not found')
p.write_text(s.replace(old,new,1))
print('instrumented')
