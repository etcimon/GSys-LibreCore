// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Raster engine contract (g6lc_apu_rast) — first-pixel increment:
// CLEAR fills an attachment through the shared aperture port; DRAW
// gathers vertex attributes into VS input records, issues
// APU_SH_WORK_VS/FS wave batches on the ShaderCore work port, and
// scan-converts triangles between the two shader stages.
package g6lc_apu_rast_pkg;
  import g6lc_apu_cmdexec_pkg::apu_xfer_img_t;
  typedef enum logic [1:0] { APU_RAST_OP_NONE = 2'd0, APU_RAST_OP_CLEAR = 2'd1, APU_RAST_OP_DRAW = 2'd2 } apu_rast_op_e;
  // VkFormat ids accepted for vertex attributes (v1); missing components read as (0,0,0,1)
  localparam logic [7:0] APU_RAST_VF_R32_SFLOAT = 8'd100, APU_RAST_VF_RG32_SFLOAT = 8'd103,
                         APU_RAST_VF_RGB32_SFLOAT = 8'd106, APU_RAST_VF_RGBA32_SFLOAT = 8'd109,
                         APU_RAST_VF_R8_UNORM = 8'd9, APU_RAST_VF_RG8_UNORM = 8'd16,
                         APU_RAST_VF_RGB8_UNORM = 8'd23, APU_RAST_VF_RGBA8_UNORM = 8'd37,
                         APU_RAST_VF_R8_SNORM = 8'd10, APU_RAST_VF_RG8_SNORM = 8'd17,
                         APU_RAST_VF_RGB8_SNORM = 8'd24, APU_RAST_VF_RGBA8_SNORM = 8'd38,
                         APU_RAST_VF_R8_UINT = 8'd13, APU_RAST_VF_R8_SINT = 8'd14,
                         APU_RAST_VF_RG8_UINT = 8'd20, APU_RAST_VF_RG8_SINT = 8'd21,
                         APU_RAST_VF_RGB8_UINT = 8'd27, APU_RAST_VF_RGB8_SINT = 8'd28,
                         APU_RAST_VF_RGBA8_UINT = 8'd41, APU_RAST_VF_RGBA8_SINT = 8'd42,
                         APU_RAST_VF_R16_UNORM = 8'd70, APU_RAST_VF_RG16_UNORM = 8'd77,
                         APU_RAST_VF_RGB16_UNORM = 8'd84, APU_RAST_VF_RGBA16_UNORM = 8'd91,
                         APU_RAST_VF_R16_SNORM = 8'd71, APU_RAST_VF_RG16_SNORM = 8'd78,
                         APU_RAST_VF_RGB16_SNORM = 8'd85, APU_RAST_VF_RGBA16_SNORM = 8'd92,
                         APU_RAST_VF_R16_UINT = 8'd74, APU_RAST_VF_R16_SINT = 8'd75,
                         APU_RAST_VF_RG16_UINT = 8'd81, APU_RAST_VF_RG16_SINT = 8'd82,
                         APU_RAST_VF_RGB16_UINT = 8'd88, APU_RAST_VF_RGB16_SINT = 8'd89,
                         APU_RAST_VF_RGBA16_UINT = 8'd95, APU_RAST_VF_RGBA16_SINT = 8'd96,
                         APU_RAST_VF_R32_UINT = 8'd98, APU_RAST_VF_R32_SINT = 8'd99,
                         APU_RAST_VF_RG32_UINT = 8'd101, APU_RAST_VF_RG32_SINT = 8'd102,
                         APU_RAST_VF_RGB32_UINT = 8'd104, APU_RAST_VF_RGB32_SINT = 8'd105,
                         APU_RAST_VF_RGBA32_UINT = 8'd107, APU_RAST_VF_RGBA32_SINT = 8'd108,
                         APU_RAST_VF_R16_SFLOAT = 8'd76, APU_RAST_VF_RG16_SFLOAT = 8'd83,
                         APU_RAST_VF_RGB16_SFLOAT = 8'd90, APU_RAST_VF_RGBA16_SFLOAT = 8'd97;
  // VkBlendFactor subset (other factors → UNSUPPORTED) and VkBlendOp
  localparam logic [4:0] APU_RAST_BF_ZERO = 5'd0, APU_RAST_BF_ONE = 5'd1,
                         APU_RAST_BF_SRC_COLOR = 5'd2, APU_RAST_BF_OM_SRC_COLOR = 5'd3,
                         APU_RAST_BF_DST_COLOR = 5'd4, APU_RAST_BF_OM_DST_COLOR = 5'd5,
                         APU_RAST_BF_SRC_ALPHA = 5'd6, APU_RAST_BF_OM_SRC_ALPHA = 5'd7,
                         APU_RAST_BF_DST_ALPHA = 5'd8, APU_RAST_BF_OM_DST_ALPHA = 5'd9,
                         APU_RAST_BF_SRC_ALPHA_SAT = 5'd10,
                         APU_RAST_BF_CONST_COLOR = 5'd11, APU_RAST_BF_OM_CONST_COLOR = 5'd12,
                         APU_RAST_BF_CONST_ALPHA = 5'd13, APU_RAST_BF_OM_CONST_ALPHA = 5'd14,
                         APU_RAST_BF_SRC1_COLOR = 5'd15, APU_RAST_BF_OM_SRC1_COLOR = 5'd16,
                         APU_RAST_BF_SRC1_ALPHA = 5'd17, APU_RAST_BF_OM_SRC1_ALPHA = 5'd18;
  localparam logic [2:0] APU_RAST_BO_ADD = 3'd0, APU_RAST_BO_SUBTRACT = 3'd1,
                         APU_RAST_BO_REVERSE_SUBTRACT = 3'd2, APU_RAST_BO_MIN = 3'd3,
                         APU_RAST_BO_MAX = 3'd4;
  // per-attachment VkPipelineColorBlendAttachmentState, packed as the
  // ObjPay state words w14..w17 (graphics pipe) — {pad, mask, opA,
  // dstA, srcA, opC, dstC, srcC, en}
  typedef struct packed {
    logic        pad;                        // [31]
    logic [3:0]  mask;                       // [30:27] colorWriteMask RGBA
    logic [2:0]  op_a;                       // [26:24] alphaBlendOp
    logic [4:0]  dst_a;                      // [23:19] dstAlphaBlendFactor
    logic [4:0]  src_a;                      // [18:14] srcAlphaBlendFactor
    logic [2:0]  op_c;                       // [13:11] colorBlendOp
    logic [4:0]  dst_c;                      // [10:6] dstColorBlendFactor
    logic [4:0]  src_c;                      // [5:1]  srcColorBlendFactor
    logic        en;                         // [0]    blendEnable
  } apu_rast_blend_t;
  typedef struct packed { logic [3:0] loc; logic [3:0] binding; logic [7:0] fmt; logic [11:0] offset; logic valid; } apu_rast_attr_t;
  typedef struct packed { logic [31:0] x, y, w, h, minz, maxz; } apu_rast_vp_t;   // f32 bit patterns (VkViewport)
  typedef struct packed {
    apu_rast_op_e      op;
    logic [2:0]        vs_slot, fs_slot;
    logic [7:0]        fs_in_mask;           // FS Input locations to interpolate (entry.in_mask of the FS module)
    logic              fs_late;              // FS writes FragDepth or may kill/demote -> late-Z in the ROP
    logic              fs_fdepth;            // FS declares FragDepth out -> slot8 word0 is the depth source
    logic              fs_ordered;           // pinned FS requires ordered, complete pixel quads
    logic              fs_skip_coord;        // Pinned FS does not declare FragCoord; zero keeps slot 0.
    logic              no_fs;                // VS-only pipeline: no fragment stage (depth-only draw)
    logic              vs_sidefx;            // TP5: VS module may side-effect globally -> vertex reuse unsafe
    logic              vs_ptsz;              // lgpt: VS writes gl_PointSize -> VS-out record slot 9 is fresh
    logic              fs_pcoord;            // lgpt PointCoord: FS declares builtin -> emit {s,t} vec2 at FS-in record +168
    logic [7:0]        topology;             // VkPrimitiveTopology: 0..10 (POINT/LINE/TRI/ADJACENCY/PATCH)
    logic [1:0]        poly_mode;            // VkPolygonMode: 0 fill, 1 line, 2 point
    logic              rast_discard;         // rasterizerDiscardEnable
    logic              restart;              // indexed primitiveRestartEnable
    logic [1:0]        conserv_mode;         // VK_EXT_conservative_rasterization: 0=off, 1=over, 2=under
    logic              provoking_last;       // VK_EXT_provoking_vertex LAST_VERTEX_EXT
    logic [1:0]        cull;                 // VkCullModeFlags bit0 FRONT bit1 BACK
    logic              front_ccw;            // VK_FRONT_FACE_COUNTER_CLOCKWISE
    apu_rast_attr_t [15:0] attr;             // Vulkan 1.4: up to 16 vertex input attributes
    logic [15:0][31:0] vb_base;              // aperture byte base (mem base + bind off + cmd offset)
    logic [15:0][31:0] vb_size;              // bytes readable from vb_base (robust: OOB attribute reads as 0)
    logic [15:0][15:0] vb_stride;
    logic [15:0]       vb_rate;              // per-binding inputRate: bit b = INSTANCE (index by inst, not vertex)
    logic [15:0]       vb_div_en;            // Vulkan 1.4 vertexAttributeInstanceRateDivisor enable per binding
    logic [15:0][31:0] vb_div;               // per-binding instance divisor (0 = zero divisor)
    logic [31:0]       ib_base, ib_size;
    logic [1:0]        ib_type;              // 0 none (vkCmdDraw), 1 UINT16, 2 UINT32, 3 UINT8 (Vulkan 1.4)
    apu_rast_vp_t      vp;                   // dynamic viewport (f32)
    logic [15:0]       sc_x, sc_y, sc_w, sc_h;
    apu_xfer_img_t [7:0] ca;                 // color attachments (FS out loc l -> ca[l]); CLEAR uses ca[0]
    logic [7:0]        ca_valid;
    logic [7:0]        cwe_disable;          // VK_EXT_color_write_enable: bit a=1 disables writes to att a (0=enabled)
    apu_xfer_img_t     da;                   // depth attachment (D32_SFLOAT / D16_UNORM / D24_UNORM_S8_UINT)
    logic              da_valid;
    apu_rast_blend_t [7:0] blend;            // per-attachment blend state
    logic [3:0][31:0]  blend_const;          // f32 blendConstants (dynamic or pipeline-static)
    logic              depth_test, depth_write;
    logic [2:0]        depth_op;             // VkCompareOp 0..7
    logic              depth_clamp;          // clamp window z to the viewport, skip near/far clip
    logic              stencil_en;
    logic [2:0]        stencil_cmp;          // front VkCompareOp
    logic [2:0]        stencil_fail, stencil_pass, stencil_dfail;
    logic [7:0]        stencil_ref, stencil_cmp_mask, stencil_wr_mask;
    logic [2:0]        stencil_cmp_b;
    logic [2:0]        stencil_fail_b, stencil_pass_b, stencil_dfail_b;
    logic [7:0]        stencil_ref_b, stencil_cmp_mask_b, stencil_wr_mask_b;
    logic              depth_bias_en;
    logic              depth_bounds_en;      // depthBoundsTestEnable
    logic [31:0]       depth_bounds_min, depth_bounds_max;
    logic              logic_op_en;
    logic [3:0]        logic_op;             // VkLogicOp 0..15
    logic [31:0]       depth_bias_const;     // f32 constantFactor
    logic [31:0]       depth_bias_clamp;     // f32; 0 disables the clamp
    logic [31:0]       depth_bias_slope;     // f32 slopeFactor (stored)
    logic              stip_en;              // Vulkan 1.4 stippledBresenhamLines enable
    logic [7:0]        stip_fac;             // lineStippleFactor (1..256; 0 treated as 1)
    logic [15:0]       stip_pat;             // lineStipplePattern (16-bit mask)
    logic [15:0]       view_idx;             // Vulkan 1.1+ multiview gl_ViewIndex
    logic [15:0]       draw_idx;             // Vulkan 1.1+ shaderDrawParameters gl_DrawID
    // Vulkan 1.4 extended rasterization & pipeline state:
    // (a) depthClampZeroOne / EXT_depth_clip_control / EXT_depth_clamp_control
    logic              depth_clamp_zero_one; // clamp window z to [0,1] regardless of viewport minz/maxz
    logic              depth_clip_neg_one;   // GLES / EXT_depth_clip_control: clip z in [-w,w] instead of [0,w]
    logic              depth_clamp_range_en; // EXT_depth_clamp_control user clamp range
    logic [31:0]       depth_clamp_min;      // f32 user clamp min
    logic [31:0]       depth_clamp_max;      // f32 user clamp max
    // (b) KHR_fragment_shader_barycentric
    logic [7:0]        fs_per_vtx_mask;      // FS Input locations decorated PerVertexKHR (uninterpolated v0/v1/v2)
    // w25[31] = FS declares BaryCoordKHR or BaryCoordNoPerspKHR → the
    // rasterizer emits the 24 B payload at FS-in record +144.  Only one
    // spare w25 bit exists, so bit0 carries "any bary builtin" and the
    // rasterizer writes BOTH payload halves unconditionally (an
    // undeclared builtin is simply never read by the shader).
    logic [1:0]        fs_bary_mask;         // bit0 = any BaryCoord*KHR declared
    // (c) shaderOutputLayer / shaderOutputViewportIndex / multiViewport
    logic              vs_writes_layer;      // VS/TES/GS outputs BuiltIn Layer (9)
    logic              vs_writes_vp_idx;     // VS/TES/GS outputs BuiltIn ViewportIndex (10)
    logic [3:0]        vp_cnt;               // active viewport/scissor count - 1 (0..15)
    apu_rast_vp_t [15:0] vp_arr;             // multi-viewport table (vp_arr[0] aliases vp)
    logic [15:0][15:0] sc_x_arr, sc_y_arr, sc_w_arr, sc_h_arr;
    // (d) wideLines + MSAA (1x / 2x / 4x) + sampleRateShading
    logic [31:0]       line_width;           // f32 lineWidth (1.0..64.0)
    logic [2:0]        msaa_samples;         // 1, 2, or 4 samples per pixel
    logic              sample_shading_en;    // sampleShadingEnable
    logic [31:0]       min_sample_shading;   // f32 minSampleShading
    logic [31:0]       sample_mask;          // pSampleMask[0]
    logic              alpha_to_cov;         // alphaToCoverageEnable
    logic              alpha_to_one;         // alphaToOneEnable
    // (e) geometryShader + tessellationShader pipeline stages
    logic              tcs_en, tes_en, gs_en;
    logic [2:0]        tcs_slot, tes_slot, gs_slot;
    logic [5:0]        patch_ctrl_pts;       // VkPipelineTessellationStateCreateInfo.patchControlPoints (1..32)
    logic [1:0]        tess_domain;          // 0=triangles, 1=quads, 2=isolines
    logic [1:0]        tess_spacing;         // 0=equal, 1=fractional_even, 2=fractional_odd
    logic              tess_ccw;             // 1=CCW, 0=CW
    logic              tess_point_mode;      // PointMode execution mode
    logic [2:0]        gs_in_prim;           // 0=points, 1=lines, 2=lines_adj, 3=triangles, 4=tri_adj
    logic [1:0]        gs_out_prim;          // 0=points, 1=line_strip, 2=triangle_strip
    logic [8:0]        gs_max_verts;         // OutputVertices (1..256)
    logic [5:0]        gs_invocations;       // Invocations (1..32)
    logic [31:0]       vertex_count, instance_count, first_vertex, first_instance;  // Draw; DrawIndexed: index_count in vertex_count
    logic [31:0]       first_index; logic signed [31:0] vertex_offset;
    logic [3:0][31:0]  clear_color;          // CLEAR: VkClearColorValue float32[4]; depth clear uses [0], D24S8 stencil byte uses [1][7:0]
  } apu_rast_draw_t;
  localparam int unsigned APU_RAST_VS_BATCH = 63;   // vertices per VS batch (multiple of 3; a strip/fan longer than this → UNSUPPORTED in v1)
  localparam int unsigned APU_RAST_FS_BATCH = 64;   // fragments per FS wave batch
  // scratch rings carved once from the private arena (vgpages ALLOC_PRIV), in this order, each 64 B aligned:
  //   vs_in  VS_BATCH*ATTR_STRIDE, vs_out VS_BATCH*VARY_STRIDE, fs_in FS_BATCH*VARY_STRIDE, fs_out FS_BATCH*ATTR_STRIDE,
  //   fs_bary FS_BATCH*32 (BaryCoordKHR/NoPerspKHR), fs_pervtx FS_BATCH*8*48 (PerVertexKHR), tess/gs rings
  localparam int unsigned APU_RAST_SCRATCH_BYTES = g6lc_apu_mp_pkg::APU_MP_RAST_SCRATCH_BYTES;

  // Wave-10B: shared post-setup triangle descriptor broadcast Pipe0->peers.
  // Pipe 0 runs primitive assembly + clip + edge/area setup + the 1/area
  // divide ONCE per output triangle, then pushes this snapshot of every
  // register that S_PR_VF/S_SCAN read, so each peer rasterizes only the
  // 16x16 tiles it owns (Wave-9 {y[4],x[4]} partition self-filters pixels).
  // conserv_bias_q is NOT carried: it is a pure function of edx/edy and the
  // shared dr_q.conserv_mode, so peers recompute it combinationally on pop.
  // eob==1 marks the end-of-batch token (geometry fields are don't-care).
  typedef struct packed {
    logic        eob;
    logic        front, vsw, clip;
    logic [3:0]  cfan, cpn;
    logic [5:0]  p, base;
    logic [15:0] prim_layer;
    logic [3:0]  prim_vp;
    logic [15:0] bx0, bx1, by0, by1;
    logic [5:0]  shf;
    logic [2:0]  tl;
    logic [31:0] rcpa, clp;
    logic signed [63:0] area;
    logic signed [31:0] vxi0, vxi1, vxi2;
    logic signed [31:0] vyi0, vyi1, vyi2;
    logic [31:0] vz0, vz1, vz2;
    logic [31:0] vrw0, vrw1, vrw2;
    logic signed [31:0] ex0, ex1, ex2;
    logic signed [31:0] ey0, ey1, ey2;
    logic signed [31:0] edx0, edx1, edx2;
    logic signed [31:0] edy0, edy1, edy2;
  } apu_fe_prim_t;
endpackage
