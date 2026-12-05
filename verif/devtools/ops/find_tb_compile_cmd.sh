grep -a -m1 -o '/opt/testharness/toolchains/gcc-16.2.0-znver4/bin/g++ .*hyp8_tb.cpp[^ ]*' /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/build-harness.log 2>/dev/null | head -c 2000 || true
ls /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/model/hyp8_tb.o 2>/dev/null && echo obj-exists
