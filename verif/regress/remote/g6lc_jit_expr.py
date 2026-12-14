#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Mine read-only RHS kernels from level-2 compiler epochs in a pinned VGSYS image."""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
import hashlib
from itertools import combinations
import json
import os
from pathlib import Path
import re
import subprocess


IMAGE = "f53a52767a4fe8f04cde524712a8e2410ef35662a24212007ebdea5d6a29e291"
EPOCHS = "e69e35c89109973179464b55314a5fdb54556e233f40aa86dffa7fa87a6bce65"
MARK = re.compile(r"^ *// VL_EPOCH(?:_END| .*)\n", re.M)
FUNCTION = re.compile(r"^VL_INLINE_OPT void (\w+___nba_\w+)\(\w+\* vlSelf\) \{\n(.*?)^}", re.M | re.S)
SITE = re.compile(r"^( +)// VL_EPOCH (\w+) (ops(?:\.\w+)*)([ :\w]*)\n"
                  r"\1vlSelf->\2\s*=([^;{}]+);\n\1// VL_EPOCH_END\n", re.M)
DECL = re.compile(r"\b([CSIQ]Data|VlWide<\d+>)/\*\d+:0\*/ (\w+);")
REF = re.compile(r"vlSelf->\w+|\b__Vtemp_\w+")


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


@dataclass(frozen=True)
class Kernel:
    result: str
    types: tuple
    rhs: str

    @property
    def domain(self):
        return {("CData",): 256, ("SData",): 65536}.get(self.types, 0)

    @property
    def params(self):
        return ", ".join(f"const {t}& a{i}" for i, t in enumerate(self.types))


def extract(site, members, temps):
    _, lhs, ops, reads, rhs = site.groups()
    types = {}
    for token in reads.split():
        tag, _, name = token.rpartition(":")
        dtype = (temps if tag == "local" else members).get(name)
        if (not dtype or tag not in ("", "local", "wide")
                or dtype.startswith("VlWide") != bool(tag)):
            return None
        types[name if tag == "local" else "vlSelf->" + name] = dtype
    if not 1 <= len(types) <= 8 or members.get(lhs) not in ("CData", "SData", "IData", "QData"):
        return None
    refs = REF.findall(rhs)
    if set(refs) != set(types) or len(refs) != len(reads.split()):
        raise ValueError("compiler and emitted operand list disagree")
    inputs = list(dict.fromkeys(refs))
    params = tuple(types[x] for x in inputs)
    normalized = REF.sub(lambda m: "a" + str(inputs.index(m[0])), rhs)
    # No textual dependency inference. Check that only arithmetic syntax,
    # approved casts, literals and the compiler's operands remain.
    residue = re.sub(r"\b(?:a\d+|[CSIQ]Data|(?:0x[\da-fA-F]+|\d+)U(?:LL)?)\b", "", normalized)
    if re.search(r"[^\s()\[\]<>~!?:&|^+*= -]", residue):
        return None
    kernel = Kernel(members[lhs], params, " ".join(normalized.split()))
    cost = ops.count(".")
    if cost < (18 if kernel.domain else 40):
        return None
    return kernel, inputs, cost


def verify_epochs(model, epochs, expected):
    files = sorted(p for p in epochs.iterdir() if p.suffix in (".cpp", ".h"))
    if {p.name for p in files} != {p.name for p in model.iterdir() if p.suffix in (".cpp", ".h")}:
        raise ValueError("unit set mismatch")
    receipt = hashlib.sha256()
    for p in files:
        data = p.read_text()
        receipt.update(hashlib.sha256(data.encode()).digest())
        if MARK.sub("", data) != (model / p.name).read_text():
            raise ValueError(f"observer changed {p.name}")
    if receipt.hexdigest() != expected:
        raise ValueError("unreviewed epoch closure")
    header, = epochs.glob("*root.h")
    members = {name: t for t, name in DECL.findall(header.read_text())}
    return files, members


