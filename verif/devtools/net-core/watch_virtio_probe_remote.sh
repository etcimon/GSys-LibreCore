#!/bin/bash
log=/opt/testharness/runs/virtio-probe-watch.log
echo WATCH_START $(date -Is) >$log
for i in $(seq 1 720); do
  python3 - <<'PY' >>/opt/testharness/runs/virtio-probe-watch.log
import os,datetime
for tag in ['hyp8-net-netboot4-linuxboot','hyp8-net-netboot6-linuxboot','hyp8-net-netboot7-linuxboot','hyp8-net-netboot8-linuxboot','hyp8-net-netboot8-linuxboot-lean']:
 p=f'/opt/testharness/runs/{tag}/output/run-hyp8.log'
 if not os.path.exists(p): continue
 data=open(p,'rb').read(); out=[]
 for line in data.splitlines():
  q=line.find(b'[uart] ')
  if q>=0 and line[q+7:q+8]: out.append(line[q+7:q+8])
 s=b''.join(out).decode(errors='replace'); low=s.lower()
 hits=[]
 for key in ['virtio','eth0','renamed from','link is up','login:']:
  pos=low.find(key)
  if pos>=0: hits.append((key,pos,s[max(0,pos-100):pos+400].replace('\n',' ')))
 if hits:
  print('PROBE_HIT',tag,datetime.datetime.now().isoformat(),hits[:2],flush=True)
PY
  if grep -q PROBE_HIT $log; then echo WATCH_HIT $(date -Is) >>$log; exit 0; fi
  sleep 20
done
echo WATCH_TIMEOUT $(date -Is) >>$log
