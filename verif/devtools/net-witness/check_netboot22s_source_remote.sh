r=/opt/testharness/runs/hyp8-net-netboot22s-gbxtrain-pgo-build/output/source
ls -ld "$r" 2>/dev/null || echo no-source
ls "$r" 2>/dev/null | head -12
ls "$r/verilator_config.vlt" "$r/verif/regress/remote/hyp8/Flist.hyp8_sim" 2>/dev/null || true