def discover(model, epochs, out, profile=None):
    files, members = verify_epochs(model, epochs, EPOCHS)
    kernels, records, units = {}, [], []
    visits = None
    if profile:
        visits = Counter()
        for log in profile:
            counts = re.findall(r"^SITE (\d+) (\d+)$", log.read_text(), re.M)
            if not counts:
                raise ValueError("missing training site counters")
            visits.update({int(i): int(n) for i, n in counts})
    candidates = []

    def transform(fn):
        source = fn[2]
        temps = {n: t for t, n in DECL.findall(source.split("    // Body\n")[0])}

        def replace(site):
            selected = extract(site, members, temps)
            if not selected:
                return site[0]
            kernel, inputs, ops = selected
            ordinal = len(candidates)
            candidates.append((p.name, fn[1], site[2]))
            if visits is not None and visits[ordinal] < 1024:
                return site[0]
            index = kernels.setdefault(kernel, len(kernels))
            number = len(records)
            records.append(dict(unit=p.name, function=fn[1], lhs=site[2], ops=ops,
                                inputs=inputs, kernel=index, domain=kernel.domain, ordinal=ordinal))
            return f"""{site[1]}{{
    const auto evaluated = fast{index}({', '.join(inputs)});
#ifdef EXPR_SHADOW
    ++visits[{number}];
    const {kernel.result} reference = {site[5]};
    if (evaluated != reference) {{
        std::fprintf(stderr, "expression mismatch site={number}\\n");
        std::_Exit(96);
    }}
#endif
    vlSelf->{site[2]} = evaluated;
}}
"""
        return fn[0][:fn.start(2) - fn.start()] + SITE.sub(replace, source) + "}"

    for p in files:
        if "root__DepSet" not in p.name or p.suffix != ".cpp" or "Slow" in p.name:
            continue
        before = len(records)
        updated = FUNCTION.sub(transform, p.read_text())
        if len(records) != before:
            unit = out / p.name
            unit.write_text('#include "expr.h"\n' + MARK.sub("", updated))
            units.append(unit)
    if not kernels:
        raise ValueError("no eligible RHS")
    (out / "sites.json").write_text(json.dumps(records, indent=2))
    print("sites", len(records), "kernels", len(kernels), "units", len(units),
          "domains", Counter(s["domain"] for s in records), flush=True)
    return units, kernels, len(records)


def constant_guards(out, kernels, clang, flags):
    """Ask LLVM for input subsets under which the whole RHS folds to a constant."""
    src = ['#include "verilated.h"']
    probes = {}
    for k, i in kernels.items():
        if k.domain:
            continue
        scalar = [n for n, t in enumerate(k.types) if not t.startswith("VlWide")]
        for size in (1, 2):
            for subset in combinations(scalar, size):
                rhs = k.rhs
                for n in subset:
                    rhs = re.sub(rf"\ba{n}\b", f"{k.types[n]}(0)", rhs)
                name = f"probe{len(probes)}"
                probes[name] = i, subset
                src.append(f'extern "C" {k.result} {name}({k.params}) {{ return {rhs}; }}')
    (out / "probe.cpp").write_text("\n".join(src) + "\n")
    subprocess.run([clang, *flags, "-S", "-emit-llvm", "probe.cpp", "-o", "probe.ll"],
                   cwd=out, check=True)
    guards = {}
    for name, value in re.findall(r"^define [^\n]*@(probe\d+)\([^\n]*\{"
                                  r"\s*ret i\d+ (-?\d+)\s*\}", (out / "probe.ll").read_text(), re.M):
        i, subset = probes[name]
        guards.setdefault(i, (subset, int(value)))
    (out / "guards.json").write_text(json.dumps(guards, indent=2))
    return guards


