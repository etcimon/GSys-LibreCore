#version 460
// SPDX-License-Identifier: MIT
// largePoints PointCoord: gl_PointCoord {s,t} -> o_color.rgb = (s,t,0),
// a=1.  The rasterizer fills FS-in record +168 with
// coord = 0.5 + (fragCenter - pointCenter)/pointSize per axis, so the
// covered-pixel colour is a per-fragment function of the point square —
// bit-exact oracle model in vn_golden gfx_pcoord_pixels.
layout(location = 0) out vec4 o_color;
void main() {
    o_color = vec4(gl_PointCoord, 0.0, 1.0);
}
