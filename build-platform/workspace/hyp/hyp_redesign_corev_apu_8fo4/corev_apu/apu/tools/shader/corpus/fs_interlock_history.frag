#version 460
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
#extension GL_ARB_fragment_shader_interlock : require
layout(pixel_interlock_ordered) in;
layout(set = 0, binding = 0) coherent buffer History { uint words[]; };
layout(location = 0) in vec4 vcol;
layout(location = 0) out vec4 color;
void main() {
    uint token = uint(vcol.x * 32.0);
    beginInvocationInterlockARB();
    uint previous = words[0];
    words[token] = previous;
    words[0] = previous * 33u + token;
    endInvocationInterlockARB();
    color = vec4(vcol.x, 1.0, 0.0, 1.0);
}
