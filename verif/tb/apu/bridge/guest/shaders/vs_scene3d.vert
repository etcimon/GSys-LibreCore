// SPDX-License-Identifier: MIT
// vs_scene3d — G2 guest proof vertex stage: a lit 3D environment.
// Push constants carry { mat4 mvp; mat4 model; } (128 B, the Vulkan
// maxPushConstantsSize minimum).  inPos/inNormal/inColor/inUv feed the
// fragment stage's world-space lighting; uv.x < 0 marks non-ground
// primitives so the FS can keep them un-textured.
#version 450

layout(push_constant) uniform PC {
    mat4 mvp;
    mat4 model;
} pc;

layout(location = 0) in vec3 inPos;
layout(location = 1) in vec3 inNormal;
layout(location = 2) in vec3 inColor;
layout(location = 3) in vec2 inUv;

layout(location = 0) out vec3 vWorldPos;
layout(location = 1) out vec3 vNormal;
layout(location = 2) out vec3 vColor;
layout(location = 3) out vec2 vUv;

void main()
{
    gl_Position = pc.mvp * vec4(inPos, 1.0);
    vWorldPos   = (pc.model * vec4(inPos, 1.0)).xyz;
    // model is rigid (rotation+translation, unit scale): w=0 drops the
    // translation, leaving the pure rotation applied to the normal.
    vNormal     = (pc.model * vec4(inNormal, 0.0)).xyz;
    vColor      = inColor;
    vUv         = inUv;
}
