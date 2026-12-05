for mode in 3 4; do echo ===mode$mode; grep -A4 -B2 '%Error' /opt/testharness/runs/link-status-soc-mode${mode}-lint.log | head -80; done
