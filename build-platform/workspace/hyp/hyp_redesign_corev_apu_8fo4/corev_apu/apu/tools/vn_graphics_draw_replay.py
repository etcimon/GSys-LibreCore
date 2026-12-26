#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""DrawPlan -> DrawExec conversion for bounded native draw replay.

Converts one recorded draw plan into a single executor operation chaining
fetch, vertex shade, raster, fragment shade and writeback.  All six
bounded topologies (POINT/LINE/LINE_STRIP/TRIANGLE_LIST/TRIANGLE_STRIP/
TRIANGLE_FAN) are admitted; descriptor bindings, stencil, MRT, texture/
sampling, occlusion/multi-subpass, instancing/indirect and fragment
discard/quad-derivatives are implemented.  A bounded float32 late-z depth
test plus depth-bounds window, bounded single-output UNORM8 RGBA/BGRA
blend, colourWriteMask and logicOp are forwarded when the
pipeline enables them and the active subpass/framebuffer supply the
matching attachments.  Up to four active subpass colour outputs are
admitted (MRT): every target is written atomically per fragment under the
shared depth/stencil/bounds/logicOp gate, with per-attachment
colourWriteMask, per-attachment blend and pipeline-global logicOp."""
import struct

from vn_graphics_drawexec import DrawExec
from vn_graphics_fetch import Fetch, FetchVertex
from vn_graphics_writeback import LOGIC_CHANNELS
from vn_graphics_state import (DYNAMIC_PRIMITIVE_RESTART,
                               DYNAMIC_RASTERIZER_DISCARD,
                               DYNAMIC_CULL_MODE, DYNAMIC_FRONT_FACE,
                               DYNAMIC_DEPTH_TEST_ENABLE,
                               DYNAMIC_DEPTH_WRITE_ENABLE,
                               DYNAMIC_DEPTH_COMPARE_OP,
                               DYNAMIC_DEPTH_BOUNDS_TEST_ENABLE,
                               DYNAMIC_DEPTH_BOUNDS,
                               DYNAMIC_DEPTH_BIAS_ENABLE, DYNAMIC_DEPTH_BIAS,
                               DYNAMIC_PRIMITIVE_TOPOLOGY,
                               DYNAMIC_STENCIL_TEST_ENABLE, DYNAMIC_STENCIL_OP,
                               DYNAMIC_STENCIL_COMPARE_MASK,
                               DYNAMIC_STENCIL_WRITE_MASK,
                               DYNAMIC_STENCIL_REFERENCE,
                               DYNAMIC_BLEND_CONSTANTS,
                               DYNAMIC_LINE_STIPPLE, DYNAMIC_LINE_WIDTH)


def _push(stages):
    result = {}
    for stage in stages:
        result[stage.stage] = (stage.push, stage.bindings)
    if 1 not in result or 16 not in result:
        raise ValueError('graphics draw stage bindings are incomplete')
    vs_push, vs_bindings = result[1]
    fs_push, fs_bindings = result[16]
    return vs_push, fs_push, vs_bindings, fs_bindings


def _scissor(plan):
    """Effective scissor: recorded scissor intersected with the render
    area, in framebuffer coordinates."""
    sx, sy, sw, sh = plan.scissor
    ax, ay, aw, ah = plan.pass_state.area
    x, y = max(sx, ax), max(sy, ay)
    w = min(sx + sw, ax + aw) - x
    h = min(sy + sh, ay + ah) - y
    if w <= 0 or h <= 0:
        return None
    return (x, y, w, h)


def _color_targets(plan):
    """Active color outputs -> framebuffer attachments, in subpass order.
    FS must declare exactly the active output locations; the bounded
    profile admits up to four (MRT) UNORM8 outputs."""
    colors = plan.pass_state.render_pass_state.subpass_colors(plan.subpass)
    active = [(loc, ref[0]) for loc, ref in enumerate(colors)
              if ref[0] != 0xFFFFFFFF]
    if not 1 <= len(active) <= 4:
        raise ValueError('graphics draw color outputs exceed profile')
    outputs = plan.pipeline.interfaces.colors
    if sorted(o[0] for o in outputs) != sorted(loc for loc, _ in active):
        raise ValueError('graphics draw fragment outputs exceed active subpass')
    targets = []
    for location, attachment_index in active:
        if attachment_index >= len(plan.attachments):
            raise ValueError('graphics draw color attachment exceeds framebuffer')
        targets.append((location, plan.attachments[attachment_index]))
    return targets


def operation(engine, context_id, plan, remember, guards):
    """Validate `plan` and return a DrawExec op, or None when the draw's
    effective scissor is empty (no fragments can be produced)."""
    snapshot = plan.pipeline
    vs_push, fs_push, vs_bindings, fs_bindings = _push(
        plan.stage_bindings.stages)
    scissor = _scissor(plan)
    if scissor is None:
        for ref, kind in plan.references:
            remember(ref, kind)
        guards.append(plan.validate)
        return None
    targets = _color_targets(plan)
    location, attachment = targets[0]
    fixed = snapshot.fixed
    # per-attachment blend states aligned with the active targets: the
    # primary keeps `blend`, attachments 1..N-1 keep `blend_extra`.  Only
    # the plain UNORM8 four-component outputs (device fmt 2 RGBA / fmt 4
    # BGRA) have a defined dst decode; refuse others on every blended
    # attachment.
    blend_states = ((fixed.blend,) +
                    (fixed.blend_extra or ()))[:len(targets)]
    for k, (_loc, att) in enumerate(targets):
        if (k < len(blend_states) and blend_states[k] is not None and
                att.fmt not in (2, 4)):
            raise ValueError('graphics blend format exceeds profile')
        if fixed.logic_op is not None and att.fmt not in LOGIC_CHANNELS:
            raise ValueError('graphics logicOp format exceeds profile')
    # attachments 1..N-1 become extra writeback targets carrying their own
    # writeMask and optional per-attachment blend state.  Shape matches
    # Writeback.extras: (owner, offset, pitch, fmt, location, write_mask).
    extra_targets = tuple(
        (att.owner, att.offset, att.pitch, att.fmt, loc,
         fixed.color_masks[loc]) for loc, att in targets[1:])
    # resolve effective stencil: fixed.stencil is (enable, front7, back7)
    # whenever depth-stencil state exists; each vkCmdSetStencil* command
    # overrides the pipeline state only when the pipeline declared the
    # matching VkDynamicState.  The commands address disjoint field groups
    # (StencilOp->0..3, CompareMask->4, WriteMask->5, Reference->6) so they
    # merge order-independently; faceMask selects FRONT(1)/BACK(2)/BOTH(3).
    stencil = None
    if fixed.stencil is not None:
        ste, front_f, back_f = fixed.stencil
        front_f, back_f = list(front_f), list(back_f)
        dyn = fixed.dynamic
        if (DYNAMIC_STENCIL_TEST_ENABLE in dyn and
                plan.stencil_test is not None):
            ste = plan.stencil_test
        overrides = []
        if (DYNAMIC_STENCIL_OP in dyn and plan.stencil_op is not None):
            overrides.append((plan.stencil_op[0],
                              ((0, plan.stencil_op[1]),
                               (1, plan.stencil_op[2]),
                               (2, plan.stencil_op[3]),
                               (3, plan.stencil_op[4]))))
        if (DYNAMIC_STENCIL_COMPARE_MASK in dyn and
                plan.stencil_compare_mask is not None):
            overrides.append((plan.stencil_compare_mask[0],
                              ((4, plan.stencil_compare_mask[1]),)))
        if (DYNAMIC_STENCIL_WRITE_MASK in dyn and
                plan.stencil_write_mask is not None):
            overrides.append((plan.stencil_write_mask[0],
                              ((5, plan.stencil_write_mask[1]),)))
        if (DYNAMIC_STENCIL_REFERENCE in dyn and
                plan.stencil_reference is not None):
            overrides.append((plan.stencil_reference[0],
                              ((6, plan.stencil_reference[1]),)))
        for face_mask, field_updates in overrides:
            for face, table in ((0, front_f), (1, back_f)):
                if face_mask & (1 << face):
                    for fi, value in field_updates:
                        table[fi] = value
        if ste:
            stencil = (tuple(front_f), tuple(back_f))
    # bounded late-z / stencil: a pipeline depth test or stencil test needs
    # a matching depth-stencil attachment on the active subpass; the
    # framebuffer already resolved it to a geometry operand alongside the
    # colour one.  depth_fmt is the device format (12 = D32_SFLOAT float32,
    # 14 = D24S8 packed); stencilTestEnable alone (no depth test or write)
    # still activates the packed path with an ALWAYS/no-write depth tuple.
    depth = None
    depth_fmt = 12
    if fixed.depth is not None or stencil is not None:
        dref = plan.pass_state.render_pass_state.subpass_depth(plan.subpass)
        if dref is not None:
            depth_att = plan.attachments[dref[0]]
            if fixed.depth is not None:
                dte, dwe, dco = fixed.depth
                # vkCmdSetDepth{Test,Write}Enable / vkCmdSetDepthCompareOp
                # override the pipeline depth state only when the pipeline
                # declared the matching VkDynamicState; unset commands keep
                # the create-info value (bounded default).
                if (DYNAMIC_DEPTH_TEST_ENABLE in fixed.dynamic and
                        plan.depth_test is not None):
                    dte = plan.depth_test
                if (DYNAMIC_DEPTH_WRITE_ENABLE in fixed.dynamic and
                        plan.depth_write is not None):
                    dwe = plan.depth_write
                if (DYNAMIC_DEPTH_COMPARE_OP in fixed.dynamic and
                        plan.depth_compare is not None):
                    dco = plan.depth_compare
            else:
                # stencil-only: depth always passes and never writes
                dte, dwe, dco = 0, 0, 7
            depth_fmt = depth_att.fmt
            # a disabled depth test compares ALWAYS so covered fragments
            # still reach the (optional) depth write.
            depth = (depth_att.owner, depth_att.offset, depth_att.pitch,
                     dco if dte else 7, dwe)
    if stencil is not None and depth is None:
        raise ValueError('graphics stencil needs a depth-stencil attachment')
    vertices = tuple(FetchVertex(vertex.location, vertex.format,
                                 vertex.offset, vertex.stride, vertex.rate,
                                 vertex.span)
                     for vertex in plan.vertices)
    indexed = 'Indexed' in plan.command
    if plan.indirect is not None:
        direct, indirect = None, plan.indirect
    elif indexed:
        direct = tuple(plan.values)
        indirect = None
    else:
        direct = (plan.values[0], plan.values[1], plan.values[2], 0,
                  plan.values[3])
        indirect = None
    # vkCmdSetPrimitiveRestartEnable overrides the pipeline flag only when
    # the pipeline declared VK_DYNAMIC_STATE_PRIMITIVE_RESTART_ENABLE; an
    # unset dynamic command keeps the create-info value (bounded default).
    restart = fixed.restart
    if (DYNAMIC_PRIMITIVE_RESTART in fixed.dynamic and
            plan.restart is not None):
        restart = plan.restart
    discard = fixed.discard
    if (DYNAMIC_RASTERIZER_DISCARD in fixed.dynamic and
            plan.discard is not None):
        discard = plan.discard
    # vkCmdSetCullMode / vkCmdSetFrontFace override the pipeline rasterizer
    # face state only when the pipeline declared the matching VkDynamicState;
    # an unset dynamic command keeps the create-info value.
    cull = fixed.cull
    if (DYNAMIC_CULL_MODE in fixed.dynamic and plan.cull is not None):
        cull = plan.cull
    front_face = fixed.front_face
    if (DYNAMIC_FRONT_FACE in fixed.dynamic and plan.front_face is not None):
        front_face = plan.front_face
    # vkCmdSetDepthBoundsTestEnable / vkCmdSetDepthBounds override the
    # pipeline depth-bounds window only when the pipeline declared the
    # matching VkDynamicState; unset commands keep create-info values.  The
    # enable flag and the (min,max) window are tracked independently so a
    # dynamic enable can re-window a test the create-info left off.
    bounds = None
    if fixed.bounds is not None:
        bounds_enable, bmin, bmax = fixed.bounds
        if (DYNAMIC_DEPTH_BOUNDS_TEST_ENABLE in fixed.dynamic and
                plan.bounds_test is not None):
            bounds_enable = plan.bounds_test
        if (DYNAMIC_DEPTH_BOUNDS in fixed.dynamic and
                plan.bounds is not None):
            bmin, bmax = struct.unpack('<2f', struct.pack('<2I',
                *plan.bounds))
        bounds = (bmin, bmax) if bounds_enable else None
    # vkCmdSetDepthBiasEnable / vkCmdSetDepthBias override the pipeline depth
    # bias only when the pipeline declared the matching VkDynamicState;
    # unset commands keep the create-info (const,clamp,slope) triple.
    depth_bias = None
    if fixed.depth_bias is not None:
        dbe, bconst, bclamp, bslope = fixed.depth_bias
        if (DYNAMIC_DEPTH_BIAS_ENABLE in fixed.dynamic and
                plan.depth_bias_enable is not None):
            dbe = plan.depth_bias_enable
        if (DYNAMIC_DEPTH_BIAS in fixed.dynamic and
                plan.depth_bias is not None):
            bconst, bclamp, bslope = struct.unpack('<3f',
                struct.pack('<3I', *plan.depth_bias))
        depth_bias = (bconst, bclamp, bslope) if dbe else None
    # vkCmdSetPrimitiveTopology overrides the pipeline input-assembly
    # topology only when the pipeline declared VK_DYNAMIC_STATE_PRIMITIVE_TOPOLOGY;
    # unset keeps the create-info value (bounded to the 0..5 primitive set).
    topology = fixed.topology
    if (DYNAMIC_PRIMITIVE_TOPOLOGY in fixed.dynamic and
            plan.topology is not None):
        topology = plan.topology
    # vkCmdSetBlendConstants overrides the pipeline-global k0..k3 words only
    # when the pipeline declared VK_DYNAMIC_STATE_BLEND_CONSTANTS; the four
    # fp32 words sit at indices 7..10 of each per-attachment blend tuple.
    blend = fixed.blend
    blend_extra = fixed.blend_extra
    if (DYNAMIC_BLEND_CONSTANTS in fixed.dynamic and
            plan.blend_constants is not None):
        k = plan.blend_constants
        def reconst(state):
            return None if state is None else state[:7] + tuple(k)
        blend = reconst(blend)
        if blend_extra is not None:
            blend_extra = tuple(reconst(s) for s in blend_extra)
    # vkCmdSetLineStipple drives line stipple and is the only stipple
    # command in the bounded catalog (no SetLineStippleEnableEXT; the
    # static VkPipelineRasterizationLineStateCreateInfo pNext is not
    # admitted).  The hardware ties stip_en to the declared
    # VK_DYNAMIC_STATE_LINE_STIPPLE bit and defaults (factor=1,
    # pattern=0xFFFF) — an all-ones no-op — so stipple=(en,fac,pat)
    # reaches the raster only while the dynamic state is declared;
    # fac 0 behaves as 1 (RTL).
    stipple = None
    if DYNAMIC_LINE_STIPPLE in fixed.dynamic:
        stip_fac, stip_pat = (1, 0xFFFF)
        if plan.stipple is not None:
            stip_fac, stip_pat = plan.stipple
        stipple = (1, stip_fac if stip_fac else 1, stip_pat)
    # vkCmdSetLineWidth overrides the pipeline line width only when the
    # pipeline declared VK_DYNAMIC_STATE_LINE_WIDTH; otherwise the create-info
    # lineWidth applies (the bounded profile fixes it at 1.0).  The raster
    # clamps the effective fp32 bits through f_line_w to [1,64] pixels for
    # wideLines coverage; an unset dynamic value keeps the 1.0f default.
    line_width = 0x3F800000
    if DYNAMIC_LINE_WIDTH in fixed.dynamic and plan.line_width is not None:
        line_width = plan.line_width[0]
    fetch = Fetch(indexed, plan.indices, vertices, direct, indirect,
                  restart)
    viewport = struct.unpack('<6f', struct.pack('<6I', *plan.viewport))
    framebuffer = plan.framebuffer.framebuffer
    op = DrawExec(fetch, snapshot.vertex.code, snapshot.fragment.code,
                  viewport, scissor, attachment.owner, attachment.offset,
                  attachment.pitch, framebuffer.width, framebuffer.height,
                  attachment.fmt, vs_push=vs_push, fs_push=fs_push,
                  vs_bindings=vs_bindings, fs_bindings=fs_bindings,
                  flat=snapshot.flat, nopersp=snapshot.nopersp,
                  front_ccw=1 - front_face,
                  cull=cull, location=location, depth=depth,
                  blend=blend,
                  write_mask=fixed.color_masks[location],
                  logic_op=fixed.logic_op, discard=discard,
                  extra_targets=extra_targets,
                  bounds=bounds, depth_bias=depth_bias,
                  depth_clamp=fixed.depth_clamp, poly_mode=fixed.poly_mode,
                  topology=topology, depth_fmt=depth_fmt,
                  stencil=stencil, blend_extra=blend_extra,
                  stipple=stipple, line_width=line_width)
    for ref, kind in plan.references:
        remember(ref, kind)
    guards.append(plan.validate)
    return op
