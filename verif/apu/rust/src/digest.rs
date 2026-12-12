// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//! Canonical 64-byte outcome record & FNV-1a-64 digest matching verif/apu/sv/g6lc_apu_cts_pkg.sv
//! bit-for-bit across all 31 CTS-0..CTS-5 subgroups (1,290 isolated tests).

pub const FNV1A_OFFSET: u64 = 0xCBF2_9CE4_8422_2325;
pub const FNV1A_PRIME: u64 = 0x0000_0100_0000_01B3;

#[inline]
pub fn fnv1a_bytes(mut h: u64, data: &[u8]) -> u64 {
    for &b in data {
        h ^= b as u64;
        h = h.wrapping_mul(FNV1A_PRIME);
    }
    h
}

#[inline]
pub fn fnv1a_u64_le(h: u64, v: u64) -> u64 {
    fnv1a_bytes(h, &v.to_le_bytes())
}

/// Exact 64-byte canonical outcome record shared between SV and Rust.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Outcome64 {
    pub bytes: [u8; 64],
    pub fnv1a64: u64,
    pub expected_fnv1a64: u64,
}

impl Outcome64 {
    pub fn build(
        test_id: u32,
        gate: u8,
        subgroup_id: u8,
        plane: u8,
        exec_kind: u8,
        vk_result: i32,
        status_code: u8,
        words: [u32; 8],
        expected_fnv1a64: u64,
    ) -> Self {
        let meta: u32 = ((gate as u32) << 24)
            | ((subgroup_id as u32) << 16)
            | ((plane as u32) << 8)
            | (exec_kind as u32);
        let mut bytes = [0u8; 64];
        bytes[0..4].copy_from_slice(&test_id.to_le_bytes());
        bytes[4..8].copy_from_slice(&meta.to_le_bytes());
        bytes[8..12].copy_from_slice(&(vk_result as u32).to_le_bytes());
        bytes[12..16].copy_from_slice(&(status_code as u32).to_le_bytes());
        for i in 0..8 {
            let off = 16 + i * 4;
            bytes[off..off + 4].copy_from_slice(&words[i].to_le_bytes());
        }
        let fnv1a64 = fnv1a_bytes(FNV1A_OFFSET, &bytes[0..48]);
        bytes[48..56].copy_from_slice(&fnv1a64.to_le_bytes());
        bytes[56..64].copy_from_slice(&expected_fnv1a64.to_le_bytes());
        Self {
            bytes,
            fnv1a64,
            expected_fnv1a64,
        }
    }

    pub fn matches(&self) -> bool {
        self.fnv1a64 == self.expected_fnv1a64
    }
}
