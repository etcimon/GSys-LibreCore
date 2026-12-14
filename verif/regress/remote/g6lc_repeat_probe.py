#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Generate a read-only member activity observer in a private native make overlay."""
import argparse
import json
from pathlib import Path
import re
import shutil

from g6lc_hotpath_ingest import digest
from g6lc_hyp8_tuning import _model_inputs
from g6lc_sentinel_execution import cohort
from g6lc_tuning_policy import select_policy


FUNCTION = re.compile(r"^VL_INLINE_OPT void (\w+___nba_\w+)\((\w+)\* vlSelf\) \{\n(.*?)^\}",
                      re.M | re.S)


def instrument(match, fields, records):
    name, cls, body = match.groups()
    if "// Body" not in body or re.search(r"\breturn\b", body):
        return match[0]
    refs = set(re.findall(r"\bvlSelf->(\w+)", body)) - {"vlSymsp"}
    members = sorted(refs & fields[cls])
    if not members:
        return match[0]
    if name in records:
        raise ValueError("duplicate generated definition")
    records[name] = dict(observed=len(members), omitted=sorted(refs - set(members)),
                         indirect="vlSymsp" in body.split("// Body", 1)[1])
    data = ",\n".join(f"        {{&vlSelf->{m}, sizeof(vlSelf->{m})}}" for m in members)
    return match[0].split("\n", 1)[0] + """
    static thread_local G6lcRepeat probe{__func__};
    const auto observe = [vlSelf](G6lcRepeat::History& h, unsigned phase) {
        const G6lcRepeat::Field fields[] = {
""" + data + """
        };
        probe.sample(h, phase, fields);
    };
    probe.observe(vlSelf, false, observe);
""" + body + "    probe.observe(vlSelf, true, observe);\n}"


def prepare(model, prefix, plugin, out):
    classes, command, rtl, names = _model_inputs(model, prefix)
    _, policy = select_policy(prefix, command, plugin, rtl)
    fields, records, rules, sources = {}, {}, [], {}
    out.mkdir()
    shutil.copyfile(Path(__file__).with_suffix(".h"), out / "g6lc_repeat_probe.h")
    for unit in names:
        cls = unit.split("__DepSet_")[0]
        if "__Slow" in unit or cohort(cls, policy["symbolGroups"]) not in policy["symbolGroups"]:
            continue
        if cls not in fields:
            header = (model / (cls + ".h")).read_text()
            fields[cls] = set(re.findall(
                r"^\s*(?:[CSIQ]Data|VlWide<\d+>)/\*\d+:\d+\*/\s+(\w+);", header, re.M))
            fields[cls].update(re.findall(r"^\s*VL_(?:IN|OUT|INOUT)\w*\((\w+),", header, re.M))
        path = model / (unit + ".cpp")
        source = path.read_text()
        patched = FUNCTION.sub(lambda m: instrument(m, fields, records), source)
        if patched == source:
            continue
        sources[path.name] = digest(path)
        (out / path.name).write_text('#include "g6lc_repeat_probe.h"\n' + patched)
        rules.append(f"{unit}.o: {out.name}/{path.name} {out.name}/g6lc_repeat_probe.h\n"
                     "\t$(CXX) $(CXXFLAGS) $(CPPFLAGS) $(OPT_FAST) -c -o $@ $<\n")
    if not rules:
        raise ValueError("no matching generated NBA definitions")
    (out / "rules.mk").write_text("".join(rules))
    (out / "probe.json").write_text(json.dumps(dict(policy=policy, classes=digest(classes),
        sources=sources, functions=records, evidence="direct scalar/wide members only; not legality"),
        indent=2))
    print(len(records), "functions in", len(rules), "units")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", type=Path)
    parser.add_argument("prefix")
    parser.add_argument("plugin", type=Path)
    args = parser.parse_args()
    prepare(args.model, args.prefix, args.plugin, args.model / "repeat-probe")
