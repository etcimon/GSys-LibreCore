#version 460
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
#extension GL_EXT_demote_to_helper_invocation : require
#extension GL_KHR_shader_subgroup_quad : require
layout(set = 0, binding = 0) buffer Result { uint words[]; };
layout(location = 0) out vec4 color;
void main() {
    uint i = uint(gl_FragCoord.x);
    atomicAdd(words[0], 1u);
    words[2u + i] = i + 1u;
    if ((i & 3u) == 1u) demote;
    uint helper = helperInvocationEXT() ? 1u : 0u;
    uint peer = subgroupQuadSwapHorizontal(helper);
    atomicAdd(words[1], 1u);
    words[42u + i] = 2u + peer;
    color = vec4(float(helper), float(peer), gl_FragCoord.x, 1.0);
}
