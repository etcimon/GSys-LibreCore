#version 450
#extension GL_EXT_shader_explicit_arithmetic_types_float16 : enable
#extension GL_EXT_shader_explicit_arithmetic_types : enable
layout(location=0) in float16_t a;
layout(location=1) in int16_t b;
layout(location=2) in uint16_t c;
layout(location=0) out float16_t o;
layout(location=1) out vec4 dbg;
void main() {
  gl_Position = vec4(0.0, 0.0, 0.0, 1.0);
  o = a;
  dbg = vec4(float(int(b)), float(uint(c)), 0.0, 1.0);
}
