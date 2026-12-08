#!/bin/sh
# xHCI register-contract witness probe via /dev/mem (no xhci driver needed).
# Exercises the exact xbar -> attach bridge -> register-file path xhci_hcd
# would use. Run inside the witness boot. Emits USBWIT_* markers.
# Requires: busybox devmem applet or devmem2.
B=0x60000000
echo USBWIT_BEGIN
# capability registers
echo -n "USBWIT_CAPLENGTH_HCIVERSION "; devmem $B 32
echo -n "USBWIT_HCSPARAMS1 "; devmem $(printf '0x%x' $((B+0x4))) 32
echo -n "USBWIT_HCSPARAMS2 "; devmem $(printf '0x%x' $((B+0x8))) 32
echo -n "USBWIT_HCCPARAMS1 "; devmem $(printf '0x%x' $((B+0x10))) 32
echo -n "USBWIT_DBOFF "; devmem $(printf '0x%x' $((B+0x14))) 32
echo -n "USBWIT_RTSOFF "; devmem $(printf '0x%x' $((B+0x18))) 32
# operational: USBSTS before run (expect bit0 HCH=1)
echo -n "USBWIT_USBSTS_PRE "; devmem $(printf '0x%x' $((B+0x24))) 32
# PAGESIZE must read bit0 (4K) - the probe-time contract
echo -n "USBWIT_PAGESIZE "; devmem $(printf '0x%x' $((B+0x28))) 32
# HCRST: write USBCMD bit1, poll self-clear
devmem $(printf '0x%x' $((B+0x20))) 32 0x2
sleep 1
echo -n "USBWIT_USBCMD_POSTRESET "; devmem $(printf '0x%x' $((B+0x20))) 32
# interrupter programming: IMAN spec positions (bit1 IE)
devmem $(printf '0x%x' $((B+0x1020))) 32 0x2
echo -n "USBWIT_IMAN "; devmem $(printf '0x%x' $((B+0x1020))) 32
# run/stop: set RUN, HCH must clear in USBSTS
devmem $(printf '0x%x' $((B+0x20))) 32 0x5
sleep 1
echo -n "USBWIT_USBSTS_RUN "; devmem $(printf '0x%x' $((B+0x24))) 32
# halt again
devmem $(printf '0x%x' $((B+0x20))) 32 0x4
sleep 1
echo -n "USBWIT_USBSTS_HALTED "; devmem $(printf '0x%x' $((B+0x24))) 32
echo USBWIT_REGS_DONE
