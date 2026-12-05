date -u +%FT%TZ
echo objs $(ls /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/*.o 2>/dev/null | wc -l)
echo compile $(ps auxww | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt4.*/(cc1plus|g\+\+|make)' | grep -v grep | wc -l)
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/Variane_testharness 2>/dev/null
echo result $(cat /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/results.json 2>/dev/null | python3 -c 'import sys,json; x=json.load(sys.stdin); print(x.get("status"),x.get("build",{}).get("rc"))' 2>/dev/null)
echo ab $(cat /opt/testharness/runs/hyp8-storamic-ab-bopt4/output/state.txt 2>/dev/null)
echo init $(grep '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12-800/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*/\1 \2/p')
tail -2 /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12-800/output/uart.txt 2>/dev/null
