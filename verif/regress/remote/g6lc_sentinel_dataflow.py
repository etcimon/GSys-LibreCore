# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Index compiler DFG snapshots, without task, host ISA or trace prerequisites."""
from collections import Counter, defaultdict
from math import isqrt


def transpose_reduction(k, nodes, inputs, users):
    """Identify complete static square-transpose/column-reduction cones, not execution hotness."""
    matrix = nodes[k]
    size = matrix["bits"]
    side = isqrt(size)
    if (not 8 <= side <= 64 or side*side != size or len(users[k]) != side
            or matrix["keep"] or matrix["module_refs"] or matrix["external_refs"]):
        return None
    mask = None
    columns = {}
    for s in users[k]:
        sel = nodes[s]
        if (sel["op"] != "SEL" or sel["bits"] != side or sel["lsb"] % side
                or not 0 <= sel["lsb"] < size or len(users[s]) != 1):
            return None
        a, = users[s]
        if nodes[a]["op"] != "AND" or len(users[a]) != 1 or len(inputs[a]) != 2:
            return None
        r, = users[a]
        other = inputs[a][1] if inputs[a][0] == s else inputs[a][0]
        if (nodes[r]["op"] != "REDOR" or nodes[other]["op"] != "VARPACKED"
                or nodes[other]["bits"] != side or (mask is not None and other != mask)):
            return None
        mask = other
        columns[sel["lsb"]//side] = r
    if len(columns) != side:
        return None
    # Follow only the explicitly recorded drivers of this internal temporary.
    # Verify every destination bit once; sorting by input slot alone is unsound
    # for e.g. 40-bit columns split among 64-bit drivers.
    source = None
    offset = 0
    for _, root, start in sorted(matrix["inputs"], key=lambda t: t[2]):
        if start != offset:
            return None
        stack = [root]
        budget = 2*nodes[root]["bits"]-1
        while stack:
            n = stack.pop()
            node = nodes[n]
            if budget <= 0 or len(users[n]) != 1:
                return None
            budget -= 1
            if node["op"] == "CONCAT":
                stack.extend((inputs[n][0], inputs[n][1]))
                continue
            if (node["op"] != "SEL" or node["bits"] != 1 or offset >= size
                    or node["lsb"] != (offset % side)*side + offset//side):
                return None
            src = inputs[n][0]
            if (nodes[src]["op"] != "VARPACKED" or nodes[src]["bits"] != size
                    or src == k or (source is not None and src != source)):
                return None
            source = src
            offset += 1
        if offset != start + nodes[root]["bits"]:
            return None
    if offset != size:
        return None
    return dict(operation="masked_transpose_reductions", side=side, source=source, mask=mask,
                reduction_vertices=[columns[c] for c in range(side)],
                evidence="static bit map and consumer set only; check SCC and source epoch before fusion")


def shared_controls(nodes, inputs, users):
    """Separate direct same-width consumers; do not cross storage or infer epochs."""
    groups = defaultdict(list)
    for k, n in nodes.items():
        if not users[k]:
            continue
        ins = inputs[k]
        if n["op"] == "COND" and set(ins) == {0, 1, 2}:
            guard = ins[0]
            if (nodes[guard].get("bits") == 1 and nodes[guard]["op"] != "CONST"
                    and ins[1] != ins[2] and n.get("bits")
                    and all(nodes[ins[i]].get("bits") == n["bits"] for i in (1, 2))):
                groups["shared_guard", guard, n["bits"]].append(k)
        elif n["op"] == "EQ" and set(ins) == {0, 1} and n.get("bits") == 1:
            a, b = ins[0], ins[1]
            if nodes[a]["op"] == "CONST":
                a, b = b, a
            width = nodes[a].get("bits")
            if (nodes[b]["op"] == "CONST" and nodes[a]["op"] != "CONST"
                    and width and width == nodes[b].get("bits")):
                groups["shared_decode", a, width].append(k)
    for (operation, source, width), members in groups.items():
        if len(members) >= 2:
            # Anchor at a member, not the source: a single guard can feed
            # several widths and region IDs are unique within a snapshot.
            attrs = dict(operation=operation, source=source, lane_bits=width,
                         members=sorted(members))
            # A narrow key compared many times may represent replication
            # rather than independent SIMD lanes. Snapshot CONST nodes do not
            # encode values; only the compiler can prove equivalence after X handling.
            if operation == "shared_decode" and width < (len(members) - 1).bit_length():
                attrs.update(binary_key_space=1 << width, probe_candidates=["decode_reuse"])
            yield min(members), attrs


def lane_tree(leaves, nodes, inputs, users):
    """Cheap necessary arm shapes, not a substitute for the compiler matcher."""
    def packed_sel(v):
        return (nodes[v]["op"] == "SEL" and nodes[v]["bits"] == 1
                and nodes[inputs[v][0]]["op"] == "VARPACKED")

    def mux_arm(v):
        return (nodes[v]["op"] == "AND" and len(users[v]) == 1
                and any(packed_sel(x) for x in inputs[v].values()))

    def predicate_arm(v):
        if nodes[v]["op"] != "NOT" or len(users[v]) != 1:
            return False
        return mux_arm(inputs[v][0])

    kind = None
    for v in leaves:
        op, ins = nodes[v]["op"], inputs[v]
        if op == "AND" and any(predicate_arm(x) for x in ins.values()):
            candidate = "predicate_lane_tree"
        elif op == "COND" and packed_sel(ins[1]) and packed_sel(ins[2]):
            candidate = "mux_lane_tree"
        elif op == "OR" and all(mux_arm(x) for x in ins.values()):
            candidate = "mux_lane_tree"
        else:
            return None
        if kind and kind != candidate:
            return None
        kind = candidate
    return kind


def shared_addends(nodes, inputs, users):
    """Find X+(A+Y), X+(B+Y) banks without crossing a truncation or storage edge."""
    groups = defaultdict(list)
    for root, n in nodes.items():
        width = n.get("bits", 0)
        if n["op"] != "ADD" or width < 2 or not users[root] or set(inputs[root]) != {0, 1}:
            continue
        x, inner = inputs[root][0], inputs[root][1]
        if nodes[x]["op"] == "ADD":
            x, inner = inner, x
        if (nodes[x]["op"] in ("ADD", "CONST") or nodes[inner]["op"] != "ADD"
                or len(users[inner]) != 1 or set(inputs[inner]) != {0, 1}):
            continue
        a, b = inputs[inner][0], inputs[inner][1]
        if (len({root, inner, x, a, b}) != 5
                or any(nodes[v].get("bits") != width for v in (x, inner, a, b))):
            continue
        for y, varying in ((a, b), (b, a)):
            if nodes[y]["op"] != "CONST":
                groups[width, x, y].append((root, inner, varying))
    # A sum can be in two possible banks. Prefer larger disjoint sets;
    # do not count the same add twice or charge a shared inner expression.
    used = set()
    for width, x, y in sorted(groups, key=lambda k: (-len(groups[k]), k)):
        terms = sorted(t for t in groups[width, x, y] if not used.intersection(t[:2]))
        if len({t[2] for t in terms}) < 2:
            continue
        members = [v for root, inner, _ in terms for v in (root, inner)]
        used.update(members)
        yield terms[0][0], dict(operation="shared_addends", common=[x, y], lane_bits=width,
                                members=members, varying=[t[2] for t in terms])


def guarded_mask(leaves, nodes, inputs, users):
    """LSB-first match for V3DfgOptimizer's guardEmptyMasks, not an isolated REDOR."""
    mask = None
    for bit, lane in enumerate(leaves):
        if nodes[lane]["op"] != "AND" or set(inputs[lane]) != {0, 1}:
            return None
        sel, red = inputs[lane][0], inputs[lane][1]
        if nodes[red]["op"] == "SEL":
            sel, red = red, sel
        if (nodes[sel]["op"] != "SEL" or nodes[sel]["bits"] != 1
                or nodes[sel]["lsb"] != bit or set(inputs[sel]) != {0}):
            return None
        src = inputs[sel][0]
        if (nodes[src]["op"] != "VARPACKED" or nodes[src]["bits"] != len(leaves)
                or (mask is not None and src != mask)):
            return None
        mask = src
        if nodes[red]["op"] == "NOT":
            if len(users[red]) != 1 or set(inputs[red]) != {0}:
                return None
            red = inputs[red][0]
        if nodes[red]["op"] != "REDOR" or len(users[red]) != 1 or set(inputs[red]) != {0}:
            return None
        term = inputs[red][0]
        if (nodes[term]["op"] != "AND" or len(users[term]) != 1
                or set(inputs[term]) != {0, 1} or mask not in inputs[term].values()):
            return None
    return mask


def packed_fields(nodes, inputs, users):
    """Deinterlace equal-width direct reads without walking storage drivers."""
    fields = defaultdict(lambda: defaultdict(list))
    for k, n in nodes.items():
        if n["op"] != "SEL" or not users[k] or set(inputs[k]) != {0}:
            continue
        src = inputs[k][0]
        if nodes[src]["op"] != "VARPACKED":
            continue
        width, start = n["bits"], n["lsb"]
        if width > 0 and 0 <= start <= nodes[src]["bits"] - width:
            fields[src, width][start].append(k)

    for (src, width), by_offset in fields.items():
        # Partition into disjoint maximal regular runs. Never fill holes or
        # duplicate a lane to complete a word. Keep repeated readers explicit.
        offsets = sorted(by_offset)
        i = 0
        while i + 3 < len(offsets):
            stride = offsets[i + 1] - offsets[i]
            if stride < width or any(offsets[i + j] != offsets[i] + j * stride for j in (2, 3)):
                i += 1
                continue
            end = i + 4
            while end < len(offsets) and offsets[end] - offsets[end - 1] == stride:
                end += 1
            lanes = offsets[i:end]
            members = [v for start in lanes for v in by_offset[start]]
            yield min(members), dict(operation="packed_fields", source=src, lane_bits=width,
                                     first_bit=lanes[0], stride=stride, lanes=len(lanes),
                                     members=members, readers_per_lane=[len(by_offset[x]) for x in lanes],
                                     probe_candidates=["field_slice" if stride == width else "field_deinterlace"])
            i = end


def lane_carries(nodes, inputs):
    """Screen broadcast control bits masking full array rows, not rewrite legality."""
    groups = defaultdict(Counter)
    anchors = {}
    for k, n in nodes.items():
        if n["op"] != "AND" or n.get("bits") != 1 or set(inputs[k]) != {0, 1}:
            continue
        a, b = inputs[k][0], inputs[k][1]
        if any(nodes[v]["op"] != "SEL" or nodes[v]["bits"] != 1 or set(inputs[v]) != {0}
               for v in (a, b)):
            continue
        if nodes[inputs[a][0]]["op"] == "ARRAYSEL":
            a, b = b, a
        control, row = inputs[a][0], inputs[b][0]
        if (nodes[control]["op"] != "VARPACKED" or nodes[row]["op"] != "ARRAYSEL"
                or set(inputs[row]) != {0, 1} or nodes[inputs[row][1]]["op"] != "CONST"):
            continue
        array, width = inputs[row][0], nodes[row]["bits"]
        lane, bit = nodes[a]["lsb"], nodes[b]["lsb"]
        if (nodes[array]["op"] == "VARARRAY" and 32 <= width <= 4096
                and 0 <= lane < nodes[control]["bits"] and 0 <= bit < width):
            key = control, array, width, lane
            groups[key][bit] += 1
            anchors[key] = min(k, anchors.get(key, k))
    for (control, array, width, lane), counts in groups.items():
        # Old snapshots omit CONST values. Uniform multiplicity is not proof
        # that the array index matches the gate or that consumers are ordered.
        if len(counts) == width and len(set(counts.values())) == 1:
            anchor = anchors[control, array, width, lane]
            yield anchor, dict(operation="lane_carry", control=control, source=array, lane=lane,
                               lane_bits=width, copies=counts[0], index_proven=False)


def producer_frontier(region, nodes, inputs, budget=512):
    """Trace operands to their first storage reads, never through variable drivers."""
    if region["operation"] == "lane_carry":
        stack = [region["control"], region["source"]]
    elif region["operation"] == "packed_fields":
        stack = [region["source"]]
    elif region["operation"] == "masked_transpose_reductions":
        stack = [region["source"], region["mask"]]
    else:
        stack = list(region.get("members", [region["vertex"]]))
    seen, reads, hazards = set(), set(), set()
    while stack:
        v = stack.pop()
        if v in seen:
            continue
        if len(seen) >= budget:
            hazards.add("truncated")
            break
        seen.add(v)
        n = nodes[v]
        if "name" in n:
            reads.add(v)
            if n["op"] != "VARPACKED":
                hazards.add("indexed_storage")
            if n["external_refs"] or n["module_refs"] or n["keep"]:
                hazards.add("observable_storage")
            if len(inputs[v]) > 1:
                hazards.add("multiple_drivers")
        elif n["op"] != "CONST":
            if not inputs[v]:
                hazards.add("unknown_leaf")
            stack.extend(inputs[v].values())
    # Combinational snapshots do not include procedural writes or event epochs.
    return dict(storage_vertices=sorted(reads), visited_vertices=len(seen),
                hazards=sorted(hazards), epoch_proven=False)


def dataflow_index(raw):
    nodes = {n["id"]: n for n in raw["vertices"]}
    if len(nodes) != len(raw["vertices"]):
        raise ValueError("duplicate dataflow vertex")
    inputs, users = {}, defaultdict(list)
    for k, n in nodes.items():
        ins = {}
        for slot, src, *_ in n["inputs"]:
            if src not in nodes or slot in ins:
                raise ValueError("unknown source or duplicate operand slot")
            ins[slot] = src
            users[src].append(k)
        inputs[k] = ins

    def describe(k, **attrs):
        n = nodes[k]
        return dict(vertex=k, file=n["file"], line=n["line"], consumers=len(set(users[k])), **attrs)

    regions = [describe(k, **attrs) for k, attrs in shared_controls(nodes, inputs, users)]
    regions.extend(describe(k, **attrs) for k, attrs in shared_addends(nodes, inputs, users))
    regions.extend(describe(k, **attrs) for k, attrs in packed_fields(nodes, inputs, users))
    regions.extend(describe(k, **attrs) for k, attrs in lane_carries(nodes, inputs))
    for k, n in nodes.items():
        if n["op"] == "VARPACKED" and n["inputs"]:
            candidate = transpose_reduction(k, nodes, inputs, users)
            if candidate:
                regions.append(describe(k, **candidate))
        if n["op"] == "REDOR" and nodes[inputs[k][0]]["op"] == "AND":
            regions.append(describe(k, operation="masked_reduction",
                                    operand_bits=nodes[inputs[k][0]].get("bits")))
        if n["op"] != "CONCAT" or not 2 <= n["bits"] <= 512:
            continue
        if n["bits"] != 8 and users[k] and all(
                nodes[p]["op"] == "CONCAT" and nodes[p]["bits"] <= 512 for p in users[k]):
            # Mux/predicate matching stops at 64 bits, even in wider trees.
            if n["bits"] > 64 or any(nodes[p]["bits"] <= 64 for p in users[k]):
                continue
        # Visit LSB first. Never traverse variable drivers: a variable may
        # be shared, have partial drivers, or participate in a combinational SCC.
        stack, leaves = [k], []
        shared = False
        budget = 2 * n["bits"] - 1
        while stack and budget:
            budget -= 1
            v = stack.pop()
            node = nodes[v]
            shared |= v != k and len(users[v]) > 1
            if node["op"] == "CONCAT":
                stack.extend((inputs[v][0], inputs[v][1]))
            elif node["bits"] == 1:
                leaves.append(v)
            else:
                break
        if stack or len(leaves) != n["bits"]:
            continue
        # Filter pass requests by root shape. The compiler still checks the
        # full arm, common gate, widths, X semantics and component legality.
        ops = {nodes[v]["op"] for v in leaves}
        if ops != {"SEL"}:
            if (not shared and users[k] and 8 <= len(leaves) <= 64 and len(users[k]) == 1
                    and not any(nodes[p]["op"] == "CONCAT" and nodes[p]["bits"] <= 64
                                for p in users[k])):
                if nodes[users[k][0]]["op"] == "VARPACKED":
                    mask = guarded_mask(leaves, nodes, inputs, users)
                    if mask is not None:
                        regions.append(describe(k, operation="guarded_mask_tree", mask=mask,
                                                output_bits=len(leaves), members=leaves))
                        continue
                probe = lane_tree(leaves, nodes, inputs, users)
                if probe:
                    regions.append(describe(k, operation=probe, output_bits=len(leaves), members=leaves))
            continue
        src = inputs[leaves[0]][0]
        if any(inputs[v][0] != src for v in leaves):
            continue
        ix = [nodes[v]["lsb"] for v in leaves]
        if not all(0 <= i < nodes[src]["bits"] for i in ix):
            continue
        steps = {b-a for a, b in zip(ix, ix[1:])}
        probes = []
        if steps == {1}:
            probes.append("contiguous_slice")
        elif ix == sorted(set(ix)) and ix[0] // 64 == ix[-1] // 64:
            probes.append("one_word_pext")
        if steps == {8} and len(ix) in (32, 64):
            probes.append("byte_movemask")
        if len(steps) == 1 and min(steps) >= 32:
            probes.append("strided_column_tile")
        # Static opportunity only. The compiler rechecks the expression in
        # its acyclic component after X handling, independently of this file.
        pack = (len(ix) == 8 and steps == {8} and nodes[src]["op"] == "VARPACKED"
                and nodes[src]["bits"] == 64 and not shared and bool(users[k]))
        if pack:
            probes.append("pack_byte_plane")
        regions.append(describe(k, operation="bit_select_concat", source=src,
                                source_bits=nodes[src]["bits"], output_bits=len(ix),
                                first_bit=ix[0], stride=next(iter(steps)) if len(steps) == 1 else None,
                                bit_indices=ix, probe_candidates=probes, pack_byte_plane=pack))
    for region in regions:
        region["producer_frontier"] = producer_frontier(region, nodes, inputs)
    boundaries = [describe(k, name=n["name"], keep=n["keep"], module_refs=n["module_refs"],
                           external_refs=n["external_refs"], drivers=n["inputs"])
                  for k, n in nodes.items() if "name" in n]
    return dict(schema=1, kind="static-dataflow", module=raw["module"], phase=raw["phase"],
                operations=dict(Counter(n["op"] for n in nodes.values())),
                operand_edges=sum(map(len, inputs.values())), storage=boundaries, regions=regions)
