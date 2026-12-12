#version 460
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
#extension GL_EXT_demote_to_helper_invocation : require
#ifdef PIXEL_INTERLOCK
#extension GL_ARB_fragment_shader_interlock : require
layout(pixel_interlock_ordered) in;
#endif
layout(set = 0, binding = 0) coherent buffer Result { uint words[]; };
layout(location = 0) in vec4 vcol;
layout(location = 0) out vec4 color;
void main() {
    uint i = uint(vcol.x * 32.0);
    uint p = uint(gl_FragCoord.x) + 2u * uint(gl_FragCoord.y);
    float dx = dFdxFine(vcol.x);
#ifdef PIXEL_INTERLOCK
    beginInvocationInterlockARB();
#else
    if ((i & 7u) == 2u) discard;
#endif
    uint old = words[p];
#ifndef PIXEL_INTERLOCK
    if ((i & 7u) == 5u) demote;
#endif
    words[4u + i] = old;
    words[p] = old * 33u + i + 1u;
#ifdef PIXEL_INTERLOCK
    endInvocationInterlockARB();
#endif
    color = vec4(dx, vcol.xyz);
}
