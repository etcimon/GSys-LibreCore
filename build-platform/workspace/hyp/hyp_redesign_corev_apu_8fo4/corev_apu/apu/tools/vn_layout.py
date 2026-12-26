# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Canonical descriptor layout rows; independent of wire encoding."""


def descriptor_bindings(payload, count):
    """Parse kept binding headers and optional sampler arrays."""
    # D-BIND: rows live in the set's memory directory — the legality cap
    # is APU_DESC_BND (256), matching vnfront's StDiHdrC check.
    if not 0 <= count <= 256:
        return None
    bindings = []
    pos = 0
    for _ in range(count):
        if pos + 5 > len(payload):
            return None
        binding, kind, size, flags, ns = payload[pos:pos + 5]
        pos += 5
        if pos + 2 * ns > len(payload) or (ns and (ns != size or kind not in (0, 1))):
            return None
        samplers = [payload[pos + 2 * i] | (payload[pos + 2 * i + 1] << 32)
                    for i in range(ns)]
        bindings.append((binding & 0xFFFF, kind & 0xFF, size & 0xFFFF,
                         flags, samplers))
        pos += 2 * ns
    return sorted(bindings, key=lambda b: b[0]) if pos == len(payload) else None


def binding_seq(payload, count):
    """-> [(binding, descriptorCount)] in wire (pBindings array) order, or
    None if malformed.  Parallel to a pBindingFlags[] prefix: element i
    describes pBindings[i] before descriptor_bindings() sorts by binding
    number.  DI-H2 needs array order to line flags up with bindings."""
    if not 0 <= count <= 256:
        return None
    seq = []
    pos = 0
    for _ in range(count):
        if pos + 5 > len(payload):
            return None
        binding, _kind, size, _fl, ns = payload[pos:pos + 5]
        pos += 5
        if pos + 2 * ns > len(payload):
            return None
        seq.append((binding & 0xFFFF, size & 0xFFFF))
        pos += 2 * ns
    return seq if pos == len(payload) else None


def descriptor_rows(payload, count):
    """Return rows in binding order, or None for exceeded/invalid row limits.

    D-BIND: each set's arena slice opens with its binding directory —
    ceil(nbind/4) 32-byte words of packed bindrows — so record offsets
    start that far into the slice (mirrors vnfront dsl_off_q init)."""
    bindings = descriptor_bindings(payload, count)
    if bindings is None:
        return None
    rows = []
    off = (count + 3) >> 2
    ndyn = 0
    previous = None
    for binding, kind, size, _flags, _samplers in bindings:
        dynamic = int(kind in (8, 9))
        if (binding == previous or off + size > 2047 or
                (dynamic and ndyn + size > 16)):
            return None
        rows.append((binding, kind, size, off, dynamic, ndyn))
        off += size
        if dynamic:
            ndyn += size
        previous = binding
    return rows


def descriptor_row_words(row, immutable=False):
    binding, kind, size, off, dynamic, ndyn = row
    return (((binding & 0xFF) << 24) | (kind << 16) | size,
            ((binding >> 8) << 24) | (off << 12) |
            (dynamic << 11) | (int(immutable) << 10) | (ndyn & 0xF))
