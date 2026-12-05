D=/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt/output/model/pgo-train
echo FILES; ls -lh "$D" | head -30
echo TRACE_FILES; ls -lh "$D"/trace* 2>/dev/null | head -20
echo BOOT_LINES; grep -n '\[boot\]' "$D/train1.log" | head -80
echo STATE; grep 'STORAMIC_CKPT_STATE' "$D/train1.log" | head -30 || true
echo UART; grep -aE 'OpenSBI|U-Boot|Linux|rwboot' "$D/train1.log" | head -20 || true
echo LASTCYC; tail -1 "$D/train1.log"
