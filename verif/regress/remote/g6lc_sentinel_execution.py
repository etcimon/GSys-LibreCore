#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Rank sampled model functions using an existing native DB and perf sidecar."""
import argparse
from bisect import bisect_right
from collections import Counter, defaultdict
from contextlib import closing
import hashlib
import json
from pathlib import Path
import sqlite3
import subprocess

from g6lc_hotpath_ingest import digest, reverse_path
from g6lc_tuning_policy import select_policy


def text_identity(elf):
    headers = subprocess.check_output(["objdump", "-h", elf], text=True)
    rows = [line.split() for line in headers.splitlines() if line.split()[1:2] == [".text"]]
    if len(rows) != 1:
        raise ValueError("expected exactly one .text section")
    size, start, _, offset = (int(x, 16) for x in rows[0][2:6])
    with elf.open("rb") as stream:
        stream.seek(offset)
        data = stream.read(size)
    if not size or len(data) != size:
        raise ValueError("invalid .text extent")
    return start, size, hashlib.sha256(data).hexdigest()


def line_context(db, event, image, elf, debug_elf, limit):
    """Exact sampled IPs, not an attribution of an entire function to its hottest line."""
    if digest(elf) != image:
        raise ValueError("original executable does not match native index")
    start, size, sha = text_identity(elf)
    if (start, size, sha) != text_identity(debug_elf):
        raise ValueError("debug image .text address or bytes differ")
    rows = list(db.execute("""
        SELECT addr,period FROM main.sample WHERE event=? AND addr>=? AND addr<? ORDER BY addr""",
        (event, start, start + size)))
    # Use stdin, not one process per IP or a potentially unbounded command line.
    lines = subprocess.check_output(["addr2line", "-e", debug_elf], text=True,
                                    input="".join(f"{ip:x}\n" for ip, _ in rows)).splitlines()
    if len(lines) != len(rows):
        raise ValueError("unexpected addr2line record count")
    weights = Counter()
    for (ip, period), line in zip(rows, lines):
        location = line.split(" (discriminator ", 1)[0]
        path, _, number = location.rpartition(":")
        if path and path != "??" and number.isdigit() and int(number):
            weights[location] += period
    return dict(debug_sha256=digest(debug_elf), text_sha256=sha, text_start=start,
                text_period=sum(w for _, w in rows), located_period=sum(weights.values()),
                top_lines=[dict(location=loc, period=w) for loc, w in weights.most_common(limit)])


def cohort(symbol, groups):
    matches = [name for name, marker in groups.items() if marker in symbol]
    return matches[0] if len(matches) == 1 else ("<mixed>" if matches else "<other>")


def block_footprint(db, event, addr, weight, holdout=False):
    """Sample concentration, not executed block coverage or branch outcomes."""
    blocks = list(db.execute("""
        SELECT start_addr,end_addr,n_insns,kind FROM host.bbs
        WHERE func_addr=? ORDER BY start_addr""", (addr,)))
    starts = [b[0] for b in blocks]
    def histogram(schema):
        periods = Counter()
        for ip, period in db.execute(f"""
                SELECT addr,period FROM {schema}.sample
                WHERE event=? AND func_addr=? ORDER BY addr""", (event, addr)):
            index = bisect_right(starts, ip) - 1
            if index < 0 or ip >= blocks[index][1]:
                raise ValueError("sample outside indexed basic blocks")
            periods[index] += period
        return periods

    periods = histogram("main")
    selected = []
    cumulative = 0
    for index, period in periods.most_common():
        selected.append(index)
        cumulative += period
        if cumulative * 10 >= weight * 9:
            break
    result = dict(static_blocks=len(blocks), sampled_blocks=len(periods), blocks_for_90pct=len(selected),
                  static_insns=sum(b[2] for b in blocks), selected_insns=sum(blocks[i][2] for i in selected),
                  top=[dict(start=starts[i], insns=blocks[i][2], terminator=blocks[i][3],
                            self_pct=100*w/weight) for i, w in periods.most_common(5)])
    if holdout:
        other = histogram("validation")
        total = sum(other.values())
        result["holdout_self_period"] = total
        result["holdout_selected_pct"] = 100*sum(other[i] for i in selected)/total if total else None
    return result


