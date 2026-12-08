#!/bin/bash
# USB/PCIe witness evidence collector — run on the testharness (ovh_calltorch).
# Produces a consolidated verdict over the three evidence boots. Read-only.
# Usage: bash collect_evidence.sh
R=/opt/testharness/runs
echo "=== USBPCIE WITNESS EVIDENCE ==="
echo "--- boot progress (cycprog):"
for d in hyp8-netwitness-usbprobe1 hyp8-usbpcie-witness-boot hyp8-usbpcie-smoke; do
  c=$(tr -d '\000' < $R/$d/output/run-hyp8.log 2>/dev/null | tr -cd '[:print:]\n' | grep -a 'cycprog\]' | tail -1 | grep -oa 'cyc=[0-9]*' | head -1)
  alive=$(pgrep -f "$d" >/dev/null && echo alive || echo "not-directly-matched")
  echo "$d: $c"
done
echo "--- model processes:"
ps aux | grep -a Variane_testharness | grep -av grep | wc -l
echo
echo "--- USBWIT markers (usbprobe1):"
tr -cd '[:print:]\n' < $R/hyp8-netwitness-usbprobe1/output/uart.txt 2>/dev/null | grep -a 'USBWIT' | head -20
echo "--- pci-host/ecam evidence (witness-boot):"
tr -cd '[:print:]\n' < $R/hyp8-usbpcie-witness-boot/output/uart.txt 2>/dev/null | grep -ai 'pci-host\|ecam\|pci bus\|pci_bus\|PCIE' | head -10
echo "--- smoke milestones:"
tr -cd '[:print:]\n' < $R/hyp8-usbpcie-smoke/output/uart.txt 2>/dev/null | grep -ai 'procd\|init complete\|login:\|br-lan\|netifd' | head -6
echo "--- witness kernel log tail:"
tail -c 400 $R/hyp8-usbpcie-witness-boot/output/uart.txt 2>/dev/null | tr -cd '[:print:]\n' | tail -3
echo "--- v4 build state:"
tail -2 $R/hyp8-usbpcie-witness-build-v2/output/build-harness.log 2>/dev/null | tr -cd '[:print:]\n' | tail -1 | head -c 140
echo
ls -la $R/hyp8-usbpcie-witness-build-v2/output/model/Variane_testharness* 2>/dev/null | awk '{print $5, $9}'
echo "=== END EVIDENCE ==="
