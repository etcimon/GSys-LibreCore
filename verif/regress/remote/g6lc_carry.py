# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Backward bit demand for optimized combinational snapshots, not epoch proof."""
from collections import Counter, defaultdict, deque


def full(width):
    return (1 << width) - 1


def transfer(node, widths, demand):
    """Operand masks in slot order. None means an opaque, full-input boundary."""
    op, width = node["op"], node.get("bits", 0)
    if not width or not all(widths):
        return None
    if demand < 0 or demand.bit_length() > width:
        raise ValueError("out-of-range bit demand")
    if op == "SEL" and len(widths) == 1:
        start = node.get("lsb", -1)
        if 0 <= start <= widths[0] - width:
            return (demand << start,)
    if op == "CONCAT" and len(widths) == 2 and sum(widths) == width:
        return demand >> widths[1], demand & full(widths[1])
    if op == "COND" and widths == (1, width, width):
        return int(bool(demand)), demand, demand
    if op == "NOT" and widths == (width,):
        return (demand,)
    if widths == (width, width):
        if op in ("AND", "OR", "XOR"):
            return demand, demand
        if op in ("ADD", "SUB", "MUL"):
            # Bit k can depend on every lower bit, even across unused gaps.
            prefix = full(demand.bit_length())
            return prefix, prefix
    if op == "EXTENDS" and len(widths) == 1 and widths[0] <= width:
        sign = (1 << (widths[0] - 1)) if demand >> widths[0] else 0
        return ((demand & full(widths[0])) | sign,)
    return None


def runs(mask):
    """Disjoint half-open source ranges, least significant first."""
    while mask:
        start = (mask & -mask).bit_length() - 1
        end = (mask ^ (mask + (1 << start))).bit_length() - 1
        yield start, end
        mask &= ~full(end)


def window_mask(op, source_bits, output_bits, demand, amount):
    """Project one resolved unsigned offset. None requires original bounds handling."""
    if (amount < 0 or demand < 0 or demand.bit_length() > output_bits
            or min(source_bits, output_bits) <= 0):
        raise ValueError("invalid window")
    if op == "MUX":
        return demand << amount if amount <= source_bits - output_bits else None
    if source_bits != output_bits or op not in ("SHIFTL", "SHIFTR", "SHIFTRS"):
        return None
    if op == "SHIFTL":
        return demand >> amount if amount < source_bits else 0
    # Saturate before shifting: the SV amount may be wider than a host word.
    offset = min(amount, source_bits)
    source = (demand << offset) & full(source_bits)
    if op == "SHIFTRS" and demand >> (source_bits - offset):
        source |= 1 << (source_bits - 1)
    return source


