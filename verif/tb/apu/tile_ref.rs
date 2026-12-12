// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Pixel-space oracle: no knowledge of the RTL's parity banks or init masks.
fn main() {
    let clear = 0x10203040u32;
    println!("0 0 0 0 {clear:x} 0");
    let mut pixels = [[clear; 256]; 8];
    for mrt in 0..8 {
        for origin in (0..256).filter(|p| p & 0x11 == 0) {
            let rate = (origin / 2 + mrt) % 4;
            for lane in 0..=3 {
                if lane & rate != 0 || (lane == 3 && origin & 4 == 0) {
                    continue;
                }
                let p = origin + (lane & 1) + (lane >> 1) * 16;
                let data = ((256 * mrt + p + 1) as u32).wrapping_mul(0x9e3779b9);
                println!("1 {p:x} {mrt:x} {rate:x} {data:x} 0");
                for dy in 0..=rate >> 1 {
                    for dx in 0..=rate & 1 {
                        pixels[mrt][p + dx + 16 * dy] = data;
                    }
                }
            }
        }
    }
    for (mrt, image) in pixels.iter().enumerate() {
        for (p, value) in image.iter().enumerate() {
            println!("2 {p:x} {mrt:x} 0 0 {value:x}");
            if p & 0x11 == 0 {
                let mut avg = 0;
                for shift in [0, 8, 16, 24] {
                    let sum: u32 = [0, 1, 16, 17].iter()
                        .map(|d| (image[p + d] >> shift) & 255).sum();
                    avg |= ((sum + 2) / 4) << shift;
                }
                println!("3 {p:x} {mrt:x} 0 0 {avg:x}");
            }
        }
    }
}
