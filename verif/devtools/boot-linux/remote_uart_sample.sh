log=/opt/testharness/runs/hyp8-net-netboot4-linuxboot/output/run-hyp8.log
grep -a '\[uart\]' $log | head -30 | cat -v
