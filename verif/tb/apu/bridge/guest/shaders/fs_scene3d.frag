// SPDX-License-Identifier: MIT
// fs_scene3d — G2 guest proof fragment stage: hemisphere ambient +
// Lambertian sun + Blinn-Phong specular, a procedural checkerboard on
// the ground plane (vUv.x >= 0), and a distance atmospheric horizon
// fog.  Only floor()/basic arithmetic are used for the checker parity
// so the shader stays inside the APU's conservative SPIR-V subset.
#version 450

layout(location = 0) in vec3 vWorldPos;
layout(location = 1) in vec3 vNormal;
layout(location = 2) in vec3 vColor;
layout(location = 3) in vec2 vUv;

layout(location = 0) out vec4 outColor;

void main()
{
    vec3 N = normalize(vNormal);
    vec3 L = normalize(vec3(0.55, 0.80, 0.45));      // warm directional sun
    vec3 camPos = vec3(0.6, 2.7, 8.5);   // matches vkscene3d eye()
    vec3 V = normalize(camPos - vWorldPos);

    // Hemisphere ambient: sky-ish up, ground-ish down.
    vec3 amb = mix(vec3(0.18, 0.20, 0.24),
                   vec3(0.38, 0.48, 0.62),
                   N.y * 0.5 + 0.5);

    float ndl = max(dot(N, L), 0.0);

    // Blinn-Phong specular (sun glint).
    vec3 H = normalize(L + V);
    float spec = pow(max(dot(N, H), 0.0), 32.0);

    // Base albedo: vColor for objects; checkerboard tiles on the ground.
    vec3 base = vColor;
    if (vUv.x >= 0.0) {
        float cx = floor(vUv.x);
        float cz = floor(vUv.y);
        float s  = cx + cz;                    // non-negative integer
        float chk = s - 2.0 * floor(s * 0.5);  // s mod 2 in {0,1}
        vec3 tileA = vec3(0.86, 0.87, 0.89);
        vec3 tileB = vec3(0.24, 0.28, 0.34);
        base = mix(tileA, tileB, chk);
    }

    vec3 sunCol = vec3(1.0, 0.95, 0.85);
    vec3 col = amb * base + ndl * base * sunCol;
    col += spec * vec3(1.0, 0.90, 0.70) * 0.35;

    // Distance atmospheric horizon fog toward sky blue.  The courtyard
    // is ~3x deeper than the original hero cluster, so the fog ramp is
    // stretched and capped lower to keep the far monoliths readable.
    float dist = length(vWorldPos - camPos);
    float fog  = clamp((dist - 7.0) / 16.0, 0.0, 0.5);
    vec3 sky   = vec3(0.45, 0.68, 0.92);
    col = mix(col, sky, fog);

    outColor = vec4(clamp(col, 0.0, 1.0), 1.0);
}
