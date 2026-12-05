echo CONFIGPATHS
find /opt/testharness/runs/hyp8-net-coherent-firmware2 -name .config -o -name config 2>/dev/null | head -20
echo VIRTIOCFG
grep -R -h -E '^CONFIG_VIRTIO|^# CONFIG_VIRTIO' /opt/testharness/runs/hyp8-net-coherent-firmware2 2>/dev/null | sort | uniq | head -80
echo DTBNODES
for f in $(find /opt/testharness/runs/hyp8-net-coherent-firmware2 -name '*.dtb' 2>/dev/null | head -3); do echo DTB=$f; dtc -I dtb -O dts $f 2>/dev/null | grep -A5 -B1 -E 'virtio|300080'; done
echo FWFILES
ls -l /opt/testharness/runs/hyp8-net-coherent-firmware2/output/build-linux-scalar/platform/generic/firmware/fw_payload.* 2>/dev/null
