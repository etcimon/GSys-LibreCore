// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Subgroup oracle. The lane order is LocalInvocationIndex.
use std::io::{self, BufRead};

fn main() {
    for line in io::stdin().lock().lines() {
        let line = line.unwrap();
        let mut fields = line.split_whitespace();
        let name = fields.next().unwrap();
        if name == "fs_ordered" || name == "fs_interlock" {
            let mask: u64 = fields.next().unwrap().parse().unwrap();
            let mut words = [0u32; 68];
            for i in 0..64 {
                let discard = name == "fs_ordered" && matches!(i % 8, 2 | 5);
                if mask >> i & 1 == 0 && !discard {
                    let pixel = i % 4;
                    words[4 + i] = words[pixel];
                    words[pixel] = words[pixel].wrapping_mul(33).wrapping_add(i as u32 + 1);
                }
            }
            for word in words {
                print!("{word} ");
            }
            println!();
            continue;
        }
        if name == "fs_helper_quad" {
            let mask: u64 = fields.next().unwrap().parse().unwrap();
            let helper = |i: usize| (mask >> i) & 1 != 0 || i % 4 == 1;
            let mut words = [0u32; 82];
            for i in 0..40 {
                if (mask >> i) & 1 == 0 {
                    words[0] += 1;
                    words[2 + i] = i as u32 + 1;
                }
                if !helper(i) {
                    words[1] += 1;
                    words[42 + i] = 2 + helper(i ^ 1) as u32;
                }
            }
            for word in words {
                print!("{word} ");
            }
            println!();
            continue;
        }
        if name == "sg_loop" {
            let a: Vec<u32> = fields.map(|s| s.parse().unwrap()).collect();
            for bit in [1, 2, 4] {
                let mut mask = 0u32;
                let mut sum = 0u32;
                for (lane, value) in a.iter().enumerate() {
                    if value & bit != 0 {
                        mask |= 1 << lane;
                        sum += lane as u32 + bit;
                    }
                }
                for value in &a {
                    print!("{} ", if value & bit != 0 { (sum << 8) | mask } else { 0 });
                }
            }
            println!();
            continue;
        }
        if name == "quad" {
            let a: Vec<u32> = fields.map(|s| s.parse().unwrap()).collect();
            for field in 0..13 {
                for i in 0..a.len() {
                    let base = i / 4 * 4;
                    let quad = &a[base..base + 4];
                    let value = match field {
                        0..=3 => quad[field],
                        4..=6 => a[i ^ (field - 3)],
                        7..=10 => {
                            let size = 1 << (field - 7);
                            a[i / size * size + (i + 13) % size]
                        }
                        11 => quad.iter().all(|&x| x != 0) as u32,
                        12 => quad.iter().any(|&x| x != 0) as u32,
                        _ => unreachable!(),
                    };
                    print!("{value} ");
                }
            }
            println!();
            continue;
        }
        if name == "scan" {
            let a: Vec<u32> = fields.map(|s| s.parse().unwrap()).collect();
            for field in 0..13 {
                for i in 0..a.len() {
                    let cluster = |size: usize| {
                        let start = i / size * size;
                        &a[start..(start + size).min(a.len())]
                    };
                    let value = match field {
                        0..=3 => cluster(1 << field).iter().sum(),
                        4 => a[..i].iter().fold(u32::MAX, |x, y| x & y),
                        5 => a[..=i].iter().fold(0, |x, y| x | y),
                        6 => cluster(4).iter().fold(0, |x, y| x ^ y),
                        7 => a[..i].iter().all(|&x| x != 0) as u32,
                        8 => a[..=i].iter().any(|&x| x != 0) as u32,
                        9 => (a.iter().filter(|&&x| x != 0).count() % 2) as u32,
                        10 => (a[..=i].iter().sum::<u32>() as f32).to_bits(),
                        11 => (a[..i].iter().sum::<u32>() as f32).to_bits(),
                        12 => (*cluster(2).iter().max().unwrap() as f32).to_bits(),
                        _ => unreachable!(),
                    };
                    print!("{value} ");
                }
            }
            println!();
            continue;
        }
        if name == "ballot" {
            let a: Vec<u32> = fields.map(|s| s.parse().unwrap()).collect();
            let mask = a.iter().enumerate().fold(0u32, |m, (i, &v)| m | ((v != 0) as u32) << i);
            assert_ne!(mask, 0);
            for field in 0..13 {
                for (i, &v) in a.iter().enumerate() {
                    let before = (mask & ((1 << i) - 1)).count_ones();
                    let value = match field {
                        0 => (i == 0) as u32,
                        1 => a.iter().all(|&x| x != 0) as u32,
                        2 => a.iter().any(|&x| x != 0) as u32,
                        3 => a.iter().all(|&x| x == v) as u32,
                        4 => mask,
                        5 => (v != 0) as u32,
                        6 => (mask >> 2) & 1,
                        7 => mask.count_ones(),
                        8 => before + (v != 0) as u32,
                        9 => before,
                        10 => mask.trailing_zeros(),
                        11 => 31 - mask.leading_zeros(),
                        12 => 0,
                        _ => unreachable!(),
                    };
                    print!("{value} ");
                }
            }
            println!();
            continue;
        }
        let width = if name.starts_with("sg_i8_") { 8 } else { 16 };
        let signed = |x: u32| ((x << (32 - width)) as i32) >> (32 - width);
        let a: [i32; 8] = std::array::from_fn(|_| signed(fields.next().unwrap().parse().unwrap()));
        assert!(fields.next().is_none());
        let op = name.split('_').nth(2).unwrap();
        for lane in 0..8 {
            let v = match op {
                "add" => signed(a.iter().sum::<i32>() as u32),
                "smin" => *a.iter().min().unwrap(),
                "smax" => *a.iter().max().unwrap(),
                "bfirst" => a[0],
                "bcast" => a[5],
                "rot" => a[(lane + 3) % 8],
                "shuf" => a[3],
                "shufxor" => a[lane ^ 3],
                // Out-of-wave results are unspecified by SPIR-V. Check the
                // LibreCore policy of preserving that lane's original value.
                "shup" => a[if lane >= 3 { lane - 3 } else { lane }],
                "shdown" => a.get(lane + 3).copied().unwrap_or(a[lane]),
                _ => panic!("unknown subgroup case: {name}"),
            };
            print!("{} ", v as u32);
        }
        println!();
    }
}