def window_plans(nodes, operands, masks, word_bits):
    """Describe one-evaluation input windows without narrowing static producer demand."""
    for v, args in operands.items():
        n = nodes[v]
        if n["op"] not in ("MUX", "SHIFTL", "SHIFTR", "SHIFTRS") or len(args) != 2:
            continue
        source, offset = args
        width = nodes[source].get("bits", 0)
        if (width <= word_bits or not masks[v] or nodes[offset]["op"] == "CONST"
                or not nodes[offset].get("bits")
                or window_mask(n["op"], width, n["bits"], masks[v], 0) is None):
            continue
        ranges = list(runs(masks[v]))
        # Arbitrary alignment can consume one extra word per disjoint interval.
        words = sum((end - start + 2 * word_bits - 2) // word_bits for start, end in ranges)
        total = (width + word_bits - 1) // word_bits
        yield v, dict(op=n["op"], bits=n["bits"], source=source, offset=offset,
                      source_bits=width, output_ranges=ranges, source_words=total,
                      max_window_words=min(words, total), requires_bounds=n["op"] == "MUX",
                      file=n["file"], line=n["line"])


def route(nodes, operands, root, budget=512):
    """Map output ranges onto opaque producers, preserving order and duplicates."""
    stack = [(root, 0, nodes[root]["bits"], 0)]
    pieces = []
    visited = []
    while stack:
        v, lo, hi, dst = stack.pop()
        n = nodes[v]
        if n["op"] not in ("SEL", "CONCAT"):
            pieces.append((dst, v, lo, hi - lo))
            continue
        if len(visited) >= budget:
            return None
        visited.append(v)
        args = operands[v]
        widths = tuple(nodes[a].get("bits", 0) for a in args)
        if transfer(n, widths, 0) is None:
            return None
        if n["op"] == "SEL":
            stack.append((args[0], lo + n["lsb"], hi + n["lsb"], dst))
            continue
        split = widths[1]
        if hi > split:
            stack.append((args[0], max(lo - split, 0), hi - split, dst + max(split - lo, 0)))
        if lo < split:
            stack.append((args[1], lo, min(hi, split), dst))
    if len(visited) < 2 or not pieces:
        return None
    # Coalesce adjacent source slices across arbitrary tree boundaries.
    segments = []
    for dst, v, start, size in pieces:
        if segments and segments[-1][1] == v and sum(segments[-1][2:]) == start:
            segments[-1][3] += size
        else:
            segments.append([dst, v, start, size])
    sources = {p[1] for p in segments}
    kind = "mixed"
    stride = None
    if len(segments) == 1:
        kind = "contiguous"
    elif len(sources) == 1:
        kind = "gather"
        steps = {b[2] - a[2] for a, b in zip(segments, segments[1:])}
        if len(steps) == 1 and len({p[3] for p in segments}) == 1:
            stride = steps.pop()
            kind = "strided" if stride else "broadcast"
    return dict(kind=kind, stride=stride, segments=segments, members=sorted(set(visited)))


def analyze(nodes, word_bits=32, windows=None):
    """Union every reader before projecting through a producer; never follow storage."""
    if word_bits <= 0:
        raise ValueError("expected positive word width")
    pending = Counter()
    operands = {}
    consumers = defaultdict(set)
    for v, n in nodes.items():
        if n["op"] in ("VARPACKED", "VARARRAY"):
            # Each driver is a separate observable sink, even on internal temporaries.
            continue
        edges = sorted(n["inputs"])
        if [e[0] for e in edges] != list(range(len(edges))):
            raise ValueError("noncanonical operand slots")
        operands[v] = tuple(e[1] for e in edges)
        pending.update(operands[v])
        if n["op"] not in ("SEL", "CONCAT"):
            for a in operands[v]:
                consumers[a].add(v)
    sinks = {e[1] for n in nodes.values() if n["op"] in ("VARPACKED", "VARARRAY")
             for e in n["inputs"]}
    queue = deque(v for v in nodes if not pending[v])
    exits = set(queue) | sinks | consumers.keys()
    masks = defaultdict(int)
    result = {}
    while queue:
        v = queue.popleft()
        n = nodes[v]
        width = n.get("bits", 0)
        if v in sinks or v not in masks:
            masks[v] = full(width)
        args = operands.get(v, ())
        widths = tuple(nodes[a].get("bits", 0) for a in args)
        projected = transfer(n, widths, masks[v])
        if projected is not None:
            # A sparse arithmetic result still requires lower-word carries.
            effective = projected[0] if n["op"] in ("ADD", "SUB", "MUL") else masks[v]
            ranges = list(runs(effective))
            words = set()
            for lo, hi in ranges:
                words.update(range(lo // word_bits, (hi - 1) // word_bits + 1))
            total = (width + word_bits - 1) // word_bits
            result[v] = dict(op=n["op"], bits=width, ranges=ranges,
                             omitted_words=total - len(words), file=n["file"], line=n["line"])
            if v in exits and n["op"] in ("SEL", "CONCAT"):
                plan = route(nodes, operands, v)
                if plan:
                    plan["consumers"] = sorted(consumers[v])
                    result[v]["route"] = plan
        for i, a in enumerate(args):
            masks[a] |= projected[i] if projected is not None else full(widths[i])
            pending[a] -= 1
            if not pending[a]:
                queue.append(a)
    if any(pending.values()):
        raise ValueError("cyclic combinational demand graph")
    if windows is not None:
        windows.update(window_plans(nodes, operands, masks, word_bits))
    return result


def route_exposure(paths, single, shared, total, *, boundary=False):
    owners = defaultdict(set)
    counts = Counter()
    periods = Counter()
    for (sha, root), path in paths.items():
        if "route" not in path:
            continue
        plan = path["route"]
        counts[plan["kind"]] += 1
        vertices = plan["members"]
        if boundary:
            vertices = plan["consumers"] + [p[1] for p in plan["segments"]]
        for v in vertices:
            owners[sha, v].add((sha, root))
    weights = Counter()
    for group, multi in ((single, False), (shared, True)):
        for origin, period in group.items():
            refs = origin if multi else (origin,)
            matches = {key for sha, v, _, _ in refs for key in owners.get((sha, v), ())}
            if len(matches) == 1:
                key = matches.pop()
                weights[key] += period
                periods[paths[key]["route"]["kind"]] += period
            else:
                periods["ambiguous" if matches else "other_marked"] += period
    return dict(static_counts=dict(counts), periods=dict(periods),
                context_pct={k: 100 * periods[k] / total for k in counts},
                top_unique=[dict(snapshot=sha, vertex=v, period=w, **paths[sha, v])
                            for (sha, v), w in weights.most_common(20)])


def exposure(paths, single, shared, total):
    """Partition marked assignment contexts once, regardless of repeated origins."""
    weights = Counter()
    sites = Counter()
    for counts, multi in ((single, False), (shared, True)):
        for origin, period in counts.items():
            refs = origin if multi else (origin,)
            keys = {(sha, v) for sha, v, _, _ in refs if (sha, v) in paths}
            candidates = [k for k in keys if paths[k]["omitted_words"]]
            if candidates:
                category = "whole_word"
                if len(candidates) == 1:
                    sites[candidates[0]] += period
                else:
                    weights["multiple_word_candidates"] += period
                    continue
            elif any(paths[k]["ranges"] != [(0, paths[k]["bits"])] for k in keys):
                category = "subword_only"
            else:
                category = "other_marked"
            weights[category] += period
    context = weights["whole_word"] + weights["multiple_word_candidates"]
    return dict(periods=dict(weights), word_context_pct=100 * context / total,
                static_vertices=len(paths),
                static_word_candidates=sum(bool(p["omitted_words"]) for p in paths.values()),
                top_unique=[dict(snapshot=sha, vertex=v, period=w, **paths[sha, v])
                            for (sha, v), w in sites.most_common(20)])
