#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Group consecutive level-3 scalar epochs without crossing unobserved code."""
import argparse
from collections import Counter
import json
import os
from pathlib import Path
import re
import subprocess

from g6lc_jit_expr import DECL, FUNCTION, IMAGE, MARK, build, digest, link_inputs, verify_epochs


RECEIPT = "af3161e37f4d0c803a25c413eb8b19830ed40afa051d21bcab77411650abb97d"
STORE = re.compile(r"^( +)// VL_EPOCH ([\w:]+) (ops(?:\.\w+)*)([ :\w]*)\n"
                   r"\1((?:vlSelf->)?\w+)\s*=([^;{}]+);\n\1// VL_EPOCH_END\n", re.M)
TOKEN = re.compile(r"vlSelf->\w+|\b[a-zA-Z_]\w*")


def spelling(name):
    return name[4:] if name.startswith("tmp:") else "vlSelf->" + name


def chains(body):
    group = []
    end = 0
    for m in STORE.finditer(body):
        if body[end:m.start()].strip() or (group and group[0][1] != m[1]):
            if group:
                yield group
            group = []
        group.append(m)
        end = m.end()
    if group:
        yield group


def analyze(group, types):
    cost = sum(m[3].count(".") for m in group)
    if len(group) < 3 or cost < 60 or any("WORDSEL" in m[3] for m in group):
        return None
    inputs, outputs, steps = [], [], []
    for m in group:
        dest = spelling(m[2])
        if m[5] != dest or dest not in types:
            return None
        reads = [spelling(k) for k in m[4].split()]
        tokens = [x for x in TOKEN.findall(m[6]) if x not in ("CData", "SData", "IData", "QData")]
        if Counter(tokens) != Counter(reads) or any(x not in types for x in reads):
            return None
        if re.search(r"[^\s()<>~!?:&|^+*= -]", re.sub(r"[\w]+|->", "", m[6])):
            return None
        for x in tokens:
            if x not in outputs and x not in inputs:
                inputs.append(x)
        # Resolve reads before advancing this store's version, including feedback.
        def rename(token):
            x = token[0]
            if x in outputs:
                return f"v{outputs.index(x)}"
            return f"a{inputs.index(x)}" if x in inputs else x

        rhs = " ".join(TOKEN.sub(rename, m[6]).split())
        if dest not in outputs:
            outputs.append(dest)
        steps.append(f"v{outputs.index(dest)} = {rhs};")
    if not 1 <= len(inputs) <= 6 or len(outputs) > 32:
        return None
    signature = (tuple(types[x] for x in inputs), tuple(types[x] for x in outputs), tuple(steps))
    return inputs, outputs, signature, cost


def live_fields(inputs, outputs, region, occurrences):
    """Only elide initialized scalar locals confined to a single chain.

    Keep any reference outside the chain (including before it for loop
    backedges or address escape), every feedback input and all model storage.
    """
    inside = Counter(TOKEN.findall(region))
    return tuple(i for i, x in enumerate(outputs)
                 if x.startswith("vlSelf->") or x in inputs or occurrences[x] != inside[x])


def wrapper(index, kernel, inputs, outputs, original, live=None):
    if live is None:
        live = range(len(outputs))
    check = " && ".join(f"in{n} == {x}" for n, x in enumerate(inputs))
    save = "\n".join(f"in{n} = {x};" for n, x in enumerate(inputs))
    keys = "\n".join(f"static decltype({x}) in{n};" for n, x in enumerate(inputs))
    compare = " && ".join(f"result.v{n} == {outputs[n]}" for n in live)
    replay = "\n".join(f"{outputs[n]} = result.v{n};" for n in live)
    return f"""{{
    static bool valid;
    static Result{kernel} result;
    {keys}
    if (!(valid && {check})) {{
        {save}
        result = island{kernel}({', '.join(inputs)});
        valid = true;
#ifdef EXPR_SHADOW
        ++misses[{index}];
#endif
    }}
#ifdef EXPR_SHADOW
    ++visits[{index}];
    {original}
    if (!({compare})) {{
        std::fprintf(stderr, "island mismatch {index}\\n");
        std::_Exit(96);
    }}
#else
    {replay}
#endif
}}
"""


