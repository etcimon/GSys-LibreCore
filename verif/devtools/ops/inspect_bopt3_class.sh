M=/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt3/output/model
sed -n '1,60p' $M/Vg6lc_testharness___024root.h 2>/dev/null | head -50
grep -n -m2 -A3 -B3 'u_recover__DOT__' $M/Vg6lc_testharness___024root__DepSet_he3e5f5a1__1.cpp 2>/dev/null | head -30
echo core
grep -n -m2 -A3 -B3 'u_recover__DOT__' $M/Vg6lc_testharness_g6lc_core__pi41*.cpp 2>/dev/null | head -30
