L=/opt/testharness/runs/mc-lrscfix-cas-t1/output/zacas_amocas_d.log
head -40 $L | cut -c1-220
echo ...; grep -n "gen_core\[0\]" $L | head -5 | cut -c1-300
grep -nE "^\[hang\]|SB |IQ|port0|commit|issue" $L | grep -v "gen_core\[[123]\]" | head -60 | cut -c1-260
tail -15 $L | cut -c1-220