def checked_coverage(db, schema, image, event, *, mnemonics=None):
    if db.execute(f"SELECT 1 FROM {schema}.sqlite_master WHERE name='insns'").fetchone():
        raise ValueError("expected a capture sidecar, not a native database")
    if len(image) != 1 or image != [r[0] for r in db.execute(f"SELECT sha256 FROM {schema}.image")]:
        raise ValueError("capture and native index belong to different images")
    coverage = dict(db.execute(f"SELECT status,period FROM {schema}.coverage WHERE event=?", (event,)))
    if not coverage.get("mapped") or sum(coverage.values()) <= 0:
        raise ValueError(f"no mapped samples for {event}")
    histogram = dict(db.execute(f"""
        SELECT i.mnem,sum(s.period) FROM {schema}.sample s
        JOIN host.insns i ON i.addr=s.addr AND i.func_addr=s.func_addr
        JOIN host.functions f ON f.addr=i.func_addr WHERE s.event=? GROUP BY i.mnem""", (event,)))
    if sum(histogram.values()) != coverage["mapped"]:
        raise ValueError("mapped coverage does not match native instructions")
    if mnemonics is not None:
        mnemonics.update(histogram)
    return coverage


def packed_screen(histogram, total):
    """Disjoint x86 mnemonic screens, not claims about source or removable cost."""
    groups = {
        "scalar_logic": "and andn or xor",
        "scalar_shift": "shl shr shlx shrx sar sarx shld shrd rorx",
        "bit_extract_deposit": "bzhi bextr pext pdep",
        "bit_test": "bt btc btr bts",
        "vector_permute": "vperm2i128 vpermd vpermq vpshufb vpshufd",
    }
    result = {}
    for group, ops in groups.items():
        weights = {m: histogram[m] for m in ops.split() if m in histogram}
        period = sum(weights.values())
        result[group] = dict(period=period, event_pct=100 * period / total, mnemonics=weights)
    return result


def carry_walkback(db, event, total, limit):
    """Rank exact sampled carry IPs before looking at the containing function's size."""
    families = {"word_transfer": ("shld", "shrd"),
                "arithmetic_carry": ("adc", "adcx", "adox", "sbb")}
    result = {}
    for family, ops in families.items():
        marks = ",".join("?" for _ in ops)
        rows = db.execute(f"""
            SELECT s.func_addr, s.addr, i.mnem, i.ops, s.period
            FROM main.sample s JOIN host.insns i USING(addr,func_addr)
            WHERE s.event=? AND i.mnem IN ({marks})
            ORDER BY s.period DESC, s.addr""", (event, *ops))
        weights, hottest = Counter(), {}
        for owner, ip, mnemonic, operands, weight in rows:
            weights[owner] += weight
            hottest.setdefault(owner, dict(addr=ip, mnem=mnemonic, ops=operands, period=weight))
        ranked = []
        for owner, weight in weights.most_common(limit):
            name, size = db.execute("SELECT name,size FROM host.functions WHERE addr=?",
                                    (owner,)).fetchone()
            static, = db.execute(f"""SELECT count(*) FROM host.insns
                WHERE func_addr=? AND mnem IN ({marks})""", (owner, *ops)).fetchone()
            ranked.append(dict(func_addr=owner, name=name, size=size, static_sites=static,
                               period=weight, event_pct=100*weight/total, hottest=hottest[owner]))
        result[family] = dict(period=sum(weights.values()), ranked=ranked)
    return result


