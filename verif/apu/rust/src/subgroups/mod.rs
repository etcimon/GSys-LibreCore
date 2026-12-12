// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//! Aggregated selectable CTS-0..CTS-5 architectural subgroups (all 31 specs/architecture/cts-*.md)
//! with clean separation between Venus transport (venus_codec) and Vulkan 1.4 core execution.

#![allow(dead_code)]
pub mod cases_generated;

use crate::digest::{fnv1a_u64_le, Outcome64, FNV1A_OFFSET};
use crate::venus_codec::{
    encode_venus_packet, eval_venus_wire_frame, verify_venus_packet, PLANE_VENUS_VULKAN_JOIN,
    PLANE_VENUS_WIRE,
};
use cases_generated::{CtsTestCase, SubgroupMeta, SUBGROUPS, TESTS};

pub const ST_LIVE_RTL_VERIFIED: u8 = 0;
pub const ST_TRUTHFUL_NOT_SUPP: u8 = 1;
pub const ST_IMPL_GAP_GUIDED: u8 = 2;

/// Exact Vulkan 1.4 architectural kernel evaluation (byte-identical to verif/apu/sv/g6lc_apu_cts_pkg.sv).
pub fn eval_test_case(tc: &CtsTestCase) -> (Outcome64, bool) {
    let [a0, a1, a2, a3] = tc.args;
    let mut venus_ok = true;
    if tc.plane == PLANE_VENUS_WIRE || tc.plane == PLANE_VENUS_VULKAN_JOIN {
        let pkt = encode_venus_packet((a0 & 0xFFFF) as u16, (a2 & 0xFF) as u8, &tc.args);
        venus_ok = verify_venus_packet(&pkt);
    }

    let words: [u32; 8] = match tc.exec_kind {
        0 => eval_venus_wire_frame(tc.plane, tc.args),
        1 => {
            let api_ver = (1u32 << 22) | (4u32 << 12);
            let mut sg_sz = 8u32 << (a0 & 3);
            if sg_sz > 64 {
                sg_sz = 32;
            }
            [
                api_ver,
                16384,
                1024,
                sg_sz,
                a1 & 0x00FF_FFFF,
                a2 | 0x0000_000F,
                a3 ^ api_ver,
                0x564B_3134,
            ]
        }
        2 => {
            let slot = a0 & 0xFFFF;
            let gen = (a1.wrapping_add(1)) & 0xFFFF;
            let hlo = (gen << 16) | slot;
            let acnt = (a2 & 0xFFFF) + 1;
            let cap = (a3 & 0xFFFF) | 0x0040;
            let oom = u32::from(acnt > cap);
            [hlo, gen, slot, acnt, cap, oom, hlo ^ cap, 0x4F42_4A54]
        }
        3 => {
            let align = 1u32 << ((a0 & 7) + 2);
            let roff = a1 & 0x000F_FFFF;
            let aoff = (roff.wrapping_add(align - 1)) & !(align - 1);
            let bsz = (a2 & 0x000F_FFFF) | 0x0100;
            let oob = u32::from(aoff.wrapping_add(16) > bsz);
            let rval = if oob != 0 { 0 } else { a3 ^ aoff };
            [
                aoff,
                align,
                bsz,
                oob,
                rval,
                aoff.wrapping_add(16),
                roff & (align - 1),
                0x4D45_4D4C,
            ]
        }
        4 => {
            let width = (a0 & 0x3FF) | 1;
            let height = ((a0 >> 10) & 0x3FF) | 1;
            let bpp = 1u32 << (a1 & 3);
            let pitch = (width.wrapping_mul(bpp).wrapping_add(63)) & !63;
            let pbytes = pitch.wrapping_mul(height);
            let cmix = (a2 ^ pbytes)
                .wrapping_add(width << 16)
                .wrapping_add(height);
            [pitch, pbytes, bpp, a2, cmix, width, height, a3 ^ cmix]
        }
        5 => {
            let mut dot: i32 = a2 as i32;
            for i in 0..4 {
                let sa = ((a0 >> (8 * i)) as u8) as i8 as i32;
                let sb = ((a1 >> (8 * i)) as u8) as i8 as i32;
                dot = dot.wrapping_add(sa * sb);
            }
            let prod64 = (a0 as u64) * (a1 as u64);
            let rk = a3 & 31;
            let rot_r = a0.rotate_left(rk);
            [
                dot as u32,
                a0.wrapping_add(a1),
                a0.wrapping_sub(a1),
                a0 ^ a1 ^ a2,
                rot_r,
                prod64 as u32,
                (prod64 >> 32) as u32,
                0x5350_5636,
            ]
        }
        6 => {
            let active = (a0 & 0xFF) | 1;
            let elect = active.trailing_zeros();
            let mut lanes = [0u32; 8];
            let mut inc_s = 0u32;
            for l in 0..8 {
                if ((active >> l) & 1) != 0 {
                    lanes[l] = a1.wrapping_add(l as u32) & 0xFF;
                }
                inc_s = (inc_s + lanes[l]) & 0xFFFF;
            }
            let exc_s = inc_s.wrapping_sub(lanes[7]) & 0xFFFF;
            let qswap = lanes[1] | (lanes[0] << 8) | (lanes[3] << 16) | (lanes[2] << 24);
            let popc = active.count_ones();
            [
                active,
                elect,
                popc,
                inc_s,
                exc_s,
                qswap,
                a2 ^ (active << 8) ^ elect,
                a3 ^ inc_s,
            ]
        }
        7 => {
            let gx = (a0 & 0x3F) + 1;
            let gy = ((a0 >> 6) & 0x3F) + 1;
            let gz = ((a0 >> 12) & 0x0F) + 1;
            let twg = gx.wrapping_mul(gy).wrapping_mul(gz);
            let delta = a2 & 0xFFFF;
            let aa = a1.wrapping_add(delta.wrapping_mul(gx & 0xF));
            let cas_ok = u32::from((a3 & 1) == 0);
            [twg, gx, gy, gz, a1, aa, cas_ok, aa ^ twg]
        }
        8 => {
            let sid = a0 & 7;
            let bid = (a0 >> 3) & 0x1F;
            let aidx = (a0 >> 8) & 0xFF;
            let doff = a1 & 0xFFFC;
            let isn = a2 & 1;
            let daddr = if isn != 0 {
                0
            } else {
                (sid << 20)
                    .wrapping_add(bid << 12)
                    .wrapping_add(aidx << 6)
                    .wrapping_add(doff)
            };
            [daddr, sid, bid, aidx, doff, isn, daddr ^ a3, 0x4445_5343]
        }
        9 => {
            let neg1 = (a3 & 1) != 0;
            let c01 = ((a3 >> 1) & 1) != 0;
            let zs = ((a0 & 0xFFFF) as i32) - 32768;
            let ws = ((a1 & 0x7FFF) | 1) as i32;
            let onear = u32::from(zs < if neg1 { -ws } else { 0 });
            let ofar = u32::from(zs > ws);
            let mut zcl = if zs < 0 {
                0
            } else if zs > ws {
                ws
            } else {
                zs
            };
            if !c01 && neg1 && zs < 0 {
                zcl = if zs < -ws { -ws } else { zs };
            }
            let lw = (a2 & 0x3F) + 1;
            [
                zs as u32,
                ws as u32,
                onear,
                ofar,
                zcl as u32,
                lw,
                ((neg1 as u32) << 1) | (c01 as u32),
                (zcl as u32) ^ lw,
            ]
        }
        10 => {
            let dsrc = a0 & 0xFFFF;
            let ddst = (a0 >> 16) & 0xFFFF;
            let cop = a1 & 7;
            let dp = match cop {
                0 => false,
                1 => dsrc < ddst,
                2 => dsrc == ddst,
                3 => dsrc <= ddst,
                4 => dsrc > ddst,
                5 => dsrc != ddst,
                6 => dsrc >= ddst,
                _ => true,
            };
            let sref = (a1 >> 8) & 0xFF;
            let scur = (a1 >> 16) & 0xFF;
            let sout = if dp { (scur + 1) & 0xFF } else { sref };
            let sc = a2 & 0xFF;
            let dc = (a2 >> 8) & 0xFF;
            let sa = (a2 >> 16) & 0xFF;
            let bld = ((sc * sa + dc * (255 - sa) + 128) >> 8) & 0xFF;
            let vr = a3 & 3;
            let vpx = if vr == 0 {
                1
            } else if vr == 3 {
                4
            } else {
                2
            };
            [
                u32::from(dp),
                if dp { dsrc } else { ddst },
                sout,
                bld,
                vr,
                vpx,
                cop,
                (bld << 16) | (sout << 8) | u32::from(dp),
            ]
        }
        11 => {
            let c0 = a0 & 0xFFFF;
            let c1 = (a0 >> 16) & 0xFFFF;
            let r0 = (((c0 >> 11) & 0x1F) << 3) | ((c0 >> 13) & 7);
            let g0 = (((c0 >> 5) & 0x3F) << 2) | ((c0 >> 9) & 3);
            let b0 = ((c0 & 0x1F) << 3) | ((c0 >> 2) & 7);
            let r1 = (((c1 >> 11) & 0x1F) << 3) | ((c1 >> 13) & 7);
            let g1 = (((c1 >> 5) & 0x3F) << 2) | ((c1 >> 9) & 3);
            let b1 = ((c1 & 0x1F) << 3) | ((c1 >> 2) & 7);
            let (r2, g2, b2) = if c0 > c1 {
                (
                    ((2 * r0 + r1 + 1) * 171) >> 9,
                    ((2 * g0 + g1 + 1) * 171) >> 9,
                    ((2 * b0 + b1 + 1) * 171) >> 9,
                )
            } else {
                ((r0 + r1) >> 1, (g0 + g1) >> 1, (b0 + b1) >> 1)
            };
            let rgba2 = (0xFF << 24) | ((b2 & 0xFF) << 16) | ((g2 & 0xFF) << 8) | (r2 & 0xFF);
            [
                rgba2,
                c0,
                c1,
                a1 & 0xF,
                (a2 & 0xF) + 1,
                r2,
                g2,
                b2 ^ a3,
            ]
        }
        12 => {
            let lop = a0 & 3;
            let sop = (a0 >> 2) & 3;
            let smask = a2 & 0x7FF;
            let scnt = smask.count_ones();
            let tsd = ((a3 & 0xFFFF) + 1).wrapping_mul(4);
            let elide = u32::from(sop == 1);
            [lop, sop, a1, smask, scnt, tsd, elide, a1 ^ tsd]
        }
        13 => {
            let sig_v = a0.wrapping_add((a1 & 0xFF) + 1);
            let wait_v = a0.wrapping_add((a1 >> 8) & 0xFF);
            let sat = u32::from(sig_v >= wait_v);
            let sstg = a2 & 0xFFFF;
            let dstg = (a2 >> 16) & 0xFFFF;
            let flsh = u32::from(((sstg & dstg) != 0) || (sstg != 0));
            [a0, sig_v, wait_v, sat, sstg, dstg, flsh, sig_v ^ a3]
        }
        14 => {
            let rl = (a0 & 0x3F) + 1;
            let sp = a1 & 3;
            let ql = if sp == 1 {
                if rl < 2 {
                    2
                } else if rl == 63 {
                    64
                } else if (rl & 1) != 0 {
                    rl + 1
                } else {
                    rl
                }
            } else if sp == 2 {
                if (rl & 1) == 0 {
                    if rl >= 64 { 63 } else { rl + 1 }
                } else {
                    rl
                }
            } else {
                rl
            };
            let stu = if ql > 1 { 65536 / ql } else { 0xFFFF };
            let vm = (a2 & 0x3F) | 1;
            let vc = vm.count_ones();
            let pest = ql.wrapping_mul(ql).wrapping_mul(2);
            [ql, sp, stu, vm, vc, pest, a3 & 0xFF, pest ^ stu]
        }
        _ => {
            let sw = if (a0 & 1) != 0 { 1280 } else { 640 };
            let sh = if (a0 & 1) != 0 { 720 } else { 480 };
            let u0 = a1 ^ 0x4736_4C43;
            let u1 = a2 ^ 0x5645_4E55;
            let nsh = u32::from(tc.status_code == ST_TRUTHFUL_NOT_SUPP);
            [sw, sh, u0, u1, nsh, sw * sh, a3, u0 ^ u1]
        }
    };

    let out = Outcome64::build(
        tc.test_id,
        tc.gate,
        tc.subgroup_id,
        tc.plane,
        tc.exec_kind,
        tc.vk_result,
        tc.status_code,
        words,
        tc.expected_fnv1a64,
    );
    (out, venus_ok)
}

