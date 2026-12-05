import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd="for t in hyp8-osbi-scalar-r127m hyp8-bootwitness-camref-openwrt64sbi1mup; do echo ===$t;grep -aE 'PF_UNIX|PCI: CLS|Unpacking initramfs|Freeing initrd|Run /init|access tty|Please press Enter' /opt/testharness/runs/$t/output/uart.txt 2>/dev/null|head -12;done";p=r.run(cmd,capture=True,check=False,timeout=10);print(p.stdout);r.close()