def walkback(db, event, groups, total, limit):
    """Partition leaf self-work by possible direct parent, never charge a caller twice."""
    parents = defaultdict(set)
    for child, parent in db.execute("""
            SELECT target_addr,caller_addr FROM host.calls
            UNION ALL SELECT target_addr,caller_addr FROM host.tail_jumps"""):
        parents[child].add(parent)
    names = dict(db.execute("SELECT addr,name FROM host.functions"))
    weights = dict(db.execute("SELECT func_addr,weight FROM main.sampled_function WHERE event=?",
                              (event,)))
    aliases = folded_entries(db)
    labels = {}
    for addr in weights:
        choices = {cohort(name, groups) for name in [names[addr], *aliases.get(addr, [])]}
        labels[addr] = choices.pop() if len(choices) == 1 else "<mixed>"
    buckets = defaultdict(Counter)
    periods = Counter()
    for addr, weight in weights.items():
        callers = parents[addr]
        parent = next(iter(callers)) if len(callers) == 1 else None
        key = parent if parent is not None else ("<multiple>" if callers else "<unknown>")
        buckets[key][labels[addr]] += weight
        periods[labels[addr]] += weight
    ranked = sorted(buckets, key=lambda k: (-sum(buckets[k].values()), str(k)))
    result = dict(static_parent_context=[
        dict(parent=names.get(k, k), addr=k if isinstance(k, int) else None,
             child_self_pct=100 * sum(buckets[k].values()) / total,
             child_period_by_cohort=dict(buckets[k])) for k in ranked[:limit]])
    if groups:
        result["symbol_cohorts"] = {k: dict(period=w, self_pct=100*w/total)
                                    for k, w in periods.items()}
    if not db.execute("SELECT 1 FROM main.sqlite_master WHERE name='window_self'").fetchone():
        return result

    span = db.execute("SELECT first_ns,last_ns,bins FROM main.capture_span WHERE event=?",
                      (event,)).fetchone()
    if not span or not 2 <= span[2] <= 100 or span[0] > span[1]:
        raise ValueError("invalid capture span")
    windows = [Counter() for _ in range(span[2])]
    owners, coverage = Counter(), Counter()
    for bucket, status, addr, period in db.execute("""
            SELECT bucket,status,func_addr,period FROM main.window_self WHERE event=?""", (event,)):
        if not 0 <= bucket < len(windows) or period < 0:
            raise ValueError("invalid sample window")
        coverage[status] += period
        if status == "mapped":
            owners[addr] += period
            windows[bucket][labels.get(addr)] += period
        else:
            windows[bucket][f"<{status}>"] += period
    expected = dict(db.execute("SELECT status,period FROM main.coverage WHERE event=?", (event,)))
    if dict(owners) != weights or dict(coverage) != expected:
        raise ValueError("window totals disagree with capture")
    result["sample_span_ns"] = [span[0], span[1]]
    result["elapsed_window_periods"] = windows
    return result


def region_ranking(db, event, mapped, limit):
    """Only uniquely reviewed IPs receive weight; compiler epoch legality is not inferred."""
    if not db.execute("SELECT 1 FROM main.sqlite_master WHERE name='region_ip'").fetchone():
        return dict(unbound_period=mapped, ambiguous_period=0, unique_period=0, ranked=[])
    ambiguous, unbound = 0, mapped
    weights = Counter()
    for period, count, h, vertex, epoch in db.execute("""
            SELECT s.period,count(*),min(b.hash),min(b.vertex),min(b.storage_epoch)
            FROM main.sample s JOIN main.region_ip b USING(addr,func_addr)
            WHERE s.event=? GROUP BY s.addr""", (event,)):
        unbound -= period
        if count == 1:
            weights[h, vertex, epoch] += period
        else:
            ambiguous += period
    ranked = []
    for (h, vertex, epoch), weight in weights.most_common(limit):
        scope, info = db.execute("""
            SELECT scope,info FROM main.region JOIN main.snapshot USING(hash)
            WHERE hash=? AND vertex=?""", (h, vertex)).fetchone()
        ranked.append(dict(snapshot_sha256=h, scope=scope, reviewed_epoch=epoch,
                           period=weight, region=json.loads(info)))
    return dict(unbound_period=unbound, ambiguous_period=ambiguous,
                unique_period=sum(weights.values()), ranked=ranked)


def folded_entries(db, schema="main"):
    entries = defaultdict(list)
    if db.execute(f"SELECT 1 FROM {schema}.sqlite_master WHERE name='folded_symbol'").fetchone():
        for addr, name in db.execute(f"SELECT func_addr,name FROM {schema}.folded_symbol ORDER BY name"):
            entries[addr].append(name)
    return entries


