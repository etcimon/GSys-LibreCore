#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Golden model of the g6lc_apu_shmod commit scanner (architecture
doc 7a).  Parses a SPIR-V module, enforces the increment-4a compute
subset, and produces the exact SRAM table images the RTL must build:

  type table   3 words/id     const table   16 words/id
  member table 2 words/entry  decor table   2 words/id
  var table    2 words/id     regmap        1 word/id
  init table   2 words/entry  entry record  4 words
  block table  1 word/id      phi table     5 words/phi-result-id

Usage:
  spirv_scan.py module.spv [--emit-tab module.tab] [--check] [--info]

`--check` only validates subset membership and prints the fault word
stream (code/opcode/word) plus the entry record.
"""
import json
import struct
import sys

if __package__:
    from . import sh_opcodes
else:
    import sh_opcodes

MAGIC = 0x07230203

# ---- table geometry (must match g6lc_apu_sh_pkg) ------------------
SHADER_IDS = 1024
SHADER_REGS = 1024
SHADER_MEMBERS = 256
SHADER_INIT = 256
MDECOR_MAX = 64            # pending member-decor window (RTL)
BRANCH_MAX = 128           # queued branch targets (existence check)
OPN_MAX = 32               # operand words staged (RTL OPB)
TYPE_WORDS = 3
CONST_WORDS = 16
MEMBER_WORDS = 2
DECOR_WORDS = 2
VAR_WORDS = 2
REGMAP_WORDS = 1
INIT_WORDS = 2
ENTRY_WORDS = 4
PHI_WORDS = 5              # npairs word + 4 packed (value,parent) words
PHI_MAXPAIRS = 4
MAX_LOCAL = 256
MAX_LOCAL_X = 256
MAX_LOCAL_Y = 256
MAX_LOCAL_Z = 64

# ---- fault codes (must match APU_SH_FAULT_*) ----------------------
FAULT = dict(NONE=0, MAGIC=1, VERSION=2, CAP=3, MEMMODEL=4, ENTRY=5,
             EXECMODE=6, LOCALSIZE=7, OPCODE=8, TYPE=9, DECOR=10,
             CONST=11, VAR=12, STORAGE=13, BOUND=14, REGS=15,
             TWO_ENTRY=16, WORDS=17, FWDREF=18, SPEC=19, BRANCH=20,
             FUNC=21)
FAULT_NAME = {v: k for k, v in FAULT.items()}

# G3a-i: function table geometry (must match shmod MaxFuncs/MaxParams)
MAX_FUNCS = 16                 # OpFunction bodies per module
MAX_PARAMS = 8                 # OpFunctionParameter per function

# ---- type kinds (must match APU_SH_TK_*) ---------------------------
TK = dict(NONE=0, VOID=1, BOOL=2, INT=3, FLOAT=4, VEC=5, MAT=6,
          ARRAY=7, RARRAY=8, STRUCT=9, PTR=10, FUNC=11,
          IMG=12, SAMP=13, SIMG=14)          # §12.3 C/5b
EC = dict(NONE=0, INT=1, FLOAT=2)

# ---- storage classes (must match APU_SH_SC_*) ----------------------
SC = dict(UNIFORMCONST=0, INPUT=1, UNIFORM=2, OUTPUT=3, WORKGROUP=4,
          CROSSWG=5, PRIVATE=6, FUNCTION=7, GENERIC=8, PUSHCONST=9,
          ATOMICCTR=10, IMAGE=11, SBUF=12)
SC_OK = {SC['INPUT'], SC['OUTPUT'], SC['UNIFORM'], SC['SBUF'],
         SC['PUSHCONST'], SC['WORKGROUP'], SC['PRIVATE'],
         SC['FUNCTION'], SC['UNIFORMCONST'], SC['IMAGE']}

# builtins we materialize per lane
BUILTIN = dict(NumWorkgroups=24, WorkgroupSize=25, WorkgroupId=26,
               LocalInvocationId=27, GlobalInvocationId=28,
               LocalInvocationIndex=29)
BUILTIN_OK = set(BUILTIN.values())

# ---- graphics stages (first-pixel increment) --------------------
# execution models (OpEntryPoint operand)
EM = dict(VERTEX=0, TESSELLATIONCONTROL=1, TESSELLATIONEVALUATION=2,
          GEOMETRY=3, FRAGMENT=4, GLCOMPUTE=5)
# graphics builtins: Position/PointSize/ClipDistance/CullDistance/Layer/ViewportIndex
# are gl_PerVertex members; FragCoord/FrontFacing/BaryCoord/Sample* are FS inputs;
# VertexIndex/InstanceIndex are VS inputs; Tess*/PrimitiveId/InvocationId are TCS/TES/GS
BI_GFX = dict(POSITION=0, POINTSIZE=1, CLIPDIST=3, CULLDIST=4,
              PRIMITIVEID=7, INVOCATIONID=8, LAYER=9, VIEWPORTINDEX=10,
              TESSLEVELOUTER=11, TESSLEVELINNER=12, TESSCOORD=13,
              PATCHVERTICES=14,
              FRAGCOORD=15, POINTCOORD=16, FRONTFACING=17, SAMPLEID=18, SAMPLEPOS=19,
              SAMPLEMASK=20, HELPERINVOCATION=23,
              FRAGDEPTH=22,
              SUBGROUPSIZE=36, NUMSUBGROUPS=38, SUBGROUPID=40,
              SUBGROUPLID=41,
              VERTEXINDEX=42, INSTANCEINDEX=43,
              SGEQMASK=4416, SGGEMASK=4417, SGGTMASK=4418,
              SGLEMASK=4419, SGLTMASK=4420,
              BASEVERTEX=4424, BASEINSTANCE=4425, DRAWINDEX=4426,
              VIEWINDEX=4440,
              BARYCOORD=5286, BARYCOORDNP=5287,
              PRIMSHADRATE=4432, SHADRATE=4444)
BI_PACK_MAP = {4416: 64, 4417: 65, 4418: 66, 4419: 67, 4420: 68,
               4424: 69, 4425: 70, 4426: 71, 4440: 72,
               5286: 73, 5287: 74, 4432: 75, 4444: 76}
BI_GFX_IDS = set(BI_GFX.values())
BI_GFX_DROP = {BI_GFX['POINTSIZE'], BI_GFX['CLIPDIST'],
               BI_GFX['CULLDIST']}
BUILTIN_OK |= BI_GFX_IDS          # id-level set; stage rules in variable()
MBR_BI_OK = {BI_GFX['POSITION'], BI_GFX['POINTSIZE'],
             BI_GFX['CLIPDIST'], BI_GFX['CULLDIST'],
             BI_GFX['LAYER'], BI_GFX['VIEWPORTINDEX']}
# varying/attribute records, 16 B per location, fixed stride:
#   VS-in:  Location l at 16*l          stride ATTR (144)
#   VS-out: Position at 0, loc l 16*(1+l), PointSize at 144 (slot 9)
#           stride VARY (160)
#   FS-in:  FragCoord at 0, loc l 16*(1+l), BaryCoordKHR payload at
#           +144 (3 f32), BaryCoordNoPerspKHR at +156 (3 f32)
#           stride FSIN (168)
#   FS-out: Location l at 16*l          stride ATTR (144)
VARY_LOCS = 8
ATTR_STRIDE = 16 * (1 + VARY_LOCS)  # 144 (VS-in slot 8 = VertexIndex/InstanceIndex)
VARY_STRIDE = 16 * (2 + VARY_LOCS)  # 160 (VS-out PointSize slot 9)
VARY_PTSZ = 16 * (1 + VARY_LOCS)    # 144: gl_PointSize byte offset (slot 9)
FSIN_STRIDE = 176                   # 168 + 8 B PointCoord vec2
FSIN_BARY_OFF = 144                 # BaryCoordKHR {p0,p1,p2} f32 x3
FSIN_BARYNP_OFF = 156               # BaryCoordNoPerspKHR {l0,l1,l2} f32 x3
FSIN_POINTCOORD_OFF = 168           # PointCoord {s,t} f32 x2
# interface-variable/pointer flags nibble (var row w0[31:28], init
# row w0[31:28], pointer tag comp1[31:28])
VF_REC = 0x1     # aperture record access
VF_DROP = 0x2    # dropped builtin region (stores dropped, loads 0)
MF_DROP = 0x40   # member-table flag: dropped builtin member
# decor-row flags-byte markers: bit5 = builtin field valid (0 is a
# legal builtin id), bit6 = word1 holds a Location
DF_BI = 0x20
DF_LOC = 0x40
# type-table word0 spare bit marking a struct with builtin members
# (gl_PerVertex shape)
TY_HAS_MBI = 1 << 29

# decorations we accept (id-level and member-level)
DEC = dict(RelaxedPrecision=0, SpecId=1, Block=2, BufferBlock=3,
           RowMajor=4, ColMajor=5, ArrayStride=6, MatrixStride=7,
           Builtin=11, NoPerspective=13, Flat=14, Patch=15, Centroid=16,
           Sample=17, Restrict=19, Aliased=20, Volatile=21, Coherent=23,
           NonWritable=24, NonReadable=25,
           Uniform=26, Stream=29, Location=30, Binding=33, DescriptorSet=34,
           Offset=35, NoContraction=42, PerVertexKHR=5285, NonUniform=5300)
DEC_ID_OK = {DEC['RelaxedPrecision'], DEC['Block'], DEC['BufferBlock'],
             DEC['ArrayStride'], DEC['Builtin'], DEC['Restrict'],
             DEC['Aliased'], DEC['Volatile'], DEC['Coherent'],
             DEC['NonWritable'], DEC['NonReadable'],
             DEC['Binding'], DEC['DescriptorSet'], DEC['NoContraction'],
             DEC['SpecId'], DEC['Uniform'], DEC['Location'],
             DEC['NoPerspective'], DEC['Flat'], DEC['Patch'],
             DEC['Centroid'], DEC['Sample'], DEC['Stream'],
             DEC['PerVertexKHR'], DEC['NonUniform']}
DEC_MBR_OK = {DEC['RelaxedPrecision'], DEC['RowMajor'], DEC['ColMajor'],
              DEC['MatrixStride'], DEC['Offset'], DEC['Volatile'],
              DEC['Coherent'], DEC['NonWritable'],
              DEC['NonReadable'], DEC['NoContraction'], DEC['SpecId'],
              DEC['Builtin'], DEC['PerVertexKHR'], DEC['NoPerspective'],
              DEC['Flat'], DEC['Stream']}

CAP_OK = sh_opcodes.CAP_OK
# 1=Shader, 46=SampledBuffer, 47=ImageBuffer (§12.3 Dim=Buffer texel
# fetch/read — operand values verified from corpus .spv), 49=
# StorageImageExtendedFormats (rg32f storage image — the device format
# table already carries fmt 8 and tx_store/tx_finish decode it; the
# capability only widens which OpTypeImage formats glslang may declare,
# the descriptor record still governs decode), 50/51=
# storage-image format caps, 5379=DemoteToHelper; 28-31/5304-5305 =
# *ArrayDynamicIndexing (UniformBuffer/SampledImage/StorageBuffer/
# StorageImage/UniformTexelBuffer/StorageTexelBuffer)
EXEC_MODE_OK = {17}    # LocalSize (OriginUpperLeft=7 handled inline)
MEM_OK = (0, 1)        # Logical GLSL450
ENTRY_MODEL_OK = set(EM.values())   # Vertex/Fragment/GLCompute

# accepted opcodes (grammar spirv.core.grammar.json vulkan-sdk-
# 1.4.309.0): the 4a execution subset plus header/type/decor
# The opcode set lives in sh_opcodes.py (one table for the scanner,
# the model and the RTL case labels).
OP = dict(sh_opcodes.OP)

ACCEPT = set(sh_opcodes.ACCEPT)

# opcodes legal only inside a Fragment-execution-model module: the
# implicit-LOD samples (87/89/91/93) and QueryLod (105) need quad
# derivatives that VS/compute waves never form, and 207-215 *are*
# quad derivatives
FRAG_ONLY = set(sh_opcodes.FRAG_ONLY)

# instruction word bound for ops that stage all operand words
STAGE_BOUND = {57, 245, 224, 225, 246, 247, 250, 251, 84,
               143, 144, 145, 146, 147, 255}

# GLSL.std.450 extinst numbers accepted in 4a (extinst grammar vulkan-
# sdk-1.4.309.0); everything else faults at commit.
EXT450 = dict(Round=1, RoundEven=2, Trunc=3, FAbs=4, SAbs=5, FSign=6,
              SSign=7, Floor=8, Ceil=9, Fract=10, Sqrt=31,
              InverseSqrt=32,
              # G3a-ii §7d SFU: transcendentals + hyperbolics via the
              # generated g6lc_apu_sfu_pkg coefficient ROM
              Sin=13, Cos=14, Tan=15, Asin=16, Acos=17, Atan=18,
              Sinh=19, Cosh=20, Tanh=21, Asinh=22, Acosh=23, Atanh=24,
              Atan2=25, Pow=26, Exp=27, Log=28, Exp2=29, Log2=30,
              # G3a-i: determinant/inverse, modf/frexp family, fp16 and
              # fixed-point pack pairs, geometry ops, bit scans, NaN-
              # propagating min/max/clamp
              Determinant=33, MatrixInverse=34, Modf=35, ModfStruct=36,
              Frexp=51, FrexpStruct=52, Ldexp=53, PackSnorm4x8=54,
              PackUnorm4x8=55, PackSnorm2x16=56, PackUnorm2x16=57,
              PackHalf2x16=58, UnpackSnorm2x16=60, UnpackUnorm2x16=61,
              UnpackHalf2x16=62, UnpackSnorm4x8=63, UnpackUnorm4x8=64,
              FaceForward=70, Reflect=71, Refract=72, FindILsb=73,
              FindSMsb=74, FindUMsb=75, NMin=79, NMax=80, NClamp=81,
              FMin=37, UMin=38, SMin=39, FMax=40,
              UMax=41, SMax=42, FClamp=43, UClamp=44, SClamp=45,
              FMix=46, Step=48, SmoothStep=49, Fma=50, Length=66,
              Distance=67, Cross=68, Normalize=69)
EXT450_OK = set(EXT450.values())


def w32(x):
    return x & 0xFFFFFFFF


class Fault(Exception):
    def __init__(self, code, opcode, word):
        super().__init__(FAULT_NAME[code])
        self.code, self.opcode, self.word = code, opcode, word


class Scanner:
    def __init__(self, words, *, native_spec_ops=False, ordered_quads=False):
        self.w = words
        self.ordered_quads = ordered_quads
        self.pixel_ordered = False
        self.interlock_phase = 0
        self.native_spec_ops = native_spec_ops
        self.types = {}       # id -> dict
        self.consts = {}      # id -> list of words (<=16)
        self.const_tid = {}
        self.decor = {}       # id -> dict(set,binding,builtin,flags,stride)
        self.mdecor = {}      # (id,member) -> dict(offset,mstride,flags)
        self.vars = {}        # id -> dict(storage,set,binding,builtin,
        #                                  scratch_off,type_id)
        self.regmap = {}      # id -> (tag, idx, type_id)
        self.labels = {}      # label id -> word offset (block table)
        self.branches = []    # (word off, target label id) deferred check
        self.phis = []        # (result id, [(value,parent)]) — P table
        self.loops = []       # open (merge_lbl, cont_lbl), innermost last
        self.has_collective = False
        self.merge_pending = False  # previous insn was a merge op
        self.member_base = {}  # type id -> base idx in member table
        self.members = []      # flat member table entries
        self.init = []         # (reg_idx, storage, aux, set, binding, off)
        self.entry = None
        self.em = EM['GLCOMPUTE']  # execution model (h_15 overrides)
        self.in_mask = 0           # Location'd Input variables (bit/loc)
        self.out_mask = 0          # Location'd Output variables
        self.flat_mask = 0         # FS Input varyings marked Flat (bit/loc)
        self.nopersp_mask = 0      # FS Input varyings marked NoPerspective
        self.fs_bary = 0           # FS declares BaryCoordKHR(1)/BaryCoordNoPerspKHR(2)
        self.fs_pcoord = 0         # FS declares PointCoord (FS-in record +168)
        self.localsize = (0, 0, 0)
        self.scratch = 0
        self.slab = 0
        self.n_regs = 0
        self.n_consts = 0
        self.entry_count = 0
        self.in_function = False
        self.saw_function_end = False
        self.glsl_id = None
        self.entry_off = 0
        # G3a-i: function table + deferred call-target check
        self.funcs = {}        # func id -> dict(off, rty, params, pbase)
        self.forder = []       # function ids in scan order (table idx)
        self.cur_func = 0
        self.fn_head = False   # between OpFunction and first OpLabel
        self.calls = []        # (word off, callee func id)
        self.has_kill = False  # kill/terminate/demote present
        self.wr_fdepth = False # module writes FragDepth (FS Output)
        self.has_deriv = False  # explicit derivative or implicit texture LOD
        self.has_quad = False

    # -- helpers -----------------------------------------------------
    # regmap row: {tag[31:30], aux[29:26] (const word count),
    #              type_id[25:16], idx[15:0]}
    def reg(self, iid, tag=0, tid=0, aux=0):
        """regmap row {tag[31:30], aux[29:26], type_id[25:16], idx[15:0]}.
        A MAT-typed id occupies `cols` consecutive RF slots starting at
        idx (§7c: one 4-lane reg row per column)."""
        if iid == 0:
            return
        if iid in self.regmap:
            return
        if tag == 1:
            self.regmap[iid] = (1, iid, tid, aux)
            self.n_consts += 1
        else:
            # struct / array values: flat logical word image, 4 words per
            # RF row (IAddCarry / ModfStruct / FrexpStruct results, and
            # any aggregate loaded, constructed or copied by value)
            n = self.reg_rows(tid)
            if self.n_regs + n > SHADER_REGS:
                raise Fault(FAULT['REGS'], 0, 0)
            self.regmap[iid] = (0, self.n_regs, tid, aux)
            self.n_regs += n

    def nwords(self, tid):
        """flat 32-bit words of a value of type tid."""
        t = self.types.get(tid, {})
        k = t.get('kind')
        if k == TK['VEC']:
            return t['comps']
        if k == TK['MAT']:
            return t['cols'] * self.types.get(t['elem'],
                                              {'comps': 1})['comps']
        if k == TK['STRUCT']:
            return self.struct_words(tid)
        if k == TK['ARRAY']:
            return t.get('length', 0) * self.nwords(t['elem'])
        if k == TK['RARRAY']:
            return 0            # never a value; a block ending in one
        return 1

    def struct_words(self, tid):
        """words of a struct-typed VALUE.  A value in the register file is
        the logical image: members packed in declaration order, each at
        its own flat word count.  Offset / ArrayStride / MatrixStride
        describe memory only and are applied by the OpLoad / OpStore leaf
        walk, so two layouts of one logical type share one image (that is
        what makes OpCopyLogical a plain copy)."""
        t = self.types.get(tid, {})
        if t.get('kind') != TK['STRUCT']:
            return 0
        mb = self.member_base.get(tid, 0)
        return sum(self.nwords(self.members[mb + i]['type'])
                   for i in range(t['nmemb']))

    def member_woff(self, tid, idx):
        """flat word offset of member idx inside a struct VALUE."""
        mb = self.member_base.get(tid, 0)
        return sum(self.nwords(self.members[mb + i]['type'])
                   for i in range(idx))

    def is_agg(self, tid):
        return self.types.get(tid, {}).get('kind') in (TK['STRUCT'],
                                                       TK['ARRAY'])

    def reg_rows(self, tid):
        """RF rows a value of type tid occupies (mat=cols, struct/array=
        ceil(words/4), everything else 1) — the reg() row count."""
        t = self.types.get(tid, {})
        if t.get('kind') == TK['MAT']:
            return t['cols']
        if t.get('kind') in (TK['STRUCT'], TK['ARRAY']):
            return max(1, (self.nwords(tid) + 3) // 4)
        return 1

    def decor_of(self, iid):
        return self.decor.get(iid, {})

    def type_size(self, tid, depth=0):
        """natural layout size (4a: Function/Private/Workgroup)"""
        if depth > 6:
            raise Fault(FAULT['FWDREF'], 0, 0)
        t = self.types.get(tid)
        if t is None:
            raise Fault(FAULT['FWDREF'], 0, 0)
        k = t['kind']
        if k in (TK['BOOL'], TK['INT'], TK['FLOAT'], TK['VOID']):
            # scalars occupy at least one 32-bit word in the
            # word-granular memory model; 64-bit scalars take two
            # (size field = true byte width, e.g. 8 for Int64/Float64)
            return max(4, t.get('size', 4))
        if k == TK['VEC']:
            return 4 * t['comps']
        if k == TK['MAT']:
            ct = self.types[t['elem']]
            return 4 * t['cols'] * ct['comps']
        if k == TK['ARRAY']:
            return t['length'] * self.type_size(t['elem'], depth + 1)
        if k == TK['STRUCT']:
            top = 0
            mb = self.member_base[tid]
            for i in range(t['nmemb']):
                m = self.members[mb + i]
                esz = self.type_size(m['type'], depth + 1)
                top = max(top, m['offset'] + esz)
            return top
        if k == TK['PTR']:
            return 16      # tagged vec4 pointer record
        raise Fault(FAULT['TYPE'], 0, 0)

    def align(self, x, a):
        return (x + a - 1) & ~(a - 1)

    # -- per-opcode scan ----------------------------------------------
    def op_type(self, opc, rty, rid, ops, at):
        if opc == OP['TypeVoid']:
            t = dict(kind=TK['VOID'], sign=0, comps=0, cols=0,
                     storage=0, elem=0, nmemb=0, length=0,
                     size=0, stride=0)
        elif opc == OP['TypeBool']:
            t = dict(kind=TK['BOOL'], sign=0, comps=1, cols=0,
                     storage=0, elem=0, nmemb=0, length=0,
                     size=4, stride=0)
        elif opc == OP['TypeInt']:
            width, sign = ops
            if width not in (8, 16, 32, 64):
                raise Fault(FAULT['TYPE'], opc, at)
            t = dict(kind=TK['INT'], sign=sign, comps=1, cols=0,
                     storage=0, elem=0, nmemb=0, length=0,
                     size=max(1, width // 8), stride=0, ec=EC['INT'])
        elif opc == OP['TypeFloat']:
            # 16-bit floats (size 2), 32-bit floats (size 4), and 64-bit
            # doubles (size 8, paired lo/hi words in register file)
            if ops[0] not in (16, 32, 64):
                raise Fault(FAULT['TYPE'], opc, at)
            t = dict(kind=TK['FLOAT'], sign=0, comps=1, cols=0,
                     storage=0, elem=0, nmemb=0, length=0,
                     size=ops[0] // 8, stride=0, ec=EC['FLOAT'])
        elif opc == OP['TypeVector']:
            elem, n = ops
            if elem not in self.types:
                raise Fault(FAULT['FWDREF'], opc, at)
            if not (1 <= n <= 4):
                raise Fault(FAULT['TYPE'], opc, at)
            # byte size = element bytes * components: scalar elements carry
            # their real width (i8/i16/f16 = 1/2/2) so packed-narrow
            # vectors report the true external size; 32/64-bit-element
            # vectors are unchanged (elem size 4/8 -> was 4*n only for 4).
            et = self.types[elem]
            esz = et.get('size', 4)
            t = dict(kind=TK['VEC'], sign=et['sign'] if esz < 4 else 0,
                     comps=n, cols=0, storage=0, elem=elem, nmemb=0,
                     length=0, size=esz * n, stride=0,
                     ec=et.get('ec', EC['NONE']))
        elif opc == OP['TypeMatrix']:
            elem, n = ops
            if elem not in self.types:
                raise Fault(FAULT['FWDREF'], opc, at)
            if not (1 <= n <= 4):
                raise Fault(FAULT['TYPE'], opc, at)
            et = self.types[elem]
            t = dict(kind=TK['MAT'], sign=0, comps=et['comps'], cols=n,
                     storage=0, elem=elem, nmemb=0, length=0,
                     size=4 * n * et['comps'], stride=0,
                     ec=et.get('ec', EC['NONE']))
        elif opc == OP['TypeImage']:
            # §12.3 C/5b: {sampled_type, dim, depth, arrayed, ms,
            # sampled, format, [aq]} — 2D images only, no MSAA, format
            # Unknown (the descriptor record carries the real format);
            # sampled 1 = sampled image, 2 = storage image
            st, dim, depth, arr, ms, smp, fmt = ops[:7]
            if st not in self.types:
                raise Fault(FAULT['FWDREF'], opc, at)
            if self.types[st]['kind'] not in (TK['INT'], TK['FLOAT']):
                raise Fault(FAULT['TYPE'], opc, at)
            # 2D (dim 1) and Buffer (dim 5) images; Buffer forbids
            # depth/arrayed.  No MSAA; the declared ImageFormat operand
            # (0..41 defined) is informational — the descriptor record's
            # format governs decode, so any legal value is accepted
            dimok = (dim in (0, 1, 2, 3) and depth <= 1 and arr <= 1) or \
                    (dim == 5 and depth == 0 and arr == 0) or \
                    (dim == 6 and depth == 0 and arr == 0)
            if (not dimok or ms not in (0, 1) or
                    smp not in (1, 2) or fmt > 41):
                raise Fault(FAULT['TYPE'], opc, at)
            t = dict(kind=TK['IMG'], sign=depth, comps=arr,
                     cols=smp, storage=0, elem=st, nmemb=0, length=0,
                     size=4, stride=0)
        elif opc == OP['TypeSampler']:
            if ops:
                raise Fault(FAULT['TYPE'], opc, at)
            t = dict(kind=TK['SAMP'], sign=0, comps=0, cols=0,
                     storage=0, elem=0, nmemb=0, length=0,
                     size=4, stride=0)
        elif opc == OP['TypeSampledImage']:
            (it,) = ops
            if it not in self.types:
                raise Fault(FAULT['FWDREF'], opc, at)
            it_ = self.types[it]
            if it_['kind'] != TK['IMG'] or it_['cols'] != 1:
                raise Fault(FAULT['TYPE'], opc, at)
            t = dict(kind=TK['SIMG'], sign=0, comps=0, cols=0,
                     storage=0, elem=it, nmemb=0, length=0,
                     size=4, stride=0)
        elif opc == OP['TypeArray']:
            elem, cid = ops
            if elem not in self.types or cid not in self.consts:
                raise Fault(FAULT['FWDREF'], opc, at)
            length = self.consts[cid][0]
            t = dict(kind=TK['ARRAY'], sign=0, comps=0, cols=0,
                     storage=0, elem=elem, nmemb=0, length=length,
                     size=0, stride=self.decor_of(rid).get('stride', 0))
        elif opc == OP['TypeRuntimeArray']:
            elem = ops[0]
            if elem not in self.types:
                raise Fault(FAULT['FWDREF'], opc, at)
            t = dict(kind=TK['RARRAY'], sign=0, comps=0, cols=0,
                     storage=0, elem=elem, nmemb=0, length=0,
                     size=0, stride=self.decor_of(rid).get('stride', 0))
        elif opc == OP['TypeStruct']:
            if len(self.members) + len(ops) > SHADER_MEMBERS:
                raise Fault(FAULT['WORDS'], opc, at)
            mb = len(self.members)
            self.member_base[rid] = mb
            # builtin members are only legal in the gl_PerVertex
            # shape: member 0 = Position, every later member a
            # dropped builtin (PointSize/ClipDistance/CullDistance)
            bis = [self.mdecor.get((rid, i), {}).get('builtin')
                   for i in range(len(ops))]
            has_bi = any(b is not None for b in bis)
            if has_bi and (bis[0] != BI_GFX['POSITION'] or
                           any(b not in BI_GFX_DROP for b in bis[1:])):
                raise Fault(FAULT['DECOR'], opc, at)
            # members without an Offset decoration take the natural
            # packed layout (each member at the running size total) —
            # carry/borrow structs never carry decorations
            noff = 0
            woff = 0
            for i, mt in enumerate(ops):
                if mt not in self.types:
                    raise Fault(FAULT['FWDREF'], opc, at)
                d = self.mdecor.get((rid, i), {})
                mo = d.get('offset', noff)
                # largePoints: a gl_PerVertex builtin member's access
                # offset is its VS-out record slot — Position->0,
                # PointSize->VARY_PTSZ (slot 9).  noff/woff keep the
                # packed layout for sizing; only the record offset moves.
                bi_m = d.get('builtin')
                mo_acc = (0 if bi_m == BI_GFX['POSITION'] else
                          VARY_PTSZ if bi_m == BI_GFX['POINTSIZE'] else mo)
                self.members.append(dict(type=mt, offset=mo_acc,
                                         mstride=d.get('mstride', 0),
                                         flags=d.get('flags', 0),
                                         woff=woff))
                noff = mo + self.nwords(mt) * 4
                woff += self.nwords(mt)
            t = dict(kind=TK['STRUCT'], sign=0, comps=0, cols=0,
                     storage=0, elem=0, nmemb=len(ops), length=0,
                     size=0, stride=0, has_bi=has_bi)
        elif opc == OP['TypePointer']:
            sc, elem = ops
            if sc not in SC_OK:
                raise Fault(FAULT['STORAGE'], opc, at)
            if elem not in self.types:
                raise Fault(FAULT['FWDREF'], opc, at)
            t = dict(kind=TK['PTR'], sign=0, comps=0, cols=0,
                     storage=sc, elem=elem, nmemb=0, length=0,
                     size=16, stride=0)
        elif opc == OP['TypeFunction']:
            # G3a-i: non-void returns and parameter lists are legal —
            # the function-type row only needs to exist (the call site
            # carries its own result type)
            for pt in ops:
                if pt not in self.types:
                    raise Fault(FAULT['FWDREF'], opc, at)
            t = dict(kind=TK['FUNC'], sign=0, comps=0, cols=0,
                     storage=0, elem=0, nmemb=0, length=0,
                     size=0, stride=0)
        else:
            raise Fault(FAULT['OPCODE'], opc, at)
        self.types[rid] = t

    def type_id_of(self, kind):
        for i, t in self.types.items():
            if t['kind'] == kind:
                return i
        return -1

    def const_words(self, cid, rty, ops, opc, at):
        """evaluate a constant to its component words (<=16)."""
        if opc in (48, 49, 50, 51):
            opc -= 7  # Module scans evaluate specialization defaults.
        if opc == OP['ConstantTrue']:
            return [1]
        if opc == OP['ConstantFalse']:
            return [0]
        if opc == OP['Constant']:
            return list(ops)
        if opc == OP['ConstantNull']:
            n = self.const_count(rty)
            if n > CONST_WORDS:
                raise Fault(FAULT['CONST'], opc, at)
            return [0] * n
        if opc == OP['ConstantComposite']:
            out = []
            for c in ops:
                out += self.consts[c]
            if len(out) > CONST_WORDS:
                raise Fault(FAULT['CONST'], opc, at)
            return out
        raise Fault(FAULT['CONST'], opc, at)

    def const_count(self, tid):
        t = self.types.get(tid)
        if t is None:
            raise Fault(FAULT['FWDREF'], 0, 0)
        k = t['kind']
        if k in (TK['BOOL'], TK['INT'], TK['FLOAT'], TK['VOID']):
            return 1
        if k == TK['VEC']:
            return t['comps']
        if k == TK['MAT']:
            return t['cols'] * self.types[t['elem']]['comps']
        if k == TK['ARRAY']:
            return t['length'] * self.const_count(t['elem'])
        if k == TK['STRUCT']:
            return sum(self.const_count(m['type'])
                       for m in self.members[
                           self.member_base[tid]:
                               self.member_base[tid] + t['nmemb']])
        if k == TK['PTR']:
            return 4
        return 1

    def variable(self, rty, rid, ops, at):
        sc = ops[0]
        if sc not in SC_OK:
            raise Fault(FAULT['STORAGE'], OP['Variable'], at)
        t = self.types.get(rty)
        if t is None or t['kind'] != TK['PTR']:
            raise Fault(FAULT['TYPE'], OP['Variable'], at)
        if sc in (SC['UNIFORMCONST'],):
            # §12.3 C/5b: image/sampler/sampled-image vars only —
            # everything else under UniformConstant stays refused.
            # A descriptor array wraps the image element in
            # OpTypeArray/OpTypeRuntimeArray, so unwrap to the base
            # element kind before the family check (the access-chain
            # index into the array becomes the record's elem_idx).
            et = self.types.get(t['elem'])
            ek = et['kind'] if et is not None else TK['NONE']
            while ek in (TK['ARRAY'], TK['RARRAY']):
                et = self.types.get(et['elem'])
                ek = et['kind'] if et is not None else TK['NONE']
            if ek not in (TK['IMG'], TK['SAMP'], TK['SIMG']):
                raise Fault(FAULT['STORAGE'], OP['Variable'], at)
        d = self.decor_of(rid)
        off = 0
        fl = 0                    # {VF_DROP, VF_REC} for gfx I/O vars
        if len(self.init) >= SHADER_INIT:
            raise Fault(FAULT['REGS'], OP['Variable'], at)
        bi = d.get('builtin')
        gfx_io = self.em != EM['GLCOMPUTE'] and \
            sc in (SC['INPUT'], SC['OUTPUT'])
        if self.em == EM['GLCOMPUTE']:
            # compute accepts only the compute builtins, on any storage
            if bi is not None and bi not in BUILTIN.values():
                raise Fault(FAULT['VAR'], OP['Variable'], at)
        elif gfx_io:
            # graphics interface variable — aperture record layout
            loc = d.get('location')
            rec = drop = False
            et = self.types.get(t['elem'])
            if self.em in (EM['VERTEX'], EM['TESSELLATIONCONTROL'],
                           EM['TESSELLATIONEVALUATION'], EM['GEOMETRY']):
                if sc == SC['INPUT']:
                    if bi is not None:
                        if bi not in (BI_GFX['VERTEXINDEX'],
                                      BI_GFX['INSTANCEINDEX'],
                                      BI_GFX['PRIMITIVEID'],
                                      BI_GFX['INVOCATIONID'],
                                      BI_GFX['PATCHVERTICES'],
                                      BI_GFX['TESSCOORD'],
                                      BI_GFX['TESSLEVELOUTER'],
                                      BI_GFX['TESSLEVELINNER'],
                                      BI_GFX['POSITION'],
                                      BI_GFX['POINTSIZE'],
                                      BI_GFX['CLIPDIST'],
                                      BI_GFX['CULLDIST'],
                                      BI_GFX['LAYER'],
                                      BI_GFX['VIEWPORTINDEX'],
                                      69, 70, 71, 72):
                            raise Fault(FAULT['VAR'], OP['Variable'], at)
                    elif loc is not None:
                        if loc > VARY_LOCS - 1:
                            raise Fault(FAULT['VAR'], OP['Variable'], at)
                        off = 16 * loc
                        rec = True
                        self.in_mask |= 1 << loc
                    elif et is not None and (et['kind'] in (TK['STRUCT'], TK['ARRAY'])):
                        rec = True
                    else:
                        raise Fault(FAULT['VAR'], OP['Variable'], at)
                else:                            # VS / TCS / TES / GS Output
                    if bi is not None:
                        if bi in (BI_GFX['POSITION'], BI_GFX['LAYER'],
                                  BI_GFX['VIEWPORTINDEX'],
                                  BI_GFX['TESSLEVELOUTER'],
                                  BI_GFX['TESSLEVELINNER']):
                            rec = True           # record slot 0 / aux
                        elif bi == BI_GFX['POINTSIZE']:
                            # largePoints: gl_PointSize -> VS-out slot 9
                            off = VARY_PTSZ
                            rec = True
                        elif bi in BI_GFX_DROP:
                            drop = True          # Clip/CullDistance: dropped
                        else:
                            raise Fault(FAULT['VAR'], OP['Variable'], at)
                    elif loc is not None:
                        if loc > VARY_LOCS - 1:
                            raise Fault(FAULT['VAR'], OP['Variable'], at)
                        off = 16 * (1 + loc)
                        rec = True
                        self.out_mask |= 1 << loc
                    elif et is not None and et['kind'] in (TK['STRUCT'], TK['ARRAY']):
                        # gl_PerVertex block or TCS output array
                        rec = True
                    else:
                        raise Fault(FAULT['VAR'], OP['Variable'], at)
            else:                                # Fragment
                if sc == SC['INPUT']:
                    if bi is not None:
                        if bi == BI_GFX['FRAGCOORD']:
                            rec = True           # record slot 0
                        elif bi == 73:          # BaryCoordKHR (packed)
                            if d.get('pervertex'):
                                # flat barycentric needs the provoking
                                # vertex's one-hot — not delivered yet
                                raise Fault(FAULT['VAR'], OP['Variable'], at)
                            off = FSIN_BARY_OFF
                            rec = True
                            self.fs_bary |= 1
                        elif bi == 74:          # BaryCoordNoPerspKHR
                            if d.get('pervertex'):
                                raise Fault(FAULT['VAR'], OP['Variable'], at)
                            off = FSIN_BARYNP_OFF
                            rec = True
                            self.fs_bary |= 2
                        elif bi == BI_GFX['POINTCOORD']:
                            # largePoints: gl_PointCoord vec2 -> FS-in
                            # record +168; the rasterizer fills it for
                            # point-primitive fragments (0.5+(fragCtr-
                            # pointCtr)/pointSize per axis).
                            off = FSIN_POINTCOORD_OFF
                            rec = True
                            self.fs_pcoord = 1
                        elif bi not in (BI_GFX['FRONTFACING'],
                                        BI_GFX['HELPERINVOCATION'],
                                        BI_GFX['PRIMITIVEID'],
                                        BI_GFX['LAYER'],
                                        BI_GFX['VIEWPORTINDEX'],
                                        BI_GFX['SAMPLEID'],
                                        BI_GFX['SAMPLEPOS'],
                                        BI_GFX['SAMPLEMASK'],
                                        72):
                            raise Fault(FAULT['VAR'], OP['Variable'], at)
                    elif loc is None or loc > VARY_LOCS - 1:
                        raise Fault(FAULT['VAR'], OP['Variable'], at)
                    else:
                        off = 16 * (1 + loc)
                        rec = True
                        self.in_mask |= 1 << loc
                        if d.get('flat'):
                            self.flat_mask |= 1 << loc
                        if d.get('nopersp'):
                            self.nopersp_mask |= 1 << loc
                else:                            # FS Output
                    if bi is not None:
                        if bi == BI_GFX['FRAGDEPTH'] and \
                                et is not None and \
                                et['kind'] == TK['FLOAT']:
                            off = 16 * VARY_LOCS
                            rec = True
                            self.wr_fdepth = True
                        elif bi == BI_GFX['SAMPLEMASK']:
                            off = 16 * VARY_LOCS + 8
                            rec = True
                        else:
                            raise Fault(FAULT['VAR'], OP['Variable'],
                                        at)
                    elif loc is None or loc > VARY_LOCS - 1:
                        raise Fault(FAULT['VAR'], OP['Variable'], at)
                    else:
                        off = 16 * loc
                        rec = True
                        self.out_mask |= 1 << loc
            fl = (VF_REC if rec else 0) | (VF_DROP if drop else 0)
        elif bi is not None:
            # builtin decorations have no meaning off the interface in
            # a graphics stage
            raise Fault(FAULT['VAR'], OP['Variable'], at)
        if sc == SC['WORKGROUP']:
            sz = self.type_size(t['elem'])
            off = self.slab
            self.slab += self.align(sz, 16)
        elif sc in (SC['FUNCTION'], SC['PRIVATE']):
            sz = self.type_size(t['elem'])
            off = self.scratch
            self.scratch += self.align(sz, 16)
        self.vars[rid] = dict(storage=sc, set=d.get('set', 0),
                              binding=d.get('binding', 0),
                              builtin=d.get('builtin', 0xFF),
                              off=off, type_id=t['elem'],
                              flags=fl if gfx_io else d.get('flags', 0))
        self.reg(rid, tid=rty)
        self.init.append((self.regmap[rid][1], sc, d.get('builtin', 0xFF),
                          d.get('set', 0), d.get('binding', 0), off, fl))

    # -- main walk ----------------------------------------------------
    def scan(self):
        w = self.w
        if len(w) < 5 or w[0] != MAGIC:
            raise Fault(FAULT['MAGIC'], 0, 0)
        ver = (w[1] >> 16) & 0xFF
        if not (0 <= ver <= 6):
            raise Fault(FAULT['VERSION'], 0, 1)
        bound = w[3]
        if bound > SHADER_IDS:
            raise Fault(FAULT['BOUND'], 0, 3)
        at = 5
        while at < len(w):
            w0 = w[at]
            wc = w0 >> 16
            opc = w0 & 0xFFFF
            if wc == 0 or at + wc > len(w):
                raise Fault(FAULT['WORDS'], opc, at)
            ops = w[at + 1: at + wc]
            if self.ordered_quads and self._interlock(opc, ops, at):
                at += wc
                continue
            if opc not in ACCEPT:
                raise Fault(FAULT['OPCODE'], opc, at)
            if opc in FRAG_ONLY and self.em != EM['FRAGMENT']:
                raise Fault(FAULT['OPCODE'], opc, at)
            # Implicit texture LOD uses the same screen neighbours as DPdx.
            if (207 <= opc <= 215 or opc in (87, 89, 91, 93, 105) or
                    (opc in (96, 97) and not (wc > 6 and ops[5] & 2))):
                self.has_deriv = True
            if opc in (365, 366, 5110, 5111):
                self.has_quad = True
            if 333 <= opc <= 366 or opc in (4431, 5110, 5111):
                self.has_collective = True
            # accepted means executed: a struct / array result is legal
            # only on the opcodes that carry every row of it
            if (opc in sh_opcodes.RESULT and
                    opc not in sh_opcodes.AGG_RESULT and len(ops) >= 1 and
                    self.is_agg(ops[0])):
                raise Fault(FAULT['TYPE'], opc, at)
            if opc in STAGE_BOUND and wc - 1 > OPN_MAX:
                raise Fault(FAULT['WORDS'], opc, at)
            h = getattr(self, 'h_%d' % opc, None)
            if h is None:
                h = self.h_default
            h(opc, ops, at)
            # a merge op applies to the immediately following
            # instruction only (§7c commit rule)
            self.merge_pending = opc in (246, 247)
            at += wc
        if self.interlock_phase not in (0, 8):
            raise Fault(FAULT['EXECMODE'], 16, at)
        if self.entry is None:
            raise Fault(FAULT['ENTRY'], 0, 0)
        if self.in_function:
            raise Fault(FAULT['WORDS'], 0, len(w) - 1)
        if self.entry['func'] not in self.funcs:
            raise Fault(FAULT['ENTRY'], 0, 0)
        for at, tgt in self.branches:
            if tgt not in self.labels:
                raise Fault(FAULT['BRANCH'], 249, at)
        # deferred OpFunctionCall targets (callee bodies may follow the
        # caller — a forward reference is legal module order)
        for at, fid in self.calls:
            if fid not in self.funcs:
                raise Fault(FAULT['FUNC'], 57, at)
        return self

    def _interlock(self, opc, ops, at):
        """Opt-in single-block pixel ordering. Never extend default ACCEPT."""
        phase = self.interlock_phase
        if opc == 17 and ops == [5378] and not phase and not self.entry:
            self.interlock_phase = 1
            return True
        if not phase:
            return False
        if opc == 10 and struct.pack('<%dI' % len(ops), *ops) == \
                b'SPV_EXT_fragment_shader_interlock\0\0\0':
            if phase != 1:
                raise Fault(FAULT['EXECMODE'], opc, at)
            self.interlock_phase = 2
        elif opc == 16 and len(ops) >= 2 and ops[1] == 5366:
            if (phase != 2 or self.em != EM['FRAGMENT'] or
                    ops != [self.entry['func'], 5366]):
                raise Fault(FAULT['EXECMODE'], opc, at)
            self.pixel_ordered = True
            self.interlock_phase = 3
            return True
        elif opc == 54:
            if phase != 3 or ops[1] != self.entry['func'] or self.funcs:
                raise Fault(FAULT['FUNC'], opc, at)
        elif opc in (248, 5364, 5365, 253, 56):
            if (not self.in_function or phase != {248: 3, 5364: 4, 5365: 5,
                                                  253: 6, 56: 7}[opc] or
                    len(ops) != int(opc == 248)):
                raise Fault(FAULT['EXECMODE'], opc, at)
            self.interlock_phase += 1
            return opc in (5364, 5365)
        elif (opc in (57, 224, 246, 247, 249, 250, 251, 252, 254, 255,
                      4416, 4431, 5110, 5111) or 333 <= opc <= 366 or phase >= 7):
            raise Fault(FAULT['EXECMODE'], opc, at)
        return False

    # -- handlers -----------------------------------------------------
    def h_default(self, opc, ops, at):
        pass

    def h_17(self, opc, ops, at):       # OpCapability
        if ops[0] not in CAP_OK:
            raise Fault(FAULT['CAP'], opc, at)

    def h_14(self, opc, ops, at):       # OpMemoryModel
        if tuple(ops) not in ((0, 1), (0, 3), (5348, 1), (5348, 3)):
            raise Fault(FAULT['MEMMODEL'], opc, at)

    def h_15(self, opc, ops, at):       # OpEntryPoint
        if ops[0] not in ENTRY_MODEL_OK:
            raise Fault(FAULT['ENTRY'], opc, at)
        self.entry_count += 1
        if self.entry_count > 1:
            raise Fault(FAULT['TWO_ENTRY'], opc, at)
        self.em = ops[0]
        self.entry = dict(func=ops[1], name_bytes=ops[2:])

    def h_16(self, opc, ops, at):       # OpExecutionMode
        if ops[1] in (0, 1, 2, 3, 4, 5, 7, 10, 12, 14, 15, 16,
                      19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29,
                      4421, 5088, 5089, 5289, 6023):
            # Fragment + Tessellation + Geometry + SubgroupUniformControlFlow(4421)
            # + QuadControl(5088/5089) + DerivativeGroupQuads(5289) + MaximallyReconverges(6023)
            return
        if ops[1] != 17:                # LocalSize
            raise Fault(FAULT['EXECMODE'], opc, at)
        lx, ly, lz = ops[2], ops[3], ops[4]
        if (lx * ly * lz > MAX_LOCAL or lx * ly * lz == 0 or
                lx > MAX_LOCAL_X or ly > MAX_LOCAL_Y or
                lz > MAX_LOCAL_Z):
            raise Fault(FAULT['LOCALSIZE'], opc, at)
        self.localsize = (lx, ly, lz)

    def h_71(self, opc, ops, at):       # OpDecorate
        tid, dec = ops[0], ops[1]
        if dec not in DEC_ID_OK:
            raise Fault(FAULT['DECOR'], opc, at)
        d = self.decor.setdefault(tid, {})
        if dec == DEC['Binding']:
            d['binding'] = ops[2]
        elif dec == DEC['DescriptorSet']:
            d['set'] = ops[2]
        elif dec == DEC['Builtin']:
            if ops[2] not in BUILTIN_OK:
                raise Fault(FAULT['DECOR'], opc, at)
            d['builtin'] = BI_PACK_MAP.get(ops[2], ops[2])
            # marker bit (0 is a legal builtin id, so the field alone
            # cannot distinguish "Position" from "undecorated")
            d['flags'] = d.get('flags', 0) | DF_BI
        elif dec == DEC['ArrayStride']:
            d['stride'] = ops[2]
            d['aux1'] = ops[2]
        elif dec == DEC['Location']:
            d['location'] = ops[2]
            d['aux1'] = ops[2]          # decor word1 carries the value
            d['flags'] = d.get('flags', 0) | DF_LOC
        elif dec == DEC['NoPerspective']:
            d['nopersp'] = 1
        elif dec == DEC['Flat']:
            d['flat'] = 1
        elif dec == DEC['PerVertexKHR']:
            d['pervertex'] = 1
        else:
            d['flags'] = d.get('flags', 0) | (1 << (dec % 8))

    def h_72(self, opc, ops, at):       # OpMemberDecorate
        tid, m, dec = ops[0], ops[1], ops[2]
        if dec not in DEC_MBR_OK:
            raise Fault(FAULT['DECOR'], opc, at)
        if (tid, m) not in self.mdecor and \
           len(self.mdecor) >= MDECOR_MAX:
            raise Fault(FAULT['DECOR'], opc, at)
        d = self.mdecor.setdefault((tid, m), {})
        if dec == DEC['Offset']:
            d['offset'] = ops[3]
        elif dec == DEC['MatrixStride']:
            d['mstride'] = ops[3]
        elif dec == DEC['Builtin']:
            # gl_PerVertex members: Position (record slot 0), PointSize
            # (record slot 9 @VARY_PTSZ) or the dropped region
            # (ClipDistance/CullDistance)
            if ops[3] not in MBR_BI_OK:
                raise Fault(FAULT['DECOR'], opc, at)
            d['builtin'] = ops[3]
            if ops[3] in BI_GFX_DROP and ops[3] != BI_GFX['POINTSIZE']:
                d['flags'] = d.get('flags', 0) | MF_DROP
        else:
            d['flags'] = d.get('flags', 0) | (1 << (dec % 8))

    def h_19(self, opc, ops, at):       # types (19..33)
        # type ids are not RF values; they index the type table only
        self.op_type(opc, 0, ops[0], ops[1:], at)

    h_20 = h_19
    h_21 = h_19
    h_22 = h_19
    h_23 = h_19
    h_24 = h_19
    h_25 = h_19                          # TypeImage
    h_26 = h_19                          # TypeSampler
    h_27 = h_19                          # TypeSampledImage
    h_28 = h_19
    h_29 = h_19
    h_30 = h_19
    h_32 = h_19
    h_33 = h_19

    def h_const(self, opc, ops, at):
        rty, rid = ops[0], ops[1]
        vals = self.const_words(rid, rty, ops[2:], opc, at)
        self.consts[rid] = vals
        self.const_tid[rid] = rty
        self.reg(rid, tag=1, tid=rty, aux=len(vals))

    h_41 = h_const
    h_42 = h_const
    h_43 = h_const
    h_44 = h_const
    h_46 = h_const
    h_48 = h_const
    h_49 = h_const
    h_50 = h_const
    h_51 = h_const

    def _spec_comp_off(self, tid, idx):
        """packed word offset + element type of constituent `idx` of a
        composite constant type — mirrors const_count's tight packing
        (struct members concatenate, no natural-layout padding)."""
        t = self.types[tid]
        k = t['kind']
        if k in (TK['VEC'], TK['MAT'], TK['ARRAY']):
            cnt = t['comps'] if k == TK['VEC'] else \
                t['cols'] if k == TK['MAT'] else t['length']
            if not (0 <= idx < cnt):
                raise ValueError('constituent index out of range')
            return idx * self.nwords(t['elem']), t['elem']
        if k == TK['STRUCT']:
            if not (0 <= idx < t['nmemb']):
                raise ValueError('constituent index out of range')
            mb = self.member_base[tid]
            off = 0
            for i in range(idx):
                off += self.nwords(self.members[mb + i]['type'])
            return off, self.members[mb + idx]['type']
        raise ValueError('non-composite constituent')

    def h_52(self, opc, ops, at):       # OpSpecConstantOp
        if not self.native_spec_ops or len(ops) < 4:
            raise Fault(FAULT['SPEC'], opc, at)
        try:
            rty, rid, operation, *ids = ops
            kind = self.types[rty]['kind']
            if operation == 81:
                # CompositeExtract: first operand is the composite const
                # id, the rest are LITERAL constituent indices (not const
                # ids), so it bypasses the scalar operand decode below.
                cid = ids[0]
                words = self.consts[cid]
                t = self.const_tid[cid]
                off = 0
                for idx in ids[1:]:
                    sub, t = self._spec_comp_off(t, idx)
                    off += sub
                n = self.nwords(rty)
                if off + n > len(words):
                    raise ValueError('constituent out of range')
                self.consts[rid] = words[off:off + n]
                self.const_tid[rid] = rty
                self.reg(rid, tag=1, tid=rty, aux=n)
                return
            values = [self.consts[c] for c in ids]
            tids = [self.const_tid[c] for c in ids]
            kinds = [self.types[t]['kind'] for t in tids]
            if any(len(value) != 1 for value in values):
                raise ValueError('non-scalar specialization operation')
            args = [value[0] for value in values]
            integer, boolean = TK['INT'], TK['BOOL']
            binary = {128: lambda a, b: a + b, 130: lambda a, b: a - b,
                      132: lambda a, b: a * b, 197: lambda a, b: a | b,
                      198: lambda a, b: a ^ b, 199: lambda a, b: a & b}
            if operation in binary:
                if tids != [rty, rty] or kind != integer:
                    raise ValueError('integer specialization types')
                value = binary[operation](*args)
            elif operation in (126, 200):
                if tids != [rty] or kind != integer:
                    raise ValueError('unary specialization types')
                value = -args[0] if operation == 126 else ~args[0]
            elif operation in (194, 195, 196):
                if (len(args) != 2 or kinds != [integer, integer] or
                        tids[0] != rty or kind != integer or args[1] >= 32):
                    raise ValueError('shift specialization types/count')
                signed = args[0] - (1 << 32) if args[0] & 0x80000000 else args[0]
                value = (args[0] << args[1] if operation == 196 else
                         (signed if operation == 195 else args[0]) >> args[1])
            elif operation in (164, 165, 166, 167, 168):
                if (kind != boolean or kinds != [boolean] * (1 if operation == 168 else 2)):
                    raise ValueError('logical specialization types')
                if operation == 168:
                    value = not args[0]
                else:
                    a, b = args
                    value = {164: a == b, 165: a != b, 166: bool(a or b),
                             167: bool(a and b)}[operation]
            elif operation == 169:
                if (len(args) != 3 or kinds[0] != boolean or tids[1:] != [rty, rty] or
                        kind not in (integer, boolean)):
                    raise ValueError('select specialization types')
                value = args[1] if args[0] else args[2]
            elif operation in (170, 171, 176, 178):
                if (kind != boolean or kinds != [integer, integer] or tids[0] != tids[1]):
                    raise ValueError('comparison specialization types')
                a, b = args
                value = {170: a == b, 171: a != b, 176: a < b, 178: a <= b}[operation]
            else:
                raise ValueError('unsupported specialization operation')
            self.consts[rid] = [int(value) & 0xFFFFFFFF]
            self.const_tid[rid] = rty
            self.reg(rid, tag=1, tid=rty, aux=1)
        except (ValueError, KeyError, TypeError) as error:
            raise Fault(FAULT['SPEC'], opc, at) from error

    def h_11(self, opc, ops, at):       # OpExtInstImport — GLSL.std.450
        name = b''.join(struct.pack('<I', x) for x in ops[1:])
        name = name.split(b'\0')[0]
        if name != b'GLSL.std.450':
            raise Fault(FAULT['OPCODE'], opc, at)
        self.glsl_id = ops[0]

    def h_12(self, opc, ops, at):       # OpExtInst — GLSL.std.450 subset
        if ops[2] != self.glsl_id or ops[3] not in EXT450_OK:
            raise Fault(FAULT['OPCODE'], ops[3], at)
        self.reg(ops[1], tid=ops[0])

    def h_59(self, opc, ops, at):       # OpVariable
        if len(ops) > 3:
            # initializer operand: legal only when it evaluates to
            # all-zero on a storage class whose bytes are pre-cleared
            # at wave/workgroup start (Function/Private scratch and
            # the Workgroup slab both come up zeroed) — then the init
            # is a no-op.  Tint/glslang emit OpConstantNull here;
            # non-zero initializers stay refused (no per-call
            # re-init machinery).
            sc = ops[2]
            init_ok = sc in (SC['FUNCTION'], SC['PRIVATE'],
                             SC['WORKGROUP']) and len(ops) == 4
            # a Function zero-init is only a no-op in the entry
            # function: entry-locals scratch clears per wave, but a
            # callee's frame is not re-cleared per call — a dropped
            # initializer there would silently differ, so fault VAR
            if init_ok and sc == SC['FUNCTION']:
                init_ok = self.entry is not None and \
                    self.cur_func == self.entry['func']
            if init_ok:
                w = self.consts.get(ops[3])
                init_ok = w is not None and not any(
                    x & 0xFFFFFFFF for x in w)
            if not init_ok:
                raise Fault(FAULT['VAR'], opc, at)
        self.variable(ops[0], ops[1], ops[2:], at)

    def h_54(self, opc, ops, at):       # OpFunction
        if self.in_function:
            raise Fault(FAULT['WORDS'], opc, at)
        if len(self.forder) >= MAX_FUNCS:
            raise Fault(FAULT['FUNC'], opc, at)
        self.in_function = True
        self.fn_head = True             # params legal until first label
        self.func_result = ops[1]       # function ids are not RF regs
        self.cur_func = ops[1]
        self.funcs[ops[1]] = dict(off=at, rty=ops[0], params=[])
        self.forder.append(ops[1])
        if self.entry is not None and ops[1] == self.entry['func']:
            self.entry_off = at

    def h_55(self, opc, ops, at):       # OpFunctionParameter rty rid
        if not self.in_function or not self.fn_head:
            raise Fault(FAULT['FUNC'], opc, at)
        f = self.funcs[self.cur_func]
        if len(f['params']) >= MAX_PARAMS:
            raise Fault(FAULT['FUNC'], opc, at)
        f['params'].append((ops[1], ops[0]))
        self.reg(ops[1], tid=ops[0])
        if len(f['params']) == 1:
            f['pbase'] = self.regmap[ops[1]][1]

    def h_56(self, opc, ops, at):       # OpFunctionEnd
        self.in_function = False
        self.fn_head = False
        self.cur_func = 0

    def h_57(self, opc, ops, at):       # OpFunctionCall rty rid f a*
        if not self.in_function:
            raise Fault(FAULT['FUNC'], opc, at)
        # the callee may be declared later in the module — the
        # existence check is deferred to the post-scan pass
        self.calls.append((at, ops[2]))
        if self.types.get(ops[0], {}).get('kind') != TK['VOID']:
            self.reg(ops[1], tid=ops[0])

    def h_254(self, opc, ops, at):      # OpReturnValue v
        if not self.in_function:
            raise Fault(FAULT['WORDS'], opc, at)

    def h_252(self, opc, ops, at):      # OpKill — sets the late flag
        self.has_kill = True

    h_4416 = h_252                      # OpTerminateInvocation
    h_5380 = h_252                      # OpDemoteToHelperInvocation

    def h_248(self, opc, ops, at):      # OpLabel — block table
        self.labels[ops[0]] = at
        self.fn_head = False
        # scan-order pop: a label equal to an open loop's merge target
        # leaves that loop scope (and anything nested inside it)
        while self.loops and self.loops[-1][0] == ops[0]:
            self.loops.pop()

    def qbranch(self, at, tgt):
        if len(self.branches) >= BRANCH_MAX:
            raise Fault(FAULT['BRANCH'], 249, at)
        self.branches.append((at, tgt))

    def h_249(self, opc, ops, at):      # OpBranch — any direction
        self.qbranch(at, ops[0])

    def _merge_free_ok(self, targets):
        """§7c commit rule: a merge-less BranchConditional/Switch is
        accepted only when one of its targets is the innermost open
        loop's merge or continue block."""
        if self.merge_pending:
            return True
        if not self.loops:
            return False
        m, c = self.loops[-1]
        return any(t == m or t == c for t in targets)

    def h_250(self, opc, ops, at):      # OpBranchConditional
        tg = [ops[1], ops[2]]
        if not self._merge_free_ok(tg):
            raise Fault(FAULT['BRANCH'], opc, at)
        for t in tg:
            self.qbranch(at, t)

    def h_251(self, opc, ops, at):      # OpSwitch
        tg = [ops[1]] + ops[3::2]       # default + pair labels
        if not self._merge_free_ok(tg):
            raise Fault(FAULT['BRANCH'], opc, at)
        for t in tg:
            self.qbranch(at, t)

    def h_246(self, opc, ops, at):      # OpLoopMerge M C [control]
        self.qbranch(at, ops[0])
        self.qbranch(at, ops[1])
        if len(self.loops) >= 8:        # CfDepth — RTL commit stack
            raise Fault(FAULT['BRANCH'], opc, at)
        self.loops.append((ops[0], ops[1]))

    def h_247(self, opc, ops, at):      # OpSelectionMerge M [control]
        self.qbranch(at, ops[0])

    def h_245(self, opc, ops, at):      # OpPhi rty rid (value,parent)*
        if len(ops) < 4 or (len(ops) - 2) % 2:
            raise Fault(FAULT['BRANCH'], opc, at)
        pairs = [(ops[2 + 2 * k], ops[3 + 2 * k])
                 for k in range((len(ops) - 2) // 2)]
        if len(pairs) > PHI_MAXPAIRS:
            raise Fault(FAULT['BRANCH'], opc, at)
        for v, p in pairs:
            self.qbranch(at, p)
        self.phis.append((ops[1], pairs))
        self.reg(ops[1], tid=ops[0])

    def h_result(self, opc, ops, at):
        """instructions with (result-type, result-id) prefix"""
        self.reg(ops[1], tid=ops[0])

    def h_noresult(self, opc, ops, at):
        pass

    # result-bearing execution instructions (sh_opcodes.py); the
    # SCAN_OWN opcodes register their result in their own handler
    for _o in sorted(sh_opcodes.RESULT - set(sh_opcodes.SCAN_OWN)):
        exec('h_%d = h_result' % _o)

    h_99 = h_noresult                        # OpImageWrite
    h_228 = h_noresult                       # OpAtomicStore

    # ---- table emit --------------------------------------------------
    def type_words(self, tid):
        t = self.types.get(tid)
        if t is None:
            return [0, 0, 0]
        w0 = (t['kind'] | (t['sign'] << 4) | (t['comps'] << 5) |
              (t['cols'] << 8) | (t['storage'] << 11) | (t['elem'] << 15) |
              (t['nmemb'] << 25) |
              (TY_HAS_MBI if t.get('has_bi') else 0) |
              (t.get('ec', 0) << 30))
        w1 = (self.member_base.get(tid, 0) & 0xFFFF) | \
             ((t['length'] & 0xFFFF) << 16)
        # logical word count of a value of this type, in the slot the
        # kind leaves free: struct -> length slot, array -> member base
        if t['kind'] == TK['STRUCT']:
            w1 |= (self.nwords(tid) & 0xFFFF) << 16
        elif t['kind'] == TK['ARRAY']:
            w1 |= self.nwords(tid) & 0xFFFF
        w2 = (self.size_of(tid) & 0xFFFF) | ((t['stride'] & 0xFFFF) << 16)
        return [w32(w0), w32(w1), w32(w2)]

    def size_of(self, tid):
        t = self.types[tid]
        if t['kind'] in (TK['ARRAY'],):
            try:
                return t['length'] * self.size_of(t['elem'])
            except Fault:
                return 0
        if t['kind'] == TK['STRUCT']:
            try:
                return self.type_size(tid)
            except Fault:
                return 0
        return t['size']

    def member_words(self, i):
        m = self.members[i]
        return [w32(m['offset'] | (m['mstride'] << 16)),
                w32(m['flags'] | (m['type'] << 8) |
                    ((m.get('woff', 0) & 0x3FFF) << 18))]

    def const_tab(self, iid):
        return (self.consts.get(iid, []) + [0] * CONST_WORDS)[:CONST_WORDS]

    def decor_words(self, iid):
        d = self.decor.get(iid)
        if d is None:
            return [0, 0]
        bd = d.get('binding', 0) & 0xFFFF
        return [w32(d.get('set', 0) | ((bd & 0xFF) << 8) |
                    (d.get('builtin', 0xFF) << 16) |
                    (d.get('flags', 0) << 24)),
                w32(d.get('aux1', 0) | ((bd >> 8) << 8))]

    def var_words(self, iid):
        v = self.vars.get(iid)
        if v is None:
            return [0, 0]
        # w0 = {flags[3:0], builtin[7:0], binding[7:0], set[7:0],
        #       storage[3:0]} — RTL packs de_rdata[27:24] (flags[3:0])
        # at bits 31:28; flag bits 4..7 are not carried into the row.
        return [w32(v['storage'] | (v['set'] << 4) | (v['binding'] << 12) |
                    (v['builtin'] << 20) | ((v['flags'] & 0xF) << 28)),
                w32(v['off'] | (v['type_id'] << 16))]

    def regmap_word(self, iid):
        r = self.regmap.get(iid)
        if r is None:
            return 0
        # {tag[31:30], aux[29:26], type_id[25:16], idx[15:0]}
        return w32((r[0] << 30) | ((r[3] & 0xF) << 26) |
                   ((r[2] & 0x3FF) << 16) | (r[1] & 0xFFFF))

    def init_words(self, i):
        idx, sc, bi, st, bd, off, fl = self.init[i]
        return [w32(idx | (sc << 16) | ((bi & 0xFF) << 20) |
                    ((fl & 0xF) << 28)),
                w32(st | ((bd & 0xFF) << 8) | (off << 16)),
                w32((bd >> 8) & 0xFF)]

    def block_word(self, iid):
        return w32(self.labels.get(iid, 0) | (0x8000 if iid in
                                              self.labels else 0))

    def phi_words(self, rid):
        """phi row for result id `rid` (§7c): word0 = pair count,
        word k (1..PHI_MAXPAIRS) = {parent[31:16], value[15:0]}."""
        pr = None
        for (r2, pairs) in self.phis:
            if r2 == rid:
                pr = pairs
        if pr is None:
            return [0] * PHI_WORDS
        out = [w32(len(pr))]
        for k in range(PHI_MAXPAIRS):
            if k < len(pr):
                v, p = pr[k]
                out.append(w32((v & 0xFFFF) | ((p & 0xFFFF) << 16)))
            else:
                out.append(0)
        return out

    def entry_words(self):
        # graphics stages have no LocalSize: lx=ly=lz=1 and the
        # execution model + Location masks ride the entry record's
        # spare half-words (w2[31:16] = {out,in}_mask, w3[31:28] = em)
        lx, ly, lz = self.localsize if self.em == EM['GLCOMPUTE'] \
            else (1, 1, 1)
        # entry local-size bytes store value-1 so a legal 256 fits in
        # 8 bits (shmod packs lx-1, shwave decodes +1); graphics
        # stages store 0 which decodes back to the (1,1,1) they mean.
        slx, sly, slz = ((lx - 1, ly - 1, lz - 1)
                         if self.em == EM['GLCOMPUTE'] else (0, 0, 0))
        # G3a-i FS sideband: w3[27] = fs_late (kills or FragDepth → the
        # rasterizer defers the depth test), w3[26] = writes FragDepth
        # (shmod en_wdata packs {em[31:28], late[27], fdepth[26],
        # pad[25:16], slab[15:0]}); w3[24] = fs_bary (BaryCoordKHR /
        # BaryCoordNoPerspKHR declared → the rasterizer emits the 24 B
        # barycentric payload at FS-in record +144)
        fs_late = 1 if (self.wr_fdepth or self.has_kill) else 0
        return [w32((self.entry_off & 0xFFFF) | (self.n_regs << 16)),
                w32(slx | (sly << 8) | (slz << 16) |
                    (len(self.init) << 24)),
                w32(self.scratch | (self.in_mask << 16) |
                    (self.out_mask << 24)),
                w32(self.slab | ((self.fs_bary != 0) << 24)
                    | (fs_late << 27) | (self.wr_fdepth << 26)
                    | (self.pixel_ordered << 25)
                    | (self.em << 28))]

    def emit_tab(self, path):
        """flat list of (table, addr, word) triples the TB compares."""
        lines = []
        for iid in range(SHADER_IDS):
            for j, v in enumerate(self.type_words(iid)):
                lines.append('T %d %d %08x' % (iid, j, v))
            for j, v in enumerate(self.const_tab(iid)):
                lines.append('C %d %d %08x' % (iid, j, v))
            for j, v in enumerate(self.decor_words(iid)):
                lines.append('D %d %d %08x' % (iid, j, v))
            for j, v in enumerate(self.var_words(iid)):
                lines.append('V %d %d %08x' % (iid, j, v))
            lines.append('R %d 0 %08x' % (iid, self.regmap_word(iid)))
            lines.append('B %d 0 %08x' % (iid, self.block_word(iid)))
            for j, v in enumerate(self.phi_words(iid)):
                lines.append('P %d %d %08x' % (iid, j, v))
        for i in range(len(self.members)):
            for j, v in enumerate(self.member_words(i)):
                lines.append('M %d %d %08x' % (i, j, v))
        # G3a-i function table: F <fid> 0 = the function row keyed by
        # function id {nparams[31:28], param-table base[27:16],
        # OpFunction word off[15:0]} — the table base is the function
        # ordinal * MAX_PARAMS (shmod's fn_pb).  Q <pbase+ord> 0 =
        # param row {4'h0, value-rows[11:8], first RF row[7:0]}.
        for fi, fid in enumerate(self.forder):
            f = self.funcs[fid]
            pbase = fi * MAX_PARAMS
            lines.append('F %d 0 %08x' %
                         (fid, w32((len(f['params']) << 28) |
                                   (pbase << 16) | f['off'])))
            # param row {value rows[RI+3:RI], rf index[RI-1:0]},
            # RI = log2(SHADER_REGS) — shmod dw_pt_w_q / shwave W_FN3
            ri = SHADER_REGS.bit_length() - 1
            for p, (pid, pt) in enumerate(f['params']):
                lines.append('Q %d 0 %08x' %
                             (pbase + p,
                              w32((self.reg_rows(pt) << ri) |
                                  (self.regmap[pid][1] &
                                   (SHADER_REGS - 1)))))
        for i in range(len(self.init)):
            for j, v in enumerate(self.init_words(i)):
                lines.append('I %d %d %08x' % (i, j, v))
        for j, v in enumerate(self.entry_words()):
            lines.append('E 0 %d %08x' % (j, v))
        with open(path, 'w', newline='') as f:
            f.write('\n'.join(lines) + '\n')


def read_spv(path):
    data = open(path, 'rb').read()
    return list(struct.unpack('<%dI' % (len(data) // 4), data))


def main():
    args = sys.argv[1:]
    emit = None
    if '--emit-tab' in args:
        i = args.index('--emit-tab')
        emit = args[i + 1]
        del args[i:i + 2]
    info = '--info' in args
    sc = Scanner(read_spv(args[0]))
    try:
        sc.scan()
        fault = (0, 0, 0)
    except Fault as f:
        fault = (f.code, f.opcode, f.word)
    if info or True:
        print('fault=%s(%d) opcode=%d word=%d' %
              (FAULT_NAME[fault[0]], fault[0], fault[1], fault[2]))
        print('entry=%s localsize=%s scratch=%d slab=%d regs=%d '
              'consts=%d vars=%d members=%d' %
              (sc.entry_words()[0] if sc.entry else None,
               sc.localsize, sc.scratch, sc.slab, sc.n_regs,
               sc.n_consts, len(sc.vars), len(sc.members)))
    if emit and fault[0] == 0:
        sc.emit_tab(emit)
    return fault[0]


if __name__ == '__main__':
    sys.exit(0 if main() == 0 else 1)
