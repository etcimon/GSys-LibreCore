// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// ShaderCore types (hand-written; §7a of
// architecture/uncore/apu-vulkan-engine.md).  The bit layouts below
// are the contract between the commit scanner and
// corev_apu/apu/tools/shader/spirv_scan.py — both must agree.
package g6lc_apu_sh_pkg;

  // ---- commit fault codes (APU_SH_FAULT_*) --------------------------
  localparam logic [7:0] APU_SH_FAULT_NONE      = 8'd0;
  localparam logic [7:0] APU_SH_FAULT_MAGIC     = 8'd1;
  localparam logic [7:0] APU_SH_FAULT_VERSION   = 8'd2;
  localparam logic [7:0] APU_SH_FAULT_CAP       = 8'd3;
  localparam logic [7:0] APU_SH_FAULT_MEMMODEL  = 8'd4;
  localparam logic [7:0] APU_SH_FAULT_ENTRY     = 8'd5;
  localparam logic [7:0] APU_SH_FAULT_EXECMODE  = 8'd6;
  localparam logic [7:0] APU_SH_FAULT_LOCALSIZE = 8'd7;
  localparam logic [7:0] APU_SH_FAULT_OPCODE    = 8'd8;
  localparam logic [7:0] APU_SH_FAULT_TYPE      = 8'd9;
  localparam logic [7:0] APU_SH_FAULT_DECOR     = 8'd10;
  localparam logic [7:0] APU_SH_FAULT_CONST     = 8'd11;
  localparam logic [7:0] APU_SH_FAULT_VAR       = 8'd12;
  localparam logic [7:0] APU_SH_FAULT_STORAGE   = 8'd13;
  localparam logic [7:0] APU_SH_FAULT_BOUND     = 8'd14;
  localparam logic [7:0] APU_SH_FAULT_REGS      = 8'd15;
  localparam logic [7:0] APU_SH_FAULT_TWO_ENTRY = 8'd16;
  localparam logic [7:0] APU_SH_FAULT_WORDS     = 8'd17;
  localparam logic [7:0] APU_SH_FAULT_FWDREF    = 8'd18;
  localparam logic [7:0] APU_SH_FAULT_SPEC      = 8'd19;
  localparam logic [7:0] APU_SH_FAULT_BRANCH    = 8'd20;
  // G3a-i: function table overflow, param count overflow, call to an
  // undefined function id, or param rows beyond the register file
  localparam logic [7:0] APU_SH_FAULT_FUNC      = 8'd21;

  // ---- work/dispatch completion codes ------------------------------
  localparam logic [7:0] APU_SH_DONE_OK          = 8'd0;
  localparam logic [7:0] APU_SH_DONE_FAULT       = 8'd1;
  localparam logic [7:0] APU_SH_DONE_UNSUPPORTED = 8'd2;
  localparam logic [7:0] APU_SH_DONE_BUDGET      = 8'd3;

  // ---- type kinds (type table w0[3:0]) ------------------------------
  localparam logic [3:0] APU_SH_TK_NONE   = 4'd0;
  localparam logic [3:0] APU_SH_TK_VOID   = 4'd1;
  localparam logic [3:0] APU_SH_TK_BOOL   = 4'd2;
  localparam logic [3:0] APU_SH_TK_INT    = 4'd3;
  localparam logic [3:0] APU_SH_TK_FLOAT  = 4'd4;
  localparam logic [3:0] APU_SH_TK_VEC    = 4'd5;
  localparam logic [3:0] APU_SH_TK_MAT    = 4'd6;
  localparam logic [3:0] APU_SH_TK_ARRAY  = 4'd7;
  localparam logic [3:0] APU_SH_TK_RARRAY = 4'd8;
  localparam logic [3:0] APU_SH_TK_STRUCT = 4'd9;
  localparam logic [3:0] APU_SH_TK_PTR    = 4'd10;
  localparam logic [3:0] APU_SH_TK_FUNC   = 4'd11;
  // §12.3 C/5b: image-family types — IMG cols[1:0] = sampled (1
  // sampled / 2 storage), comps[0] = arrayed, sign = depth
  localparam logic [3:0] APU_SH_TK_IMG    = 4'd12;
  localparam logic [3:0] APU_SH_TK_SAMP   = 4'd13;
  localparam logic [3:0] APU_SH_TK_SIMG   = 4'd14;

  // element class carried in type-row bits [31:30] (the two spare bits
  // above bit29's gl_PerVertex flag): the leaf scalar's numeric class so
  // the LSU can pick the 16/8-bit record conversion without a second
  // type-table read.  VEC/MAT propagate their element's class.
  localparam logic [1:0] APU_SH_EC_NONE  = 2'd0;
  localparam logic [1:0] APU_SH_EC_INT   = 2'd1;
  localparam logic [1:0] APU_SH_EC_FLOAT = 2'd2;

  // ---- storage classes ----------------------------------------------
  localparam logic [3:0] APU_SH_SC_UNIFORMCONST = 4'd0;
  localparam logic [3:0] APU_SH_SC_INPUT        = 4'd1;
  localparam logic [3:0] APU_SH_SC_UNIFORM      = 4'd2;
  localparam logic [3:0] APU_SH_SC_OUTPUT       = 4'd3;
  localparam logic [3:0] APU_SH_SC_WORKGROUP    = 4'd4;
  localparam logic [3:0] APU_SH_SC_PRIVATE      = 4'd6;
  localparam logic [3:0] APU_SH_SC_FUNCTION     = 4'd7;
  localparam logic [3:0] APU_SH_SC_PUSHCONST    = 4'd9;
  localparam logic [3:0] APU_SH_SC_IMAGE        = 4'd11;
  localparam logic [3:0] APU_SH_SC_SBUF         = 4'd12;

  // ---- builtins (decor table builtin field) --------------------------
  localparam logic [6:0] APU_SH_BI_NUMWG   = 7'd24;
  localparam logic [6:0] APU_SH_BI_WGSIZE  = 7'd25;
  localparam logic [6:0] APU_SH_BI_WGID    = 7'd26;
  localparam logic [6:0] APU_SH_BI_LID     = 7'd27;
  localparam logic [6:0] APU_SH_BI_GID     = 7'd28;
  localparam logic [6:0] APU_SH_BI_LINDEX  = 7'd29;
  localparam logic [7:0] APU_SH_BI_NONE    = 8'hFF;

  // ---- graphics stages (first-pixel + Vulkan 1.4 tess/geom stages) ----
  localparam logic [3:0] APU_SH_EM_VERTEX    = 4'd0;   // OpEntryPoint execution model
  localparam logic [3:0] APU_SH_EM_TESS_CTRL = 4'd1;   // TessellationControl
  localparam logic [3:0] APU_SH_EM_TESS_EVAL = 4'd2;   // TessellationEvaluation
  localparam logic [3:0] APU_SH_EM_GEOMETRY  = 4'd3;   // Geometry
  localparam logic [3:0] APU_SH_EM_FRAGMENT  = 4'd4;
  localparam logic [3:0] APU_SH_EM_GLCOMPUTE = 4'd5;
  localparam logic [6:0] APU_SH_BI_POSITION      = 7'd0;   // VS Output, record slot 0
  localparam logic [6:0] APU_SH_BI_POINTSIZE     = 7'd1;   // accepted, stores dropped
  localparam logic [6:0] APU_SH_BI_CLIPDIST      = 7'd3;   // dropped region
  localparam logic [6:0] APU_SH_BI_CULLDIST      = 7'd4;   // dropped region
  localparam logic [6:0] APU_SH_BI_PRIMITIVEID   = 7'd7;   // GS/TCS/TES/FS PrimitiveId
  localparam logic [6:0] APU_SH_BI_INVOCATIONID  = 7'd8;   // TCS/GS InvocationId
  localparam logic [6:0] APU_SH_BI_LAYER         = 7'd9;   // VS/TES/GS out + FS in Layer
  localparam logic [6:0] APU_SH_BI_VIEWPORTINDEX = 7'd10;  // VS/TES/GS out + FS in ViewportIndex
  localparam logic [6:0] APU_SH_BI_TESSLEVELOUTER= 7'd11;  // TCS out / TES in TessLevelOuter[4]
  localparam logic [6:0] APU_SH_BI_TESSLEVELINNER= 7'd12;  // TCS out / TES in TessLevelInner[2]
  localparam logic [6:0] APU_SH_BI_TESSCOORD     = 7'd13;  // TES in vec3 TessCoord
  localparam logic [6:0] APU_SH_BI_PATCHVERTICES = 7'd14;  // TCS/TES in PatchVertices
  localparam logic [6:0] APU_SH_BI_FRAGCOORD     = 7'd15;  // FS Input, record slot 0 = {x+.5, y+.5, z, 1/w}
  localparam logic [6:0] APU_SH_BI_POINTCOORD   = 7'd16;  // FS Input, record slot @APU_SH_FSIN_POINTCOORD = {s,t} f32
  localparam logic [6:0] APU_SH_BI_FRONTFACING   = 7'd17;  // FS Input builtin value
  localparam logic [6:0] APU_SH_BI_SAMPLEID      = 7'd18;  // FS MSAA SampleId
  localparam logic [6:0] APU_SH_BI_SAMPLEPOS     = 7'd19;  // FS MSAA vec2 SamplePosition
  localparam logic [6:0] APU_SH_BI_SAMPLEMASK    = 7'd20;  // FS MSAA SampleMask
  localparam logic [6:0] APU_SH_BI_HELPER        = 7'd23;  // FS Input builtin = hlp|dead per lane
  localparam logic [6:0] APU_SH_BI_VERTEXINDEX   = 7'd42;  // VS Input builtin = VS-in record slot 8 word 0
  localparam logic [6:0] APU_SH_BI_INSTANCEINDEX = 7'd43;  // VS Input builtin = VS-in record slot 8 word 1
  localparam logic [6:0] APU_SH_BI_FRAGDEPTH     = 7'd22;  // FS Output builtin -> FS-out record slot 8 word 0
  // Vulkan 1.1-1.4 subgroup, draw-parameter, multiview, and barycentric builtins
  // (high SPIR-V ids 4416..5287 map to compact 7-bit codes 64..74)
  localparam logic [6:0] APU_SH_BI_SUBGROUPSIZE  = 7'd36;
  localparam logic [6:0] APU_SH_BI_NUMSUBGROUPS  = 7'd38;
  localparam logic [6:0] APU_SH_BI_SUBGROUPID    = 7'd40;
  localparam logic [6:0] APU_SH_BI_SUBGROUPLID   = 7'd41;
  localparam logic [6:0] APU_SH_BI_SGEQMASK      = 7'd64;  // SPIR-V 4416
  localparam logic [6:0] APU_SH_BI_SGGEMASK      = 7'd65;  // SPIR-V 4417
  localparam logic [6:0] APU_SH_BI_SGGTMASK      = 7'd66;  // SPIR-V 4418
  localparam logic [6:0] APU_SH_BI_SGLEMASK      = 7'd67;  // SPIR-V 4419
  localparam logic [6:0] APU_SH_BI_SGLTMASK      = 7'd68;  // SPIR-V 4420
  localparam logic [6:0] APU_SH_BI_BASEVERTEX    = 7'd69;  // SPIR-V 4424
  localparam logic [6:0] APU_SH_BI_BASEINSTANCE  = 7'd70;  // SPIR-V 4425
  localparam logic [6:0] APU_SH_BI_DRAWINDEX     = 7'd71;  // SPIR-V 4426
  localparam logic [6:0] APU_SH_BI_VIEWINDEX     = 7'd72;  // SPIR-V 4440
  localparam logic [6:0] APU_SH_BI_BARYCOORD     = 7'd73;  // SPIR-V 5286 BaryCoordKHR
  localparam logic [6:0] APU_SH_BI_BARYCOORDNP   = 7'd74;  // SPIR-V 5287 BaryCoordNoPerspKHR
  localparam logic [6:0] APU_SH_BI_PRIMSHADRATE  = 7'd75;  // SPIR-V 4432 PrimitiveShadingRateKHR
  localparam logic [6:0] APU_SH_BI_SHADRATE      = 7'd76;  // SPIR-V 4444 ShadingRateKHR
  // G3a-i FS-out record slot 8 (record byte offset 16*FSOUT_BI=128):
  //   word0 = FragDepth (f32; shader-stored via the builtin path)
  //   word1 = flags: bit0 discarded (OpKill/Terminate/demote)
  //   word2 = SampleMask — 0xFFFFFFFF (single-sample default)
  //   word3 = 0
  localparam int unsigned APU_SH_FSOUT_BI      = 8;
  localparam logic [31:0] APU_SH_FSO_DISCARD   = 32'h0000_0001;
  // varying/attribute records, 16 B per location, fixed stride:
  //   VS-in  record (per vertex):   attribute Location l at 16*l            stride APU_SH_ATTR_STRIDE = 16*APU_SH_VARY_LOCS
  //   VS-out record (per vertex):   Position at 0, Location l at 16*(1+l),
  //                                 PointSize f32 at APU_SH_VARY_PTSZ (slot 9)
  //                                 stride APU_SH_VARY_STRIDE = 16*(2+APU_SH_VARY_LOCS)
  //   FS-in  record (per fragment): FragCoord at 0, Location l at 16*(1+l),
  //                                 BaryCoordKHR payload {p0,p1,p2} at +144,
  //                                 BaryCoordNoPerspKHR {l0,l1,l2} at +156,
  //                                 PointCoord vec2 {s,t} f32 at +168
  //                                 stride APU_SH_FSIN_STRIDE = 176
  //   FS-out record (per fragment): color Location l at 16*l               stride APU_SH_ATTR_STRIDE
  localparam int unsigned APU_SH_VARY_LOCS   = 8;
  // VS-in records carry a ninth slot (8) with {VertexIndex,
  // InstanceIndex, 0, 0} — the shader builtins read it; FS-out records
  // share the stride (loc l at 16*l).
  localparam int unsigned APU_SH_ATTR_STRIDE = 16 * (1 + APU_SH_VARY_LOCS);  // 144
  // largePoints: the VS-out record grows a tenth slot (9) holding the
  // gl_PointSize builtin at byte APU_SH_VARY_PTSZ.  The slot is written
  // only when the VS declares PointSize; it rides the whole-record
  // scatter/vertex-cache/S-H clipper copies like every other slot, so it
  // reaches the rasterizer's point emit without a sideband.  FS-in keeps
  // its own stride (no PointSize reaches fragment input).
  localparam int unsigned APU_SH_VARY_PTSZ   = 144;  // PointSize slot byte offset
  localparam int unsigned APU_SH_VARY_STRIDE = 16 * (2 + APU_SH_VARY_LOCS);  // 160
  // fragmentShaderBarycentric: the FS-in record grows a 24 B payload —
  // {BaryCoordKHR.x/y/z, BaryCoordNoPerspKHR.x/y/z} f32 at byte offsets
  // 144..167 (perspective-corrected pv_i*rs first, linear lambda_i
  // second).  Written by the rasterizer only when the bound FS module
  // declares either builtin (entry.fs_bary); the space is reserved
  // unconditionally so the stride stays a compile-time constant.
  // largePoints PointCoord: the record then grows an 8 B vec2 payload —
  // {s,t} f32 at byte offset 168, the fragment's position inside the
  // point square (0.5 + (fragCenter-pointCenter)/pointSize per axis).
  // Written by the rasterizer only when the bound FS module declares
  // PointCoord (entry.fs_pcoord); reserved unconditionally like bary.
  localparam int unsigned APU_SH_FSIN_STRIDE  = 176;  // 168 + 8
  localparam int unsigned APU_SH_FSIN_BARY    = 144;  // BaryCoordKHR vec3
  localparam int unsigned APU_SH_FSIN_BARYNP  = 156;  // BaryCoordNoPerspKHR vec3
  localparam int unsigned APU_SH_FSIN_POINTCOORD = 168; // PointCoord vec2 {s,t}
  // Counts are 32-bit Vulkan operands but the execution grid is 16-bit.
  // Check before striping: no core may start a slice of an invalid grid.
  function automatic logic apu_sh_grid_valid(input logic [255:0] imm, input logic has_base);
    logic [2:0] valid;
    for (int i = 0; i < 3; i++) begin
      logic [31:0] first, count;
      first = has_base ? imm[32*i +: 32] : 32'd0;
      count = has_base ? imm[96 + 32*i +: 32] : imm[32*i +: 32];
      valid[i] = !(|first[31:16]) && !(|count[31:16]) &&
                 ({1'b0,first[15:0]} + {1'b0,count[15:0]} <= 17'd65535);
    end
    return &valid;
  endfunction
  // graphics wave work (issued by the raster engine on the shcore work port; pseudo-ctypes outside the VN range)
  localparam logic [31:0] APU_SH_WORK_VS  = 32'hF000_0001;  // imm[0]=lane count, imm[1]=in_base, imm[2]=out_base, imm[3]=vbase, imm[4]=instance
  localparam logic [31:0] APU_SH_WORK_FS  = 32'hF000_0002;  // imm[0]=lane count, imm[1]=in_base, imm[2]=out_base
  // Internal FS-only request: retire one complete raster quad before
  // starting the next. Not a guest interlock capability.
  localparam int unsigned APU_SH_FS_ORDERED_BIT = 224;
  localparam logic [31:0] APU_SH_WORK_TCS = 32'hF000_0003;  // tessellation control wave
  localparam logic [31:0] APU_SH_WORK_TES = 32'hF000_0004;  // tessellation evaluation wave
  localparam logic [31:0] APU_SH_WORK_GS  = 32'hF000_0005;  // geometry shader wave
  // per-wave graphics stage register (0 = compute dispatch)
  localparam logic [1:0] APU_SH_GFX_NONE = 2'd0;
  localparam logic [1:0] APU_SH_GFX_VS   = 2'd1;
  localparam logic [1:0] APU_SH_GFX_FS   = 2'd2;
  // interface-variable/pointer flags nibble (var row w0[31:28], init
  // row w0[31:28], pointer tag comp1[31:28]):
  localparam logic [3:0] APU_SH_VF_REC  = 4'h1;   // aperture record access
  localparam logic [3:0] APU_SH_VF_DROP = 4'h2;   // dropped builtin region
  // member-table flag bit marking a dropped builtin member
  // (PointSize/ClipDistance/CullDistance): stores dropped, loads 0
  localparam logic [7:0] APU_SH_MF_DROP = 8'h40;
  // decor-row marker bits in the flags byte (word0[31:24]): [5] the
  // builtin field holds a real id (0 is a legal builtin, so it cannot
  // double as the "none" sentinel), [6] word1 holds a Location
  localparam logic [7:0] APU_SH_DF_BI  = 8'h20;
  localparam logic [7:0] APU_SH_DF_LOC = 8'h40;

  // ---- table words per entry (mirrors spirv_scan.py) -----------------
  localparam int APU_SH_TYPE_WORDS   = 3;
  localparam int APU_SH_CONST_WORDS  = 16;
  localparam int APU_SH_MEMBER_WORDS = 2;
  localparam int APU_SH_DECOR_WORDS  = 2;
  localparam int APU_SH_VAR_WORDS    = 2;
  localparam int APU_SH_INIT_WORDS   = 2;

  // ---- regmap word: {tag[1:0], idx[15:0], type_id[9:0], pad} ---------
  // tag: 0 = RF register, 1 = constant table entry
  // idx: RF register index or constant index * CONST_WORDS is NOT
  // used — constants are addressed by id directly in the const table.
  localparam logic [1:0] APU_SH_RT_REG   = 2'd0;
  localparam logic [1:0] APU_SH_RT_CONST = 2'd1;

  // ---- pointer register format (RF vec4 for pointer ids) -------------
  // comp0 = byte offset within the storage space
  // comp1 = {storage[3:0], builtin[7:0], set[7:0], binding[7:0],
  //          flags[4:0]}  (builtin 0xFF = none)
  // comp2 = descriptor-array element index (F5): written by
  //         OpAccessChain's first index when the base is a Uniform /
  //         StorageBuffer array of descriptor records; carried to the
  //         LSU, which uses it to select the memory-resident record.
  localparam int APU_SH_PTR_OFF = 0;
  localparam int APU_SH_PTR_TAG = 1;
  localparam int APU_SH_PTR_DIDX = 2;

  // ---- §12.3 F5+C/5b + 3d-d: memory-resident descriptors -------------
  // One descriptor record = APU_DESC_BYTES (32) aperture bytes at
  //   set_base[s] + boff.off32*32 + array_index*32:
  //   +0   mem{gen[15:0],slot[15:0]}  bound memory handle; 0 = null.
  //                      3d-d: records no longer carry an absolute
  //                      base — the LSU resolves the aperture base
  //                      through ObjTab READSLOT on a record-cache miss
  //                      (live && gen match && DEVICE_MEMORY && base !=
  //                      UNBACKED && off+size <= mem.size), so MAP_BLOB
  //                      relocation and memory free/reuse can never
  //                      strand a record: a dead or stale-generation
  //                      memory resolves as the null record
  //   +4   size[31:0]    byte extent (images: bytes the view may touch)
  //   +8   kind[7:0]     VkDescriptorType (0 sampler, 1 combined,
  //                      2 sampled image, 3 storage image, 6/7 buffer,
  //                      8/9 dynamic)
  //   +9   flags[7:0]    bit0 = valid
  //   +10  w[15:0]       view mip-0 width  (image records)
  //   +12  h[15:0]       view mip-0 height
  //   +14  fmt[7:0]      APU_IMG_FMT_* device format id
  //   +15  {rsvd2, dim[1:0], mips[3:0]}  dim 0=2D 1=2D-array
  //   +16  layers[15:0]
  //   +18  swizzle[11:0] 4x3b {a,b,g,r} VkComponentSwizzle; 0 = identity
  //   +20  sampler w0: {rsvd11, {cmpEn,cmpOp3}, border3,
  //                    addrW/V/U 3x3b, mipmap1, minF2, magF2}
  //   +24  sampler w1: {rsvd7, bias9{s4.4}, maxLod8 u4.4, minLod8 u4.4}
  //   +28  off[31:0]     resource-relative offset (bind offset +
  //                      view subresource offset)
  // A sampler record (kind 0) fills only +20..+27; a sampled/storage
  // image record (kind 2/3) fills +0..+19 and +28; combined (1) fills
  // both.  OpSampledImage merges a kind-2 and a kind-0 record at the
  // LSU.  abs base = resolved mem.base + off.
  // An all-zero (null/invalid) record bounds-checks as a zero-size
  // buffer: loads read 0, stores drop, robust_q++.
  // Scaling levers toward UE SM5 / CS2-class bindless:
  //   APU_DESC_SETS  bound sets per dispatch — must equal the profile's
  //                  maxBoundDescriptorSets
  //   APU_DESC_BND   binding rows per set — D-BIND moved the rows into
  //                  the set's own arena slice (a memory-resident
  //                  directory the LSU walks); this is now only the
  //                  legality cap vnfront enforces at set allocate.
  //                  Profile per-stage/per-set descriptor limits must
  //                  not exceed this
  //   APU_DESC_DYN   dynamic-offset slots per set — profile
  //                  maxDescriptorSet*Dynamic must not exceed this
  //   APU_DESC_CACHE LSU record-cache entries (dispatch-scoped flops;
  //                  the only per-access flop cost — grow for more
  //                  distinct {set,binding,idx} keys per dispatch)
  //   APU_DESC_RC    LSU binding-row cache entries (dispatch-scoped
  //                  flops): {set,binding} -> bindrow, filled by the
  //                  directory walk so repeat resolutions stay on flops
  //   record arena   the device-private aperture tail
  //                  (g6lc_apu_pkg::APU_SHM_BYTES - APU_SHM_GUEST_BYTES);
  //                  pool arenas are carved from it by vgpages
  //                  ALLOC_PRIV, so descriptor capacity scales with the
  //                  aperture, not with flops
  localparam int unsigned APU_DESC_BYTES = 32;
  localparam int unsigned APU_DESC_WORDS = 8;     // 32-byte records
  localparam int unsigned APU_DESC_SETS  = 8;     // maxBoundDescriptorSets (Vulkan 1.4 >= 7)
  localparam int unsigned APU_DESC_BND   = 256;   // binding rows per set (memory directory)
  localparam int unsigned APU_DESC_DYN   = 16;    // dynamic elems per set
  localparam int unsigned APU_DESC_CACHE = 8;     // LSU record cache entries
  localparam int unsigned APU_DESC_RC    = 32;    // LSU binding-row cache entries
  localparam int unsigned APU_DESC_POISON = 31;   // set aux poison bit

  // binding row — one per descriptor-set-layout binding, stored in the
  // layout's ObjPay payload as two words (vnfront writes, cmdexec
  // assigns the fields by name).  The struct is 57 bits.  The LSU
  // CAM result is {found, row}, 58 bits.  Do not truncate it to the
  // old 50-bit width:
  //   w0 = {binding[7:0], type[7:0], count[15:0]}
  //   w1 = {binding[15:8], off32[11:0], dyn, pad[6:0], dynbase[3:0]}
  // Binding numbers are 16 bits (glslang accepts up to 0xFFFE).
  // The row count stays APU_DESC_BND.  off32's top bits were unused
  // (the record offset never exceeds 2047).
  typedef struct packed {
    logic [15:0] binding;   // descriptor binding number
    logic [15:0] count;     // array element count (0 = row absent)
    logic [19:0] off32;     // record offset in the set, 32-byte units
    logic        dyn;       // *_DYNAMIC descriptor type
    logic [3:0]  dynbase;   // per-set dynamic ordinal of element 0
  } apu_sh_bindrow_t;

  // dispatch sideband: the LSU resolves (set,binding,idx) through the
  // set's memory-resident binding directory — dir_cnt[set] rows of
  // packed apu_sh_bindrow_t at set_base[set] (the directory heads the
  // set's arena slice; record off32 values already include the
  // directory's 32-byte-word count).  A dispatch-scoped row cache
  // (APU_DESC_RC flops in the wave engine) absorbs repeat resolutions;
  // a miss walks the directory one 8-byte row per beat.  The resolved
  // record is fetched at set_base[set] + off32*32 + idx*32 through the
  // shared memory port, adding dyn_off[set][dynbase+idx] for
  // *_DYNAMIC kinds.
  typedef struct packed {
    logic            [APU_DESC_SETS-1:0][15:0]             dir_cnt;
    logic            [APU_DESC_SETS-1:0][31:0]             set_base;
    logic            [APU_DESC_SETS-1:0][APU_DESC_DYN-1:0][31:0] dyn_off;
  } apu_sh_desc_t;

  // ---- §23 D-PUSH push-descriptor operand sideband --------------------
  // vkCmdPushDescriptorSet{,2} resolves each element in cmdexec at push
  // time (objtab buffer->bind_mem->memory) and streams one write record
  // per stored element; shwave keeps a CB-local copy (cap
  // APU_PUSHDESC_N) and last-match consults it at W_DS0 before the
  // bound-set directory walk, synthesizing the same 32B record a bound
  // descriptor would carry so W_DSA resolves it identically.  `idx` is
  // cmdexec's append cursor — writes arrive in order 0..n-1.
  localparam int unsigned APU_PUSHDESC_N = 32;   // profile maxPushDescriptors
  typedef struct packed {
    logic        we;              // write enable (one cycle per element)
    logic [4:0]  idx;             // append slot (0..APU_PUSHDESC_N-1)
    logic [2:0]  dstset;             // dstSet index (push legality < 4)
    logic [15:0] binding;            // dstBinding
    logic [15:0] el;              // array element (dstArrayElement + i)
    logic [7:0]  ty;              // descriptorType
    logic [31:0] mh;              // {mem_gen,mem_slot} = entry.bind_mem
    logic [31:0] eb;              // bind_offset + descriptor offset
    logic [31:0] es;              // effective range (rng_eff)
    logic [159:0] mid;            // record words w2..w6 verbatim —
                                  // buffer: {128'h0,(ok<<8)|ty}; image:
                                  // {swz/smp w6..w3, {w,0,type} w2}
    logic        ok;              // resolve legality (0 => null operand)
  } apu_sh_pdsc_wr_t;

  // stored push operand — the fields W_DS0's last-match scan + record
  // packer consume (we/idx are sideband-only, not stored)
  typedef struct packed {
    logic [2:0]  dstset;
    logic [15:0] binding;
    logic [15:0] el;
    logic [7:0]  ty;
    logic [31:0] mh;
    logic [31:0] eb;
    logic [31:0] es;
    logic [159:0] mid;            // record words w2..w6 verbatim
    logic        ok;
  } apu_sh_pdsc_ent_t;

  // ---- commit status record (out of shmod) ---------------------------
  typedef struct packed {
    logic [7:0]  code;      // APU_SH_FAULT_*
    logic [15:0] opcode;    // offending opcode / ExtInst number
    logic [15:0] word;      // module word index of the fault
  } apu_sh_fault_t;

  typedef struct packed {
    logic [15:0] entry_off;   // word offset of OpFunction
    // OpExecutionMode LocalSize stored value-1 so 256 fits 8 bits
    // (0..255 <-> true 1..256; gfx stages store 0 -> decode 1).
    // shwave's W_ENT1 decode adds 1 back.
    logic [7:0]  lx, ly, lz;
    logic [15:0] scratch;     // Function/Private bytes per invocation
    logic [15:0] slab;        // Workgroup slab bytes
    // graphics stages (first-pixel increment): execution model
    // (APU_SH_EM_*) and the Input/Output Location masks — locations
    // declared by interface variables; builtins are not counted
    logic [3:0]  em;
    logic [7:0]  in_mask;
    logic [7:0]  out_mask;
    // G3a-i: entry.word3[27] — the FS module writes FragDepth or
    // contains kill/terminate/demote → late-Z
    logic        fs_late;
    // G3a-i: entry.word3[26] — the FS module declares builtin 22 on an
    // Output (slot-8 word0 carries a shader-written FragDepth)
    logic        fs_fdepth;
    logic        fs_ordered;  // entry.word3[25]: requires complete raster quads
    logic        fs_skip_coord; // Positive proof from FS scan: no FragCoord input (not an SRAM flag).
    // fragmentShaderBarycentric: entry.word3[24] — the FS module
    // declares BaryCoordKHR or BaryCoordNoPerspKHR → the rasterizer
    // emits the 24 B barycentric payload at FS-in record +144
    logic        fs_bary;
    // largePoints PointCoord: the FS module declares the PointCoord
    // builtin → the rasterizer emits the 8 B {s,t} vec2 at FS-in
    // record +168 for point-primitive fragments.
    logic        fs_pcoord;
    // TP5: the module can produce a global memory side-effect a vertex-
    // cache hit would wrongly skip — an OpImageWrite, any atomic (a VS
    // has no workgroup shared memory so every VS atomic is global), or
    // an OpStore that can reach an SSBO (SBUF storage class present).
    // Computed at module commit from the opcode/variable scan; the
    // rasteriser ANDs !vs_sidefx into the vertex-reuse enable.
    logic        vs_sidefx;
    // lgpt largePoints: the VS module writes gl_PointSize (a
    // gl_PerVertex OUTPUT access-chain store) → its VS-out record
    // slot 9 (byte 144) is freshly written each vertex, so the
    // rasteriser may size point primitives from it.  0 → slot 9 is
    // stale and points must fall back to the 1 px default.
    logic        vs_ptsz;
  } apu_sh_entry_t;

  // ---- commit request/completion ------------------------------------
  typedef struct packed {
    logic [2:0]  slot;
    logic [15:0] nwords;
  } apu_sh_commit_t;

  typedef struct packed {
    logic          ok;
    apu_sh_fault_t fault;
    apu_sh_entry_t entry;
    logic [15:0] n_regs;
    logic [15:0] n_vars;
  } apu_sh_cpl_t;

  // ---- dispatch record (cmdexec work → shwave) -----------------------
  // For vkCmdDispatch the cmdrec imm words are {gx,gy,gz}.  The
  // pipeline handle resolves to a module slot out-of-band (4a: slot
  // supplied directly); descriptor state supplies a 16-entry binding
  // table {set[3:0],binding[4:0]} -> {base,size} and the push block.
  typedef struct packed {
    logic [63:0] base;
    logic [31:0] size;
    logic        valid;
  } apu_sh_bind_t;

  typedef struct packed {
    logic [2:0]      slot;      // committed module slot
    logic [15:0]     gx, gy, gz;
    // §5a G3b-iii: vkCmdDispatchBase base offsets — WorkgroupId =
    // wave coordinate + base (0 for Dispatch/DispatchIndirect)
    logic [15:0]     gbx, gby, gbz;
    // TP7 multi-core: true global NumWorkgroups.x when the x-dimension
    // is striped across ShaderCores (per-core gx is the local slice).
    // 0 => report gx (single-core / non-striped callers leave it 0).
    logic [15:0]     nwgx;
    logic [31:0]     work_id;
    // graphics wave work immediates (APU_SH_WORK_VS / APU_SH_WORK_FS;
    // work_id carries the pseudo-ctype there): count, in/out record
    // aperture bases, vbase, instance index at imm[0..4]
    logic [8*32-1:0] imm;
  } apu_sh_dispatch_t;

  typedef struct packed {
    logic [7:0]  code;        // APU_SH_DONE_*
    logic [15:0] wave;
    logic [15:0] pc;
    logic [31:0] robust;      // robustBufferAccess fault count
    logic [31:0] work_id;
  } apu_sh_done_t;

  // ---- residency manager (G3b-ii) ------------------------------------
  // Slots are a CACHE over module handles: the ObjTab entry owns the
  // {gen,slot16} handle + the ObjPay extent parking the pCode words;
  // a slot is merely the resident copy.  Requesters resolve a handle
  // to a slot:
  //   LOOKUP{handle}: hit -> {ok,slot,entry}; miss -> ok=0,busy=0.
  //     pin=1 takes an assembly/dispatch pin on the returned slot.
  //   FILL{handle,chunk,words}: residency hit behaves like LOOKUP;
  //     otherwise pick a victim (free else LRU unpinned; all pinned
  //     -> ok=0,busy=1, retry later), stream `words` pCode words from
  //     ObjPay chunk `chunk` through the shmod staging path, commit,
  //     and complete {ok,slot,entry} or {ok=0,fault} on a scan fault.
  //   UNPIN{slot}: release one pin (ok=0 on underflow).
  //   INVAL{handle}: drop residency for a retired module; always ok.
  // A slot stays pinned while work issued on it is outstanding and
  // while it is a stage of the draw/dispatch being assembled.
  typedef enum logic [1:0] {
    APU_SH_SM_LOOKUP = 2'd0,
    APU_SH_SM_FILL   = 2'd1,
    APU_SH_SM_UNPIN  = 2'd2,
    APU_SH_SM_INVAL  = 2'd3
  } apu_sh_sm_op_e;

  typedef struct packed {
    apu_sh_sm_op_e op;
    logic          pin;      // LOOKUP/FILL: pin the resolved slot
    logic [2:0]    slot;     // UNPIN target
    logic [31:0]   handle;   // module {gen[15:0],slot[15:0]}
    logic [15:0]   chunk;    // FILL: ObjPay chunk (base>>6)
    logic [15:0]   words;    // FILL: pCode word count
    // 0: unspecialized scan.  Else bit 31 is set and [30:0] is the
    // ObjPay word of {count, (id, value32)*count}.  The residency
    // hit key is {handle, spec} so two specializations of one module
    // do not share a slot.
    logic [31:0]   spec;
  } apu_sh_sm_req_t;

  typedef struct packed {
    logic          ok;       // resolved/committed/done
    logic          busy;     // FILL: no unpinned slot -- retry later
    logic [2:0]    slot;     // resolved slot (ok)
    apu_sh_entry_t entry;    // resident entry record (ok)
    apu_sh_fault_t fault;    // FILL scan fault (ok=0 && !busy)
  } apu_sh_sm_cpl_t;

  // ---- shmod read port table select ----------------------------------
  typedef enum logic [3:0] {
    APU_SH_TBL_PROG   = 4'd0,   // program words
    APU_SH_TBL_TYPE   = 4'd1,   // 3 words/id
    APU_SH_TBL_CONST  = 4'd2,   // 16 words/id
    APU_SH_TBL_MEMBER = 4'd3,   // 2 words/entry
    APU_SH_TBL_DECOR  = 4'd4,   // 2 words/id
    APU_SH_TBL_VAR    = 4'd5,   // 2 words/id
    APU_SH_TBL_REGMAP = 4'd6,   // 1 word/id
    APU_SH_TBL_INIT   = 4'd7,   // 2 words/entry
    APU_SH_TBL_ENTRY  = 4'd8,   // 4 words (entry record)
    APU_SH_TBL_BLOCK  = 4'd9,   // 1 word/label id -> pc + valid
    // G3a-i: function table (per function id) + param RF-index table
    APU_SH_TBL_FUNC   = 4'd10,  // 2 words: {off16,nparam4,pbase12}
                              //          + param-id list
    APU_SH_TBL_PARAM  = 4'd11   // 1 word: param pbase+k -> rf row
  } apu_sh_tbl_e;

endpackage
