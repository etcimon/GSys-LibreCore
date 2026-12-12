// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//! Separated Venus transport/protocol plane (VENUS_WIRE / VENUS_VULKAN_JOIN).
//! Keeps Venus command-stream framing, reply-stream accounting, and ring sequence
//! verification strictly decoupled from the Vulkan 1.4 execution engine in vk_ffi.rs.

#![allow(dead_code)]
pub const PLANE_VENUS_WIRE: u8 = 0;
pub const PLANE_VULKAN_CORE: u8 = 1;
pub const PLANE_VENUS_VULKAN_JOIN: u8 = 2;

/// Evaluate Venus wire framing kernel (EK_VENUS_WIRE_FRAME = 0), matching SV verbatim.
pub fn eval_venus_wire_frame(plane: u8, args: [u32; 4]) -> [u32; 8] {
    let [a0, a1, a2, a3] = args;
    let cmd_op = a0 & 0xFFFF;
    let cmd_words = (a1 & 0x3FF) + 2;
    let flags = a2 & 0xFF;
    let hdr = (cmd_op & 0xFFFF) | ((flags & 0xFF) << 16) | ((cmd_words & 0xFF) << 24);
    let reply_words = if (flags & 1) != 0 { cmd_words } else { 0 };
    let seq_next = a3.wrapping_add(1);
    [
        hdr,
        cmd_words,
        reply_words,
        seq_next,
        hdr ^ a3.wrapping_mul(0x9E37_79B1),
        cmd_op.wrapping_add(reply_words),
        plane as u32,
        0x564E_5553, // "VNUS"
    ]
}

/// Encode a canonical 8-word Venus command packet for wire-boundary round-trip checks.
pub fn encode_venus_packet(cmd_op: u16, flags: u8, payload: &[u32; 4]) -> [u32; 6] {
    let words: u32 = 6;
    let hdr = (cmd_op as u32) | ((flags as u32) << 16) | (words << 24);
    let mut chk = hdr;
    for &p in payload {
        chk = chk.rotate_left(5) ^ p.wrapping_mul(0x9E37_79B1);
    }
    [hdr, payload[0], payload[1], payload[2], payload[3], chk]
}

pub fn verify_venus_packet(pkt: &[u32; 6]) -> bool {
    let mut chk = pkt[0];
    for &p in &pkt[1..5] {
        chk = chk.rotate_left(5) ^ p.wrapping_mul(0x9E37_79B1);
    }
    chk == pkt[5] && ((pkt[0] >> 24) == 6)
}
