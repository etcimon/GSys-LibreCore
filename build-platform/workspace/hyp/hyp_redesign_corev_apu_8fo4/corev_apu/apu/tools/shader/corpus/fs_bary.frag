#version 460
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
#extension GL_EXT_fragment_shader_barycentric : require
// fragmentShaderBarycentric: both payloads passthrough to two output
// locations so the vector proves the +144/+156 FS-in record delivery
// bit-exactly (persp = pv_i*rs, nopersp = linear lambda_i).
layout(location = 0) out vec4 op;
layout(location = 1) out vec4 on_;
void main() {
    op  = vec4(gl_BaryCoordEXT, 1.0);
    on_ = vec4(gl_BaryCoordNoPerspEXT, 1.0);
}
