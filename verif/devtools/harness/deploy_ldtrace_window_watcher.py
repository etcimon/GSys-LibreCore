import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 script='''#!/bin/bash
out=/opt/testharness/runs/hyp8-bootwitness-squashfix3-ldtrace/output
log=$out/run-hyp8.log
while true; do
  c=$(tail -c 20000 "$log" 2>/dev/null | sed -n 's/.*c=\([0-9][0-9]*\).*/\1/p' | tail -1)
  if [ -n "$c" ] && [ "$c" -gt 29824120 ]; then
    awk '/\[ld-trace\] c=/{x=$0; sub(/^.*c=/,"",x); sub(/ .*/,"",x); if (x+0>=29822000 && x+0<=29824120) print}' "$log" > "$out/fault_window.ld"
    echo done c=$c > "$out/fault_window.done"
    exit 0
  fi
  sleep 20
done
'''
 r.run('cat > /tmp/watch_ld_window.sh <<\'EOS\'\n'+script+'\nEOS\nchmod +x /tmp/watch_ld_window.sh\nnohup /tmp/watch_ld_window.sh >/tmp/watch_ld_window.out 2>&1 </dev/null & echo watcher:$!',check=False,capture=True,timeout=20)
 print('launched')
finally:r.close()