def emit(out, kernels, count, guards):
    header = ['#pragma once\n#include "verilated.h"\n#include <cstdlib>\n#include <cstdio>']
    bodies = ['#include "verilated.h"']
    bind = []
    header.append(f"""
#ifdef EXPR_SHADOW
inline uint64_t visits[{count}]{{}}, misses[{len(kernels)}]{{}};
struct ExprReport {{
    ~ExprReport() {{
        for (unsigned i = 0; i < {count}; ++i)
            if (visits[i]) std::fprintf(stderr, "SITE %u %llu\\n", i, (unsigned long long)visits[i]);
        for (unsigned i = 0; i < {len(kernels)}; ++i)
            std::fprintf(stderr, "KERNEL %u %llu\\n", i, (unsigned long long)misses[i]);
    }}
}};
inline ExprReport report;
#endif""")
    for k, i in kernels.items():
        args = ", ".join(f"a{n}" for n in range(len(k.types)))
        bodies.append(f'extern "C" {k.result} rhs{i}({k.params}) {{ return {k.rhs}; }}')
        header.append(f"inline {k.result} (*fn{i})({k.params}) = nullptr;\n"
                      f"inline {k.result} fast{i}({k.params}) {{")
        if i in guards:
            subset, value = guards[i]
            condition = " && ".join(f"a{n} == 0" for n in subset)
            header.append(f"if ({condition}) return static_cast<{k.result}>({value});")
        if k.domain:
            # Tag the full storage value, not just the nominal SV width.
            header.append(f"struct Entry {{ {k.types[0]} tag; {k.result} value; bool valid; }};\n"
                          "static Entry table[256]{};\n"
                          "auto& e = table[a0 & 255U];\n"
                          "if (e.valid && e.tag == a0) return e.value;")
        header.append(f"#ifdef EXPR_SHADOW\n++misses[{i}];\n#endif\n"
                      f"const auto result = fn{i}({args});")
        if k.domain:
            header.append("e = {a0, result, true};")
        header.append("return result; }")
        bind.append(f'check(LLVMOrcLLJITLookup(jit, &addr, "rhs{i}"));\n'
                    f'fn{i} = reinterpret_cast<decltype(fn{i})>(addr);')
    header.extend(["#ifdef G6LC_EXPR", "static void check(LLVMErrorRef);",
                   "inline void bind_expressions(LLVMOrcLLJITRef jit) { LLVMOrcExecutorAddress addr;",
                   *bind, "}", "#endif"])
    (out / "expr.h").write_text("\n".join(header) + "\n")
    (out / "expr.cpp").write_text("\n".join(bodies) + "\n")


def build(model, epochs, control, out, profile=None, region_generator=None):
    if digest(control / "jitmemo") != IMAGE:
        raise ValueError("requires reviewed grouped ORC control")
    out.mkdir()
    if region_generator:
        units = region_generator(model, epochs, out, profile)
    else:
        units, kernels, count = discover(model, epochs, out, profile)
    cxx = os.environ["CXX"]
    include = Path(os.environ["VERILATOR_ROOT"]) / "include"
    flags = ["-O3", "-march=native", "-std=gnu++17", "-I", include, "-I", include / "vltstd"]

    def llvm(*args):
        return subprocess.check_output(["llvm-config", *args], text=True).strip()

    def run(*args):
        subprocess.run(args, cwd=out, check=True)

    tools = Path(llvm("--bindir"))
    if not region_generator:
        guards = constant_guards(out, kernels, tools / "clang++", flags) if profile else {}
        emit(out, kernels, count, guards)
    run(tools / "clang++", *flags, "-emit-llvm", "-c", "expr.cpp", "-o", "expr.bc")
    if not region_generator:
        validate_ir(out, tools, len(kernels))
    link_arms(model, control, out, units, tools, flags, cxx, llvm, run)


