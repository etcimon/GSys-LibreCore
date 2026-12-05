for f in /opt/testharness/runs/netboot18-pcs-postfinal.log /opt/testharness/runs/netboot19-scrpcs-postfinal.log /opt/testharness/runs/netboot18-pcs-postfinal.nohup /opt/testharness/runs/netboot19-scrpcs-postfinal.sh.nohup; do
 echo ===$f===
 tail -80 "$f" 2>/dev/null
done