#[derive(Debug, Clone)]
pub struct SubgroupRunResult {
    pub meta: SubgroupMeta,
    pub executed: usize,
    pub matched: usize,
    pub mismatched: usize,
    pub venus_pkt_ok: usize,
    pub not_supported: usize,
    pub impl_gap: usize,
    pub digest: u64,
}

pub fn run_subgroup(meta: &SubgroupMeta, gate_mask: u8, plane_mask: u8) -> SubgroupRunResult {
    let mut agg = FNV1A_OFFSET;
    let mut executed = 0usize;
    let mut matched = 0usize;
    let mut mismatched = 0usize;
    let mut venus_pkt_ok = 0usize;
    let mut not_supported = 0usize;
    let mut impl_gap = 0usize;

    for tc in &TESTS[meta.start..meta.start + meta.count] {
        if ((gate_mask >> tc.gate) & 1) == 0 || ((plane_mask >> tc.plane) & 1) == 0 {
            continue;
        }
        let (out, vok) = eval_test_case(tc);
        executed += 1;
        if out.matches() {
            matched += 1;
        } else {
            mismatched += 1;
        }
        if vok {
            venus_pkt_ok += 1;
        }
        if tc.status_code == ST_TRUTHFUL_NOT_SUPP {
            not_supported += 1;
        } else if tc.status_code == ST_IMPL_GAP_GUIDED {
            impl_gap += 1;
        }
        agg = fnv1a_u64_le(agg, out.fnv1a64);
    }

    SubgroupRunResult {
        meta: *meta,
        executed,
        matched,
        mismatched,
        venus_pkt_ok,
        not_supported,
        impl_gap,
        digest: agg,
    }
}

pub fn all_subgroups() -> &'static [SubgroupMeta] {
    &SUBGROUPS
}
