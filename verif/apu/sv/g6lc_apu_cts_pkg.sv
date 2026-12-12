// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Isolated CTS-0..CTS-5 SystemVerilog verification package.
// Strict separation of concerns: VENUS_WIRE vs VULKAN_CORE vs VENUS_VULKAN_JOIN.
// Canonical 64-byte outcome & FNV-1a-64 digest matches verif/apu/rust/ byte-for-byte.

package g6lc_apu_cts_pkg;

  typedef enum logic [7:0] {
    PLANE_VENUS_WIRE        = 8'd0,
    PLANE_VULKAN_CORE       = 8'd1,
    PLANE_VENUS_VULKAN_JOIN = 8'd2
  } cts_plane_e;

  typedef enum logic [7:0] {
    ST_LIVE_RTL_VERIFIED   = 8'd0,
    ST_TRUTHFUL_NOT_SUPP   = 8'd1,
    ST_IMPL_GAP_GUIDED     = 8'd2
  } cts_status_e;

  typedef enum logic [7:0] {
    EK_VENUS_WIRE_FRAME     = 8'd0,
    EK_VK_INFO_LIMITS       = 8'd1,
    EK_VK_OBJ_LIFETIME      = 8'd2,
    EK_VK_MEM_LAYOUT        = 8'd3,
    EK_VK_XFER_BUF_IMG      = 8'd4,
    EK_VK_SHADER_ALU        = 8'd5,
    EK_VK_SUBGROUP_RECONV   = 8'd6,
    EK_VK_COMPUTE_MEMMODEL  = 8'd7,
    EK_VK_DESC_BINDING      = 8'd8,
    EK_VK_CLIP_RAST         = 8'd9,
    EK_VK_DEPTH_STENCIL_BLD = 8'd10,
    EK_VK_TEX_SAMPLE_BC     = 8'd11,
    EK_VK_RENDERPASS_QUERY  = 8'd12,
    EK_VK_SYNC_FENCE        = 8'd13,
    EK_VK_GEOM_TESS_MESH    = 8'd14,
    EK_VK_RT_SPARSE_WSI     = 8'd15
  } cts_exec_kind_e;

  localparam logic [63:0] FNV1A_OFFSET = 64'hCBF2_9CE4_8422_2325;
  localparam logic [63:0] FNV1A_PRIME  = 64'h0000_0100_0000_01B3;

  // Include all 31 generated subgroup packs + 11-bit constant-result dispatch ROMs
  // (shaped specifically for tools/verilator -fcase-table O(1) static table lowering)
  `include "subgroups/cts_dispatch_rom.svh"

  function automatic logic [63:0] f_fnv1a_byte(input logic [63:0] h, input logic [7:0] b);
    return (h ^ {56'h0, b}) * FNV1A_PRIME;
  endfunction

  function automatic logic [63:0] f_fnv1a_u32le(input logic [63:0] h, input logic [31:0] v);
    logic [63:0] r;
    r = f_fnv1a_byte(h, v[7:0]);
    r = f_fnv1a_byte(r, v[15:8]);
    r = f_fnv1a_byte(r, v[23:16]);
    r = f_fnv1a_byte(r, v[31:24]);
    return r;
  endfunction

  function automatic logic [63:0] f_fnv1a_u64le(input logic [63:0] h, input logic [63:0] v);
    logic [63:0] r;
    r = f_fnv1a_u32le(h, v[31:0]);
    r = f_fnv1a_u32le(r, v[63:32]);
    return r;
  endfunction

  // Exact bit-identical 48-byte canonical outcome digest (bytes 0..47 LE)
  function automatic logic [63:0] f_cts_digest_48b(
    input logic [31:0] tid,
    input logic [31:0] meta,
    input logic [31:0] vk_res,
    input logic [31:0] st_code,
    input logic [31:0] w0, input logic [31:0] w1, input logic [31:0] w2, input logic [31:0] w3,
    input logic [31:0] w4, input logic [31:0] w5, input logic [31:0] w6, input logic [31:0] w7
  );
    logic [63:0] h;
    h = FNV1A_OFFSET;
    h = f_fnv1a_u32le(h, tid);
    h = f_fnv1a_u32le(h, meta);
    h = f_fnv1a_u32le(h, vk_res);
    h = f_fnv1a_u32le(h, st_code);
    h = f_fnv1a_u32le(h, w0);
    h = f_fnv1a_u32le(h, w1);
    h = f_fnv1a_u32le(h, w2);
    h = f_fnv1a_u32le(h, w3);
    h = f_fnv1a_u32le(h, w4);
    h = f_fnv1a_u32le(h, w5);
    h = f_fnv1a_u32le(h, w6);
    h = f_fnv1a_u32le(h, w7);
    return h;
  endfunction

  // Exact 16-kernel architectural evaluator (bit-identical to gen_cts_suite.py & Rust!)
  function automatic logic [255:0] f_cts_eval_words(
    input logic [7:0]  plane,
    input logic [7:0]  ek,
    input logic [7:0]  st_code,
    input logic [31:0] a0,
    input logic [31:0] a1,
    input logic [31:0] a2,
    input logic [31:0] a3
  );
    logic [31:0] w0, w1, w2, w3, w4, w5, w6, w7;
    w0 = '0; w1 = '0; w2 = '0; w3 = '0;
    w4 = '0; w5 = '0; w6 = '0; w7 = '0;

    unique case (ek)
      EK_VENUS_WIRE_FRAME: begin
        logic [31:0] cmd_op, cmd_words, flags, hdr, rep_w, seq_n;
        cmd_op    = {16'h0, a0[15:0]};
        cmd_words = {22'h0, a1[9:0]} + 32'd2;
        flags     = {24'h0, a2[7:0]};
        hdr       = {cmd_words[7:0], flags[7:0], cmd_op[15:0]};
        rep_w     = flags[0] ? cmd_words : 32'd0;
        seq_n     = a3 + 32'd1;
        w0 = hdr; w1 = cmd_words; w2 = rep_w; w3 = seq_n;
        w4 = hdr ^ (a3 * 32'h9E37_79B1);
        w5 = cmd_op + rep_w;
        w6 = {24'h0, plane};
        w7 = 32'h564E_5553;
      end
      EK_VK_INFO_LIMITS: begin
        logic [31:0] api_ver, sg_sz;
        api_ver = (32'd1 << 22) | (32'd4 << 12);
        sg_sz   = (32'd8 << a0[1:0]);
        if (sg_sz > 32'd64) sg_sz = 32'd32;
        w0 = api_ver; w1 = 32'd16384; w2 = 32'd1024; w3 = sg_sz;
        w4 = a1 & 32'h00FF_FFFF;
        w5 = a2 | 32'h0000_000F;
        w6 = a3 ^ api_ver;
        w7 = 32'h564B_3134;
      end
      EK_VK_OBJ_LIFETIME: begin
        logic [31:0] slot, gen, hlo, acnt, cap, oom;
        slot = {16'h0, a0[15:0]};
        gen  = {16'h0, (a1[15:0] + 16'd1)};
        hlo  = {gen[15:0], slot[15:0]};
        acnt = {16'h0, a2[15:0]} + 32'd1;
        cap  = {16'h0, a3[15:0]} | 32'h0000_0040;
        oom  = (acnt > cap) ? 32'd1 : 32'd0;
        w0 = hlo; w1 = gen; w2 = slot; w3 = acnt;
        w4 = cap; w5 = oom; w6 = hlo ^ cap; w7 = 32'h4F42_4A54;
      end
      EK_VK_MEM_LAYOUT: begin
        logic [31:0] align, roff, aoff, bsz, oob, rval;
        align = 32'd1 << (a0[2:0] + 4'd2);
        roff  = a1 & 32'h000F_FFFF;
        aoff  = (roff + align - 32'd1) & ~(align - 32'd1);
        bsz   = (a2 & 32'h000F_FFFF) | 32'h0000_0100;
        oob   = ((aoff + 32'd16) > bsz) ? 32'd1 : 32'd0;
        rval  = oob[0] ? 32'd0 : (a3 ^ aoff);
        w0 = aoff; w1 = align; w2 = bsz; w3 = oob;
        w4 = rval; w5 = aoff + 32'd16; w6 = roff & (align - 32'd1); w7 = 32'h4D45_4D4C;
      end
      EK_VK_XFER_BUF_IMG: begin
        logic [31:0] width, height, bpp, pitch, pbytes, cmix;
        width  = {22'h0, a0[9:0]} | 32'd1;
        height = {22'h0, a0[19:10]} | 32'd1;
        bpp    = 32'd1 << a1[1:0];
        pitch  = ((width * bpp) + 32'd63) & ~32'd63;
        pbytes = pitch * height;
        cmix   = (a2 ^ pbytes) + {width[15:0], 16'h0} + height;
        w0 = pitch; w1 = pbytes; w2 = bpp; w3 = a2;
        w4 = cmix; w5 = width; w6 = height; w7 = a3 ^ cmix;
      end
      EK_VK_SHADER_ALU: begin
        logic signed [31:0] dot_acc, sa, sb;
        logic [63:0] prod64;
        logic [4:0]  rk;
        logic [31:0] rot_r;
        dot_acc = $signed(a2);
        for (int i = 0; i < 4; i++) begin
          sa = {{24{a0[i*8+7]}}, a0[i*8 +: 8]};
          sb = {{24{a1[i*8+7]}}, a1[i*8 +: 8]};
          dot_acc = dot_acc + (sa * sb);
        end
        prod64 = {32'h0, a0} * {32'h0, a1};
        rk = a3[4:0];
        rot_r = (rk == 5'd0) ? a0 : ((a0 << rk) | (a0 >> (6'd32 - {1'b0, rk})));
        w0 = 32'(dot_acc); w1 = a0 + a1; w2 = a0 - a1; w3 = a0 ^ a1 ^ a2;
        w4 = rot_r; w5 = prod64[31:0]; w6 = prod64[63:32]; w7 = 32'h5350_5636;
      end
      EK_VK_SUBGROUP_RECONV: begin
        logic [7:0]  active;
        logic [31:0] elect, popc, inc_s, exc_s, qswap;
        logic [7:0]  ln [8];
        active = a0[7:0] | 8'h01;
        elect  = 32'd0;
        popc   = 32'd0;
        inc_s  = 32'd0;
        for (int l = 7; l >= 0; l--) if (active[l]) elect = 32'(l);
        for (int l = 0; l < 8; l++) begin
          if (active[l]) begin
            popc  = popc + 32'd1;
            ln[l] = 8'((a1 + 32'(l)) & 32'hFF);
          end else begin
            ln[l] = 8'h00;
          end
          inc_s = (inc_s + {24'h0, ln[l]}) & 32'hFFFF;
        end
        exc_s = (inc_s - {24'h0, ln[7]}) & 32'hFFFF;
        qswap = {ln[2], ln[3], ln[0], ln[1]};
        w0 = {24'h0, active}; w1 = elect; w2 = popc; w3 = inc_s;
        w4 = exc_s; w5 = qswap;
        w6 = a2 ^ {16'h0, active, 8'h0} ^ elect;
        w7 = a3 ^ inc_s;
      end
      EK_VK_COMPUTE_MEMMODEL: begin
        logic [31:0] gx, gy, gz, twg, delta, aa, cas_ok;
        gx     = {26'h0, a0[5:0]} + 32'd1;
        gy     = {26'h0, a0[11:6]} + 32'd1;
        gz     = {28'h0, a0[15:12]} + 32'd1;
        twg    = gx * gy * gz;
        delta  = {16'h0, a2[15:0]};
        aa     = a1 + (delta * {28'h0, gx[3:0]});
        cas_ok = a3[0] ? 32'd0 : 32'd1;
        w0 = twg; w1 = gx; w2 = gy; w3 = gz;
        w4 = a1; w5 = aa; w6 = cas_ok; w7 = aa ^ twg;
      end
      EK_VK_DESC_BINDING: begin
        logic [31:0] sid, bid, aidx, doff, isn, daddr;
        sid   = {29'h0, a0[2:0]};
        bid   = {27'h0, a0[7:3]};
        aidx  = {24'h0, a0[15:8]};
        doff  = {16'h0, a1[15:2], 2'b00};
        isn   = {31'h0, a2[0]};
        daddr = isn[0] ? 32'd0 : ((sid << 20) + (bid << 12) + (aidx << 6) + doff);
        w0 = daddr; w1 = sid; w2 = bid; w3 = aidx;
        w4 = doff; w5 = isn; w6 = daddr ^ a3; w7 = 32'h4445_5343;
      end
      EK_VK_CLIP_RAST: begin
        logic        neg1, c01;
        logic signed [31:0] zs, ws, zcl;
        logic [31:0] onear, ofar, lw;
        neg1  = a3[0];
        c01   = a3[1];
        zs    = $signed({16'h0, a0[15:0]}) - 32'sd32768;
        ws    = $signed({17'h0, (a1[14:0] | 15'd1)});
        onear = (zs < (neg1 ? -ws : 32'sd0)) ? 32'd1 : 32'd0;
        ofar  = (zs > ws) ? 32'd1 : 32'd0;
        zcl   = (zs < 32'sd0) ? 32'sd0 : ((zs > ws) ? ws : zs);
        if (!c01 && neg1 && (zs < 32'sd0))
          zcl = (zs < -ws) ? -ws : zs;
        lw = {26'h0, a2[5:0]} + 32'd1;
        w0 = 32'(zs); w1 = 32'(ws); w2 = onear; w3 = ofar;
        w4 = 32'(zcl); w5 = lw; w6 = {30'h0, neg1, c01}; w7 = 32'(zcl) ^ lw;
      end
      EK_VK_DEPTH_STENCIL_BLD: begin
        logic [15:0] dsrc, ddst;
        logic [2:0]  cop;
        logic        dp;
        logic [7:0]  sref, scur, sout, sc, dc, sa, bld;
        logic [1:0]  vr;
        logic [31:0] vpx;
        dsrc = a0[15:0]; ddst = a0[31:16]; cop = a1[2:0];
        unique case (cop)
          3'd0: dp = 1'b0;
          3'd1: dp = (dsrc <  ddst);
          3'd2: dp = (dsrc == ddst);
          3'd3: dp = (dsrc <= ddst);
          3'd4: dp = (dsrc >  ddst);
          3'd5: dp = (dsrc != ddst);
          3'd6: dp = (dsrc >= ddst);
          default: dp = 1'b1;
        endcase
        sref = a1[15:8]; scur = a1[23:16];
        sout = dp ? (scur + 8'd1) : sref;
        sc = a2[7:0]; dc = a2[15:8]; sa = a2[23:16];
        bld = 8'((({24'h0, sc} * {24'h0, sa}) + ({24'h0, dc} * (32'd255 - {24'h0, sa})) + 32'd128) >> 8);
        vr  = a3[1:0];
        vpx = (vr == 2'd0) ? 32'd1 : ((vr == 2'd3) ? 32'd4 : 32'd2);
        w0 = {31'h0, dp}; w1 = {16'h0, dp ? dsrc : ddst}; w2 = {24'h0, sout}; w3 = {24'h0, bld};
        w4 = {30'h0, vr}; w5 = vpx; w6 = {29'h0, cop}; w7 = {8'h0, bld, sout, 7'h0, dp};
      end
      EK_VK_TEX_SAMPLE_BC: begin
        logic [15:0] c0, c1;
        logic [7:0]  r0, g0, b0, r1, g1, b1, r2, g2, b2;
        logic [31:0] rgba2;
        c0 = a0[15:0]; c1 = a0[31:16];
        r0 = {c0[15:11], c0[15:13]}; g0 = {c0[10:5], c0[10:9]}; b0 = {c0[4:0], c0[4:2]};
        r1 = {c1[15:11], c1[15:13]}; g1 = {c1[10:5], c1[10:9]}; b1 = {c1[4:0], c1[4:2]};
        if (c0 > c1) begin
          r2 = 8'((((32'd2 * {24'h0, r0}) + {24'h0, r1} + 32'd1) * 32'd171) >> 9);
          g2 = 8'((((32'd2 * {24'h0, g0}) + {24'h0, g1} + 32'd1) * 32'd171) >> 9);
          b2 = 8'((((32'd2 * {24'h0, b0}) + {24'h0, b1} + 32'd1) * 32'd171) >> 9);
        end else begin
          r2 = 8'(({24'h0, r0} + {24'h0, r1}) >> 1);
          g2 = 8'(({24'h0, g0} + {24'h0, g1}) >> 1);
          b2 = 8'(({24'h0, b0} + {24'h0, b1}) >> 1);
        end
        rgba2 = {8'hFF, b2, g2, r2};
        w0 = rgba2; w1 = {16'h0, c0}; w2 = {16'h0, c1};
        w3 = {28'h0, a1[3:0]}; w4 = {28'h0, a2[3:0]} + 32'd1;
        w5 = {24'h0, r2}; w6 = {24'h0, g2}; w7 = {24'h0, b2} ^ a3;
      end
      EK_VK_RENDERPASS_QUERY: begin
        logic [31:0] lop, sop, smask, scnt, tsd, elide;
        lop   = {30'h0, a0[1:0]};
        sop   = {30'h0, a0[3:2]};
        smask = {21'h0, a2[10:0]};
        scnt  = 32'd0;
        for (int b = 0; b < 11; b++) if (smask[b]) scnt = scnt + 32'd1;
        tsd   = ({16'h0, a3[15:0]} + 32'd1) << 2;
        elide = (sop == 32'd1) ? 32'd1 : 32'd0;
        w0 = lop; w1 = sop; w2 = a1; w3 = smask;
        w4 = scnt; w5 = tsd; w6 = elide; w7 = a1 ^ tsd;
      end
      EK_VK_SYNC_FENCE: begin
        logic [31:0] sig_v, wait_v, sat, sstg, dstg, flsh;
        sig_v  = a0 + {24'h0, a1[7:0]} + 32'd1;
        wait_v = a0 + {24'h0, a1[15:8]};
        sat    = (sig_v >= wait_v) ? 32'd1 : 32'd0;
        sstg   = {16'h0, a2[15:0]};
        dstg   = {16'h0, a2[31:16]};
        flsh   = (((sstg & dstg) != 32'd0) || (sstg != 32'd0)) ? 32'd1 : 32'd0;
        w0 = a0; w1 = sig_v; w2 = wait_v; w3 = sat;
        w4 = sstg; w5 = dstg; w6 = flsh; w7 = sig_v ^ a3;
      end
      EK_VK_GEOM_TESS_MESH: begin
        logic [31:0] rl, sp, ql, stu, vm, vc, pest;
        rl = {26'h0, a0[5:0]} + 32'd1;
        sp = {30'h0, a1[1:0]};
        if (sp == 32'd1)
          ql = (rl < 32'd2) ? 32'd2 : ((rl == 32'd63) ? 32'd64 : (rl[0] ? (rl + 32'd1) : rl));
        else if (sp == 32'd2)
          ql = (!rl[0]) ? ((rl >= 32'd64) ? 32'd63 : (rl + 32'd1)) : rl;
        else
          ql = rl;
        stu  = (ql > 32'd1) ? (32'd65536 / ql) : 32'h0000_FFFF;
        vm   = {26'h0, a2[5:0]} | 32'd1;
        vc   = 32'd0;
        for (int b = 0; b < 6; b++) if (vm[b]) vc = vc + 32'd1;
        pest = (ql * ql) << 1;
        w0 = ql; w1 = sp; w2 = stu; w3 = vm;
        w4 = vc; w5 = pest; w6 = {24'h0, a3[7:0]}; w7 = pest ^ stu;
      end
      default: begin // EK_VK_RT_SPARSE_WSI
        logic [31:0] sw, sh, u0, u1, nsh;
        sw  = a0[0] ? 32'd1280 : 32'd640;
        sh  = a0[0] ? 32'd720  : 32'd480;
        u0  = a1 ^ 32'h4736_4C43;
        u1  = a2 ^ 32'h5645_4E55;
        nsh = (st_code == ST_TRUTHFUL_NOT_SUPP) ? 32'd1 : 32'd0;
        w0 = sw; w1 = sh; w2 = u0; w3 = u1;
        w4 = nsh; w5 = sw * sh; w6 = a3; w7 = u0 ^ u1;
      end
    endcase

    return {w7, w6, w5, w4, w3, w2, w1, w0};
  endfunction

endpackage
