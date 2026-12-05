P=/opt/testharness/runs/linux-payload-l1s2/payload.bin
E=/usr/src/linux-headers-6.8.0-139-generic/scripts/extract-ikconfig
if test -x $E; then $E $P > /tmp/payload.config 2>/tmp/ikerr; echo ikrc=$?; grep -E '^CONFIG_VIRTIO|^CONFIG_NET_9P|^CONFIG_HW_RANDOM_VIRTIO' /tmp/payload.config 2>/dev/null | head -80; echo ERR; cat /tmp/ikerr | head -5; else echo noextract; fi
