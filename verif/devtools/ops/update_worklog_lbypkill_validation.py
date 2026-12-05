from pathlib import Path
p=Path('/mnt/e/cva6/build-platform/workspace/hyp/hyp_redesign_core_8fo4/analysis/implementation-log.md')
s=p.read_text(errors='replace')
old='''- **Validation so far**: isolated `tb_g6lc_lsq_bypass` probe confirms an `sb_live`-low head becomes sticky-marked (`[byp-cancel] sb_live-low head sticky-marked tid=40`). Integration build `hyp8-integ-poshead-lbypkill` is in progress; directed regression and an 80M-cycle lean-DT boot witness are queued by `.devin-tmp/auto_validate_lbypkill.py`.
'''
new='''- **Validation so far**: isolated `tb_g6lc_lsq_bypass` probe confirms an `sb_live`-low head becomes sticky-marked (`[byp-cancel] sb_live-low head sticky-marked tid=40`). Integration build `hyp8-integ-poshead-lbypkill` completed successfully; model sha256 `39ea49c56cb701c8e41c2a9d76799de38b88e319b9e5c5f0579eb0e00ffcf8f1`. Directed regression `mc-lbypkill-directed-t1` is running/ingesting; completed results so far preserve the expected passes (`mc_printc_dep`, both zicclsm probes, scan alias5/8, both sfence probes) and the known cap-hit `mc_branchy`/`mc_wrongpath_window` outcomes. The 80M-cycle lean-DT boot witness `hyp8-bootwitness-lbypkill-1cpu` is running.
'''
if old in s:
 s=s.replace(old,new,1)
 p.write_text(s)
 print('updated')
else:
 print('pattern missing')
