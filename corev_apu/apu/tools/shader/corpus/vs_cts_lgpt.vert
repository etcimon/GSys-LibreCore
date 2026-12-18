#version 310 es
// SPDX-License-Identifier: MIT
// largePoints (Vulkan 1.4): same RG8_UNORM position -> point shape as
// vs_cts_pbvb but gl_PointSize = 4 drives an s x s fragment square per
// point through the raster's point-size coverage path.
layout(location = 0) in highp vec2 a_position;
void main (void) {
	gl_PointSize = 4.0;
	gl_Position = vec4(1.998 * a_position - vec2(0.999), 0.0, 1.0);
}
