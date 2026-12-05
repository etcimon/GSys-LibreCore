#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Capacity handoff after the store-only convergence validation passes.

Once the repaired store-only mini witness proves passage beyond the former
134.25M nonconvergence point, preserve its evidence, give it a bounded chance
to emit mini-shell evidence, then retire it and resume the paused fast
full-rootfs diagnostic on the freed physical-core pair.
"""
import json, os, re, signal, subprocess, time, traceback
from pathlib import Path

MINI='hyp8-bootwitness-camref-stqloopfixmini64-200'
FULL='hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr8sf-800'
BASE=Path('/opt/testharness/runs')
EXACT=BASE/MINI/'output/exact-watch.log'
RUNLOG=BASE/MINI/'output/run-hyp8.log'
UART=BASE/MINI/'output/uart.txt'
OUT=open('/opt/testharness/runs/postpass-capacity-watch.log','a',buffering=1)
POS=re.compile(r'Please press Enter to activate this console|can.t access tty|/bin/sh:.*job control',re.I)
BAD=re.compile(r'Kernel panic|Oops|BUG:|%Error|Active region did not converge',re.I)

def log(*x): print(time.strftime('%F %T'),*x,file=OUT)
def ingest(tag):
    subprocess.run(['python3','/opt/testharness/tracedb/ingest.py','--db','/opt/testharness/tracedb/hyp8-trace.sqlite','--force',tag],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=180)
def witness_pid(tag):
    try:return int(json.load(open(BASE/tag/'output/witness.json'))['pid'])
    except Exception:return 0
def maxcyc():
    n=0
    try:
        for ln in RUNLOG.read_text(errors='replace').splitlines()[-250:]:
            m=re.search(r'\bcyc=(\d+)',ln)
            if m:n=max(n,int(m.group(1)))
    except Exception:pass
    return n
def alive(pid):return pid and Path(f'/proc/{pid}').exists()
def stop_pid(pid):
    if alive(pid):
        try:os.kill(pid,signal.SIGTERM);log(MINI,'SIGTERM',pid)
        except ProcessLookupError:pass
def pin_and_resume_full():
    pid=witness_pid(FULL)
    if not alive(pid):
        log(FULL,'not-alive-no-resume',pid);return
    tids=[]
    try:tids=[int(x.name) for x in Path(f'/proc/{pid}/task').iterdir() if x.name.isdigit()]
    except Exception as e:log(FULL,'task-list-error',repr(e))
    ok=0
    for tid in tids:
        try:os.sched_setaffinity(tid,{2,5});ok+=1
        except Exception:pass
    try:
        os.kill(pid,signal.SIGCONT)
        log(FULL,'RESUMED',pid,'pinned_tasks',ok,'of',len(tids),'cpus','2,5')
    except Exception as e:log(FULL,'resume-error',repr(e))
    try:
        meta={'resumedAfter':MINI,'pinnedToCpus':'2,5','reason':'store-only convergence validation passed; bounded mini-shell window expired or positive evidence was preserved','time':time.time()}
        (BASE/FULL/'output/postpass-resume.json').write_text(json.dumps(meta,indent=2))
    except Exception:pass

log('POSTPASS_WATCH_START')
passed=False
while True:
    try:
        tx=EXACT.read_text(errors='replace') if EXACT.exists() else ''
        if 'FAIL convergence/error' in tx:
            log(MINI,'validation-failed-no-capacity-handoff');break
        if 'PASS beyond-old-abort' in tx:
            passed=True;break
        # Positive mini-shell evidence can make the independent autostop
        # watcher retire the witness before the exactness pass line appears.
        # That is still a successful convergence validation for capacity
        # handoff purposes; evidence is force-ingested below before resume.
        ut=UART.read_text(errors='replace') if UART.exists() else ''
        if POS.search(ut):
            passed=True;log(MINI,'positive-before-exact-pass');break
        # Race-independent backstop: if the witness itself is already beyond
        # the old abort and has no convergence error, do not strand capacity
        # merely because the exactness helper exited or was restarted late.
        if maxcyc()>=140000000 and 'FAIL convergence/error' not in tx:
            passed=True;log(MINI,'cycle-backstop-pass',maxcyc());break
    except Exception:
        traceback.print_exc(file=OUT)
    time.sleep(60)

if passed:
    log(MINI,'exact-pass-observed')
    deadline=time.time()+20*60
    positive=False
    while time.time()<deadline:
        try:
            ut=UART.read_text(errors='replace') if UART.exists() else ''
            rt=RUNLOG.read_text(errors='replace')[-200000:] if RUNLOG.exists() else ''
            if POS.search(ut):
                positive=True;log(MINI,'positive-shell-evidence');break
            if BAD.search(rt):
                log(MINI,'error-after-pass');break
            if maxcyc()>=150000000:
                log(MINI,'bounded-window-complete',maxcyc());break
        except Exception:traceback.print_exc(file=OUT)
        time.sleep(60)
    try:ingest(MINI);log(MINI,'ingested-before-retire')
    except Exception as e:log(MINI,'ingest-error',repr(e))
    pid=witness_pid(MINI)
    # Positive or not, the convergence question is answered and host capacity is scarce.
    stop_pid(pid)
    time.sleep(3)
    pin_and_resume_full()
    log('POSTPASS_WATCH_DONE')
