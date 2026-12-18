#version 450
// largePoints (Vulkan 1.4): vs_pos3 plus gl_PointSize so a
// POLYGON_MODE_POINT draw rasterizes each triangle vertex as an
// s x s fragment square (dr_q.vs_ptsz set by the shmod PointSize-write
// detector; per-vertex size read from VS-out record slot 9).
layout(location=0) in vec3 pos;
layout(location=1) in vec4 col;
layout(location=0) out vec4 vcol;
void main() {
  gl_Position = vec4(pos, 1.0);
  gl_PointSize = 4.0;
  vcol = col;
}
