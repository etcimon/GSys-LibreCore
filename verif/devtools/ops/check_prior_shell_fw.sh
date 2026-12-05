for f in /opt/testharness/runs/hyp8-firmware-r116/output/build-linux-scalar/platform/generic/firmware/fw_payload.elf /opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf; do [ -f "$f" ]&&sha256sum "$f"||echo missing:$f;done
ls -l /opt/testharness/runs/hyp8-osbi-scalar-r127m/output 2>/dev/null | head
