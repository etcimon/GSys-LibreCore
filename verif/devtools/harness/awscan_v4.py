import re,time
from pathlib import Path
TAGS=["hyp8-netwitness-netbootw46entropy","hyp8-netwitness-netbootw49fast-w47ctl","hyp8-netwitness-netbootw49fast-w48rep","hyp8-netwitness-netbootw50diag","hyp8-tohtest-nomemres","hyp8-tohtest-memres","hyp8-crashrepro-bit63"]
for tag in TAGS:
    log=Path("/opt/testharness/runs/%s/output/run-hyp8.log"%tag)
    if not log.exists(): continue
    d=log.read_bytes()
    t=b"".join(re.findall(rb"\[uart\] (.)",d,re.S)).decode("utf8","replace")
    events=[]
    if "Kernel panic" in t: events.append("KERNEL_PANIC")
    if "Attempted to kill init" in t: events.append("INIT_KILLED")
    if "reboot: Restarting" in t: events.append("REBOOT")
    for l in t.splitlines():
        if ("NETWIT" in l or "TOHTEST" in l or "CRASHTEST" in l) and any(k in l for k in ["PASS","INCOMPLETE","FAIL","INIT_START","LINK_STATUS","UP_OK","UP_FAIL","WRITE","DONE","FAULT","SURVIVED"]):
            events.append(l.strip()[:100])
    cycs=re.findall(rb"cyc=(\d+)",d)
    # real-success detection: *** SUCCESS *** line NOT preceded by (tohost = 0)
    # genuine success = SUCCESS line with no budget-timeout artifact anywhere in the log;
    # the artifact form is exactly '(tohost = 0) after N cycles' preceding the SUCCESS banner
    has_timeout_artifact = b"(tohost = 0) after" in d
    if b"*** SUCCESS ***" in d and not has_timeout_artifact:
        events.append("REAL_SUCCESS")
    if has_timeout_artifact:
        events.append("TIMEOUT_ARTIFACT")
    cur=";".join(events)
    sf=Path("/tmp/aw_state_%s"%tag)
    prev=sf.read_text() if sf.exists() else None
    if prev is None: sf.write_text(cur); continue
    if cur!=prev and events:
        sf.write_text(cur)
        print("%s %s cyc=%s %s"%(time.strftime("%H:%M:%S"),tag[-16:],cycs[-1].decode() if cycs else "?",cur[-160:]))
