#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Emit a diagnostic copy of a single-TU, one-word NBA MTask implementation."""
import argparse
import json
from pathlib import Path
import re

from g6lc_sentinel_index import schedule_input


HEADER = r"""
#include <chrono>
#include <cstdio>
#include <cstdlib>
namespace {
struct G6lcTrace {
    struct Stamp { int round, task; long long arrive, start, end; };
    int lane, round = -1, count = 0;
    bool record = false;
    Stamp stamps[128 * 64];
    explicit G6lcTrace(int id) : lane(id) {}
    static long long now() {
        return std::chrono::duration_cast<std::chrono::nanoseconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count();
    }
    void next() { ++round; record = round >= 4096 && round < 4096 + 128; }
    void arrive(int id) {
        if (record) stamps[count] = {round, id, now(), 0, 0};
    }
    void begin() { if (record) stamps[count].start = now(); }
    void end() { if (record) stamps[count++].end = now(); }
    ~G6lcTrace() {
        char name[64];
        std::snprintf(name, sizeof name, "stamp-%d.txt", lane);
        std::FILE* f = std::fopen(name, "wx");
        if (!f) std::abort();
        for (int i = 0; i < count; ++i) {
            const Stamp& s = stamps[i];
            std::fprintf(f, "%d %d %lld %lld %lld\n", s.round, s.task, s.arrive, s.start, s.end);
        }
        if (std::fclose(f)) std::abort();
    }
};
}
"""


def instrument(source, snapshot):
    if snapshot.get("region") != "nba" or not snapshot.get("tasks"):
        raise ValueError("expected a nonempty NBA schedule")
    schedule = schedule_input(snapshot)
    if any(not 0 <= t["id"] < 64 for t in snapshot["tasks"]):
        raise ValueError("only one-word task masks supported")
    remaining = dict(schedule["seq"])
    result = []
    lane = active = wait = None
    for line in source.splitlines(keepends=True):
        entry = re.match(r"void \w+____Vthread__nba__(\d+)\(.*\) \{\s*$", line)
        if entry:
            if lane is not None or entry[1] not in remaining:
                raise ValueError("unexpected lane")
            lane, tasks = entry[1], iter(remaining.pop(entry[1]))
            result.extend([line, f"    static G6lcTrace trace{{{lane}}};\n    trace.next();\n"])
            continue
        if lane is not None:
            if line.startswith("}"):
                if active is not None or wait or next(tasks, None) is not None:
                    raise ValueError("incomplete task sequence")
                lane = None
            elif "__Vm_mtask_done__nba.wait(" in line:
                match = re.fullmatch(r"\s*vlSelf->__Vm_mtask_done__nba\.wait\(even_cycle, (0x[0-9a-fA-F]+)ULL\);\s*", line)
                if not match or wait or active is not None:
                    raise ValueError("unexpected wait")
                wait = line, int(match[1], 16)
                continue
            elif "Verilated::mtaskId(" in line:
                task = int(line.split("(")[1].split(")")[0])
                if task != next(tasks, None) or active is not None:
                    raise ValueError("task order mismatch")
                mask = sum(1 << p for p in schedule["pred"][str(task)])
                if mask != (wait[1] if wait else 0):
                    raise ValueError("wait mask mismatch")
                result.append(f"    trace.arrive({task});\n")
                if wait:
                    result.append(wait[0])
                result.append("    trace.begin();\n")
                active, wait = task, None
            elif wait:
                raise ValueError("unexpected statement after wait")
            elif "Verilated::endOfThreadMTask(" in line:
                if active is None:
                    raise ValueError("task end without start")
                active = None
                result.extend([line, "    trace.end();\n"])
                continue
        result.append(line)
    if remaining or lane is not None:
        raise ValueError("missing lane body")
    return HEADER + "".join(result)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("snapshot", type=Path)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    code = instrument(args.source.read_text(), json.loads(args.snapshot.read_text()))
    with args.output.open("x") as stream:
        stream.write(code)