def emit(out, kernels, count):
    types = ['#pragma once\n#include "verilated.h"']
    header = ['#include "results.h"\n#include <cstdio>\n#include <cstdlib>']
    code = ['#include "results.h"']
    binds = []
    for (params, results, steps, live), i in kernels.items():
        args = ", ".join(f"{t} a{j}" for j, t in enumerate(params))
        fields = " ".join(f"{t} v{j};" for j, t in enumerate(results))
        projected = " ".join(f"{results[j]} v{j};" for j in live)
        types.append(f"struct Result{i} {{ {projected} }};")
        header.append(f"inline Result{i} (*island{i})({args});")
        binds.append(f'check(LLVMOrcLLJITLookup(jit, &addr, "island{i}"));\n'
                     f'island{i} = reinterpret_cast<decltype(island{i})>(addr);')
        values = ", ".join(f"v{j}" for j in live)
        code.extend([f'extern "C" Result{i} island{i}({args}) {{', fields, *steps,
                     f"return {{{values}}}; }}"])
    header.append(f"""
#ifdef EXPR_SHADOW
inline unsigned long long visits[{count}]{{}}, misses[{count}]{{}};
struct IslandReport {{
    ~IslandReport() {{
        for (unsigned i = 0; i < {count}; ++i)
            std::fprintf(stderr, "SITE %u %llu\\nKERNEL %u %llu\\n", i, visits[i], i, misses[i]);
    }}
}};
inline IslandReport island_report;
#endif
#ifdef G6LC_EXPR
static void check(LLVMErrorRef);
inline void bind_expressions(LLVMOrcLLJITRef jit) {{
    LLVMOrcExecutorAddress addr;
    {''.join(binds)}
}}
#endif""")
    for name, lines in (("expr.h", header), ("results.h", types), ("expr.cpp", code)):
        (out / name).write_text("\n".join(lines) + "\n")


def generate(model, epochs, out, profile, *, project=False):
    files, members = verify_epochs(model, epochs, RECEIPT)
    hot = None
    if profile:
        log, = profile
        rows = re.findall(r"^SITE (\d+) (\d+)\nKERNEL \1 (\d+)$", log.read_text(), re.M)
        hot = {int(i) for i, calls, misses in rows if int(calls) >= 10000
               and int(misses) * 10 < int(calls)}
    units, kernels, records = [], {}, []
    ordinal = 0

    def replace(fn):
        nonlocal ordinal
        body = fn[2]
        types = {"vlSelf->" + x: t for x, t in members.items() if not t.startswith("VlWide")}
        init = body.split("    // Body\n")[0]
        initialized = set(re.findall(r"^    (\w+)\s*=\s*0;", init, re.M))
        types.update({x: t for t, x in DECL.findall(init)
                      if not t.startswith("VlWide")})
        edits = []
        occurrences = None
        for group in chains(body):
            plan = analyze(group, types)
            if not plan:
                continue
            ordinal += 1
            if hot is not None and ordinal - 1 not in hot:
                continue
            inputs, outputs, signature, cost = plan
            if any(not x.startswith("vlSelf->") and x not in initialized for x in inputs):
                raise ValueError("cannot eagerly capture uninitialized local")
            index = len(records)
            begin, end = group[0].start(), group[-1].end()
            live = tuple(range(len(outputs)))
            if project:
                if occurrences is None:
                    occurrences = Counter(TOKEN.findall(body[len(init):]))
                live = live_fields(inputs, outputs, body[begin:end], occurrences)
                if not live:
                    continue
            k = kernels.setdefault((*signature, live), len(kernels))
            records.append(dict(unit=p.name, function=fn[1], ordinal=ordinal - 1, kernel=index,
                                island=k, inputs=inputs, outputs=outputs, live=live,
                                ops=cost, stores=len(group)))
            edits.append((begin, end, wrapper(index, k, inputs, outputs, body[begin:end], live)))
        for start, end, text in reversed(edits):
            body = body[:start] + text + body[end:]
        return fn[0][:fn.start(2) - fn.start()] + body + "}"

    for p in files:
        if "root__DepSet" not in p.name or p.suffix != ".cpp" or "Slow" in p.name:
            continue
        before = len(records)
        source = FUNCTION.sub(replace, p.read_text())
        if len(records) != before:
            units.append(out / p.name)
            units[-1].write_text('#include "expr.h"\n' + MARK.sub("", source))
    if not records or (profile and [int(i) for i, _, _ in rows] != list(range(ordinal))):
        raise ValueError("empty selection or incomplete discovery profile")
    (out / "sites.json").write_text(json.dumps(records, indent=2))
    emit(out, kernels, len(records))
    print("islands", len(records), "kernels", len(kernels), "units", len(units), flush=True)
    return units


