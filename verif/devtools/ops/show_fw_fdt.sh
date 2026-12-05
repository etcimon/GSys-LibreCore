dtc -I dtb -O dts /tmp/fwstage-fdt0.dtb 2>/dev/null | sed -n '1,100p'
