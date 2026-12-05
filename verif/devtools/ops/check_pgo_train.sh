tl=/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic/output/model/pgo-train/train1.log
echo size; ls -lh $tl 2>/dev/null
echo ckpt; grep -aE 'STORAMIC_CKPT_STATE|\[preload\]|TERMINATED|SUCCESS|FAILED|Error|Fatal' $tl 2>/dev/null | head -40
echo tail; tail -20 $tl 2>/dev/null
echo gcda; find /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic/output/model/pgo -name '*.gcda' 2>/dev/null | wc -l
echo phase2; ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic/output/model/pgo-phase2.log 2>/dev/null; tail -5 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic/output/model/pgo-phase2.log 2>/dev/null
