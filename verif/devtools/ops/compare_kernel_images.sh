ls -l /opt/testharness/smt2pkg/Image-openwrt-nohvc-zumini-e /opt/testharness/smt2pkg/Image-openwrt-nohvc 2>/dev/null || true
sha256sum /opt/testharness/smt2pkg/Image-openwrt-nohvc-zumini-e /opt/testharness/smt2pkg/Image-openwrt-nohvc 2>/dev/null || true
python3 - <<'PY'
import os,hashlib
paths=['/opt/testharness/smt2pkg/Image-openwrt-nohvc-zumini-e','/opt/testharness/smt2pkg/Image-openwrt-nohvc']
bs=[]
for p in paths:
 if os.path.exists(p):
  b=open(p,'rb').read();bs.append(b);print(p,len(b),hashlib.sha256(b).hexdigest(),'first64',b[:64].hex())
if len(bs)==2:
 a,b=bs;n=min(len(a),len(b));
 # longest equal prefix/suffix and first mismatch
 i=0
 while i<n and a[i]==b[i]:i+=1
 j=0
 while j<n and a[len(a)-1-j]==b[len(b)-1-j]:j+=1
 print('prefix',hex(i),'suffix',hex(j),'firstbytes',a[i:i+16].hex(),b[i:i+16].hex())
PY
