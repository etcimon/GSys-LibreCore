#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
"""ingest_runlog_sqlite.py — ingest a hyp8 witness run-hyp8.log into sqlite
for structured fault/error analysis.

Tables:
  ptw_err   — page-table-walk error records (vaddr, pte state, timing, hart)
  cycprog   — periodic retirement progress (cyc, retired, last_pc)
  stall     — periodic stall census (cyc, ipc, key counters)
  uart      — reassembled uart stream as one blob + line offsets
  events    — any other [tagged] records (raw)

Usage: python3 ingest_runlog_sqlite.py <run-hyp8.log> <out.sqlite>
"""
import re
import sqlite3
import sys

def s64(x):
    return x - (1 << 64) if x >= (1 << 63) else x


def main():
    logpath, dbpath = sys.argv[1], sys.argv[2]
    data = open(logpath, 'rb').read()
    db = sqlite3.connect(dbpath)
    cur = db.cursor()
    cur.executescript('''
        CREATE TABLE IF NOT EXISTS ptw_err(
            id INTEGER PRIMARY KEY, t INTEGER, vaddr INTEGER, lvl INTEGER,
            pptr INTEGER, pte INTEGER, v INTEGER, r INTEGER, w INTEGER, x INTEGER,
            a INTEGER, d INTEGER, g INTEGER, u INTEGER, instr INTEGER, hart INTEGER,
            req_hart INTEGER, satp_ppn INTEGER, state INTEGER, rdata INTEGER);
        CREATE TABLE IF NOT EXISTS cycprog(
            id INTEGER PRIMARY KEY, cyc INTEGER, hart INTEGER, retired INTEGER,
            last_pc INTEGER);
        CREATE TABLE IF NOT EXISTS stall(
            id INTEGER PRIMARY KEY, cyc INTEGER, ipc REAL, ret INTEGER,
            ld INTEGER, st INTEGER, alu INTEGER, br INTEGER, flush_cyc INTEGER,
            dmiss INTEGER, dc_req INTEGER, lu_replay INTEGER, mem_viol INTEGER);
        CREATE TABLE IF NOT EXISTS events(
            id INTEGER PRIMARY KEY, tag TEXT, cyc INTEGER, body TEXT);
        CREATE TABLE IF NOT EXISTS meta(key TEXT, value TEXT);
        CREATE INDEX IF NOT EXISTS idx_ptw_t ON ptw_err(t);
        CREATE INDEX IF NOT EXISTS idx_ptw_vaddr ON ptw_err(vaddr);
        CREATE INDEX IF NOT EXISTS idx_cycprog_cyc ON cycprog(cyc);
    ''')

    HX = r'[0-9a-f]+'
    ptw_n = prog_n = stall_n = ev_n = uart_n = 0
    uart_bytes = []

    # ptw-err record pattern
    ptw_pat = re.compile(
        rb'\[ptw-err\] t=(\d+) vaddr=(%s) lvl=(\d+) pptr=(%s) pte=(%s) '
        rb'\(v=(\d) r=(\d) w=(\d) x=(\d) a=(\d) d=(\d) g=(\d) u=(\d)\) '
        rb'instr=(\d+) hart=(\d+) req_hart=(\d+) satp_ppn=(%s) state=(\d+) rdata=(%s)' % (HX.encode(), HX.encode(), HX.encode(), HX.encode(), HX.encode()))
    prog_pat = re.compile(
        rb'\[cycprog\].*?cyc=(\d+) hart=(\d+) retired=(\d+) last_pc=(%s)' % HX.encode())
    stall_pat = re.compile(
        rb'\[stall-census\] periodic cyc=(\d+) hart=\d+ ret=(\d+) ack_cyc=\d+ ack_full=\d+ '
        rb'ipc=([\d.]+) \| retired ld=(\d+) st=(\d+) alu=(\d+) br=(\d+)')
    stallmem_pat = re.compile(
        rb'\[stall-census\] periodic cyc=(\d+) mem: flush_cyc=(\d+) dmiss=(\d+) '
        rb'dc_req=(\d+) dc_gnt=\d+ .*?lu_replay=(\d+) mem_viol=(\d+)')
    tag_pat = re.compile(rb'\[([a-z0-9_-]+)\][^\n]*')

    for m in ptw_pat.finditer(data):
        g = m.groups()
        cur.execute(
            'INSERT INTO ptw_err(t,vaddr,lvl,pptr,pte,v,r,w,x,a,d,g,u,instr,hart,req_hart,satp_ppn,state,rdata)'
            ' VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
            (int(g[0]), s64(int(g[1], 16)), int(g[2]), s64(int(g[3], 16)), s64(int(g[4], 16)),
             int(g[5]), int(g[6]), int(g[7]), int(g[8]), int(g[9]), int(g[10]),
             int(g[11]), int(g[12]), int(g[13]), int(g[14]), int(g[15]),
             s64(int(g[16], 16)), int(g[17]), s64(int(g[18], 16))))
        ptw_n += 1

    for m in prog_pat.finditer(data):
        cur.execute('INSERT INTO cycprog(cyc,hart,retired,last_pc) VALUES(?,?,?,?)',
                    (int(m.group(1)), int(m.group(2)), int(m.group(3)), s64(int(m.group(4), 16))))
        prog_n += 1

    # stall census comes in two interleaved line types; join on cyc at query time
    for m in stall_pat.finditer(data):
        cur.execute('INSERT INTO stall(cyc,ret,ipcdummy) VALUES(?,?,?)'.replace('ipcdummy', 'ipc'),
                    (int(m.group(1)), int(m.group(2)), float(m.group(3))))
        stall_n += 1
    memmap = {}
    for m in stallmem_pat.finditer(data):
        memmap[int(m.group(1))] = (int(m.group(2)), int(m.group(3)), int(m.group(4)),
                                   int(m.group(5)), int(m.group(6)))
    for cyc, vals in memmap.items():
        cur.execute('UPDATE stall SET flush_cyc=?, dmiss=?, dc_req=?, lu_replay=?, mem_viol=? WHERE cyc=?',
                    (vals[0], vals[1], vals[2], vals[3], vals[4], cyc))

    for m in tag_pat.finditer(data):
        tag = m.group(1).decode()
        if tag in ('ptw-err', 'cycprog', 'stall-census', 'uart'):
            continue
        body = m.group(0)[:200]
        cm = re.search(rb'cyc=(\d+)', m.group(0))
        cur.execute('INSERT INTO events(tag,cyc,body) VALUES(?,?,?)',
                    (tag, int(cm.group(1)) if cm else None, body.decode(errors='replace')))
        ev_n += 1

    # uart bytes reassembled with log-position ordering
    upat = re.compile(rb'\[uart\] (.)', re.DOTALL)
    um = upat.findall(data)
    uart_n = len(um)
    cur.execute('INSERT INTO meta VALUES(?,?)', ('uart_stream', b''.join(um).decode(errors='replace')))

    cur.execute('INSERT INTO meta VALUES(?,?)', ('log_bytes', str(len(data))))
    cur.execute('INSERT INTO meta VALUES(?,?)', ('ptw_err_rows', str(ptw_n)))
    cur.execute('INSERT INTO meta VALUES(?,?)', ('cycprog_rows', str(prog_n)))
    cur.execute('INSERT INTO meta VALUES(?,?)', ('stall_rows', str(stall_n)))
    db.commit()
    print('ingested: ptw_err=%d cycprog=%d stall=%d events=%d uart_bytes=%d -> %s'
          % (ptw_n, prog_n, stall_n, ev_n, uart_n, dbpath))
    db.close()
    return 0


if __name__ == '__main__':
    sys.exit(main())