def validate_ir(out, tools, count):
    subprocess.run([tools / "llvm-dis", "expr.bc", "-o", "expr.ll"], cwd=out, check=True)
    ir = (out / "expr.ll").read_text()
    functions = re.findall(r"^define [^\n]*@rhs\d+\([^\n]*\) [^{]*#(\d+)[^{]*\{(.*?)^}",
                           ir, re.M | re.S)
    constants = set(re.findall(r"^@([\w.]+) = private unnamed_addr constant ", ir, re.M))
    for attr, body in functions:
        props = re.search(rf"^attributes #{attr} = (.*)", ir, re.M)[1]
        # Clang lowers some constant muxes to private read-only switch tables.
        externals = set(re.findall(r"@([\w.]+)", body)) - constants
        if (not re.search(r"memory\((?:none|argmem: read|read, inaccessiblemem: none)\)", props)
                or any(not name.startswith("llvm.") for name in externals)
                or re.search(r"\b(?:store|atomicrmw|volatile|invoke|cmpxchg)\b", body)):
            raise ValueError("non-readonly LLVM kernel")
    if len(functions) != count:
        raise ValueError("missing LLVM function")


def link_inputs(model, control, units, llvm):
    objects = sorted((p for p in control.glob("jitmemo-*.o") if "engine" not in p.name),
                     key=lambda p: (next(i for i, tag in enumerate(
                         ("fma__pi15", "cast_multi__pi16", "noncomp__pi17", "root__", "lzc__W33"))
                         if tag in p.name), p.name))
    if set(p.stem[8:] for p in objects) & set(p.stem for p in units):
        raise ValueError("conflict with grouped scheduler")
    common = [model / n for n in ("verilated.o", "verilated_dpi.o", "verilated_timing.o",
                                  "verilated_threads.o", "Vtb_g6lc_apu_vgsys__ALL.a")]
    libs = llvm("--ldflags", "--libs", "orcjit", "native", "bitreader").split()
    return objects, common, libs


def link_arms(model, control, out, units, tools, flags, cxx, llvm, run):
    run(tools / "llvm-link", control / "kernel.bc", "expr.bc", "-o", "all.bc")
    (out / "kernel_bc.h").write_text("static const unsigned char kernel_bc[] = {"
                                    + ",".join(map(str, (out / "all.bc").read_bytes())) + "};\n")
    objects, common, libs = link_inputs(model, control, units, llvm)
    run(cxx, "-Wl,--build-id", *objects, control / "jitmemo-engine.o", *common,
        "-pthread", "-latomic", *libs, "-o", "control")
    if digest(out / "control") != IMAGE:
        raise ValueError("retained objects do not reproduce grouped ORC")
    for mode in ("shadow", "fast"):
        extra = ["-DEXPR_SHADOW"] if mode == "shadow" else []

        def compile_unit(path):
            obj = mode + "-" + path.stem + ".o"
            run(cxx, *flags, "-fcoroutines", "-DVL_TIME_CONTEXT", "-I", model,
                *extra, "-c", path, "-o", obj)
            return obj

        with ThreadPoolExecutor(max_workers=4) as pool:
            changed = list(pool.map(compile_unit, units))
        engine = mode + "-engine.o"
        llvm_flags = [f for f in llvm("--cxxflags").split() if f != "-D__STDC_FORMAT_MACROS"]
        run(cxx, *llvm_flags, *flags, "-I.", "-DG6LC_FMA", "-DG6LC_EXPR",
            *extra, "-c", Path(__file__).resolve().with_name("g6lc_jit_lzc.cpp"), "-o", engine)
        run(cxx, "-Wl,--build-id", *objects, *changed, engine, *common,
            "-pthread", "-latomic", *libs, "-o", mode)
        print(mode, digest(out / mode), flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("model", "epochs", "control", "out"):
        parser.add_argument(key, type=lambda p: Path(p).resolve())
    parser.add_argument("--profile", type=Path, nargs="+", help="training shadow stderr logs")
    build(**vars(parser.parse_args()))