def shortlist(native, capture, event, limit=10, groups=None, *, elf=None, debug_elf=None, holdout=None):
    if limit < 1:
        raise ValueError("limit must be positive")
    with closing(sqlite3.connect(capture.resolve().as_uri() + "?mode=ro", uri=True)) as db:
        db.row_factory = sqlite3.Row
        db.execute("ATTACH DATABASE ? AS host", (native.resolve().as_uri() + "?mode=ro",))
        image = [r[0] for r in db.execute("SELECT sha256 FROM host.image")]
        histogram = {}
        coverage = checked_coverage(db, "main", image, event, mnemonics=histogram)
        total = sum(coverage.values())

        # Rank before joining bindings: one function can contain many tasks/regions.
        functions = []
        aliases = folded_entries(db)
        has_blocks = db.execute("SELECT 1 FROM host.sqlite_master WHERE name='bbs'").fetchone()
        if holdout:
            original_sha, holdout_sha = digest(capture), digest(holdout)
            if not has_blocks or original_sha == holdout_sha:
                raise ValueError("holdout requires indexed blocks and a distinct capture")
            db.execute("ATTACH DATABASE ? AS validation", (holdout.resolve().as_uri() + "?mode=ro",))
            other_histogram = {}
            validation = checked_coverage(db, "validation", image, event, mnemonics=other_histogram)
        for row in db.execute("""
                SELECT f.addr,f.name,f.tier,f.size,s.weight
                FROM main.sampled_function s JOIN host.functions f ON f.addr=s.func_addr
                WHERE s.event=? ORDER BY s.weight DESC,f.addr LIMIT ?""", (event, limit)):
            addr = row["addr"]
            bindings = [dict(b) for b in db.execute("""
                SELECT 'task' AS kind,hash,task_id AS local_id,evidence
                  FROM main.task_binding WHERE func_addr=?
                UNION ALL
                SELECT 'region',hash,vertex,evidence FROM main.binding WHERE func_addr=?
                ORDER BY kind,hash,local_id""", (addr, addr))]
            # Exact IP weights, not a static mnemonic histogram or a sampled stack.
            hot = [dict(ip) for ip in db.execute("""
                SELECT i.addr,i.mnem,i.ops,s.period,s.count
                FROM host.insns i JOIN main.sample s ON s.addr=i.addr AND s.func_addr=i.func_addr
                WHERE i.func_addr=? AND s.event=? ORDER BY s.period DESC,i.addr LIMIT 5""",
                (addr, event))]
            functions.append(dict(row, self_pct=100 * row["weight"] / total,
                                  entry_aliases=aliases.get(addr, []),
                                  possible_path=reverse_path(db, addr),
                                  binding_context=bindings, top_ips=hot))
            if has_blocks and row["weight"] > 0:
                functions[-1]["block_footprint"] = block_footprint(db, event, addr, row["weight"], holdout)
        result = dict(elf_sha256=image[0], event=event, coverage_period=coverage,
                      functions=functions, packed_screen=packed_screen(histogram, total))
        result["reviewed_regions"] = region_ranking(db, event, coverage["mapped"], limit)
        result["carry_walkback"] = carry_walkback(db, event, total, limit)
        result.update(walkback(db, event, groups or {}, total, limit))
        if holdout:
            result["holdout_packed_screen"] = packed_screen(other_histogram, sum(validation.values()))
            result.update(holdout_coverage_period=validation, capture_sha256=original_sha,
                          holdout_sha256=holdout_sha)
        if debug_elf:
            if not elf:
                raise ValueError("--debug-elf requires --elf")
            result["line_context"] = line_context(db, event, image[0], elf, debug_elf, limit)
        return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--native-db", type=Path, required=True)
    parser.add_argument("--capture", type=Path, required=True)
    parser.add_argument("--holdout", type=Path, help="test the same hot blocks on a second same-ELF capture")
    parser.add_argument("--event", required=True)
    parser.add_argument("--limit", type=int, default=10)
    parser.add_argument("--elf", type=Path, help="original sampled executable")
    parser.add_argument("--debug-elf", type=Path, help="matching debug rebuild for IP walkback")
    parser.add_argument("--plugin", type=Path, help="trusted Lua policy for native symbol cohorts")
    parser.add_argument("--prefix", help="generated model prefix for the Lua policy")
    args = parser.parse_args()
    if args.elf and not args.debug_elf:
        parser.error("--elf requires --debug-elf")
    if bool(args.plugin) != bool(args.prefix):
        parser.error("--plugin and --prefix must be provided together")
    try:
        policy = select_policy(args.prefix, "", args.plugin)[1] if args.plugin else {}
        result = shortlist(args.native_db, args.capture, args.event, args.limit,
                           policy.get("symbolGroups"), elf=args.elf, debug_elf=args.debug_elf,
                           holdout=args.holdout)
        if args.plugin:
            result["policy"] = dict(prefix=args.prefix, sha256=policy["pluginSha256"],
                                    markers=policy.get("symbolGroups", {}))
    except (ValueError, sqlite3.Error, OSError, subprocess.CalledProcessError) as exc:
        parser.error(str(exc))
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