def compare_aot(model, control, out):
    """Reuse the exact callers and bitcode, leaving the control's FMA ORC intact."""
    def llvm(*args):
        return subprocess.check_output(["llvm-config", *args], text=True).strip()

    if digest(out / "control") != IMAGE or (out / "native").exists():
        raise ValueError("requires an existing island build without a native arm")
    records = json.loads((out / "sites.json").read_text())
    units = sorted({out / r["unit"] for r in records})
    objects, common, libs = link_inputs(model, control, units, llvm)
    changed = [out / ("fast-" + p.stem + ".o") for p in units]
    cxx = os.environ["CXX"]
    include = Path(os.environ["VERILATOR_ROOT"]) / "include"
    base = control / "jitmemo-engine.o"
    link = [cxx, "-Wl,--build-id", *objects]
    tail = [*common, "-pthread", "-latomic", *libs]
    subprocess.run([*link, base, *tail, "-o", "check-control"], cwd=out, check=True)
    if digest(out / "check-control") != IMAGE:
        raise ValueError("grouped control mismatch")
    declarations = re.findall(r'^extern "C" Result\d+ island\d+\([^\n]*\)',
                              (out / "expr.cpp").read_text(), re.M)
    indices = sorted({r["island"] for r in records})
    if indices != list(range(len(declarations))):
        raise ValueError("unexpected expression symbols")
    # Declare the C symbols under different C++ names from the pointer slots.
    bindings = ['#include "expr.h"']
    for i, decl in enumerate(declarations):
        bindings.append(decl.replace(f"island{i}(", f"native{i}(") + ";")
    bindings.append("struct Bind { Bind() {")
    bindings.extend(f"island{i} = native{i};" for i in indices)
    bindings.append("} } bind_islands;")
    (out / "native.cpp").write_text("\n".join(bindings) + "\n")
    clang = Path(llvm("--bindir")) / "clang++"
    subprocess.run([clang, "-O3", "-march=native", "-c", "expr.bc", "-o", "aot.o"],
                   cwd=out, check=True)
    subprocess.run(["objcopy", *(f"--redefine-sym=island{i}=native{i}" for i in indices),
                    "aot.o", "renamed.o"], cwd=out, check=True)
    subprocess.run([cxx, "-O3", "-std=gnu++17", "-I", include, "-I", include / "vltstd",
                    "-c", "native.cpp", "-o", "native.o"], cwd=out, check=True)
    subprocess.run([*link, *changed, base, "native.o", "renamed.o", *tail, "-o", "native"],
                   cwd=out, check=True)
    print("native", digest(out / "native"))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("model", "epochs", "control", "out"):
        parser.add_argument(key, type=lambda p: Path(p).resolve())
    parser.add_argument("--profile", type=Path, nargs=1, help="full island shadow stderr")
    parser.add_argument("--aot-control", action="store_true", help="add native arm to existing build")
    parser.add_argument("--live-outs", action="store_true", help="omit confined local results")
    args = parser.parse_args()
    if args.aot_control:
        compare_aot(args.model, args.control, args.out)
    else:
        def selected(model, epochs, out, profile):
            return generate(model, epochs, out, profile, project=args.live_outs)

        build(args.model, args.epochs, args.control, args.out, args.profile, selected)
