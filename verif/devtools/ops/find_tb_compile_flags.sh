cd /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/model 2>/dev/null || exit 0
ls | grep -E 'Vg6lc.*\.mk|Makefile' | head
for f in Vg6lc_testharness.mk makefile Makefile; do [ -f "$f" ] && { echo ===$f; grep -n -E 'hyp8_tb|CXXFLAGS|CPPFLAGS|VM_USER' "$f" | head -80; }; done
ls hyp8_tb* 2>/dev/null
