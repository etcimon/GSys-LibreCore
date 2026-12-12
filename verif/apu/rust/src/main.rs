// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//! g6lc-apu-cts-ref — Selectable per-subgroup Rust Vulkan 1.4 3D-engine reference
//! producing byte-identical 64-byte outcome digests against verif/apu/sv/.

mod digest;
mod subgroups;
mod venus_codec;
mod vk_ffi;

use digest::{fnv1a_u64_le, FNV1A_OFFSET};
use subgroups::cases_generated::{CTS_SUITE_DIGEST, CTS_TOTAL_MUSTPASS_CASES, CTS_TOTAL_TESTS, TESTS};
use subgroups::{all_subgroups, eval_test_case, run_subgroup};
use std::env;
use std::fs;
use std::process;
use std::time::Instant;

fn print_help() {
    println!(
        "g6lc-apu-cts-ref — Selectable CTS-0..CTS-5 Rust + Local Vulkan 3D Engine Reference\n\
         Usage:\n\
           --list                   List all 31 architectural subgroups (CTS-0..CTS-5)\n\
           --subgroup <id|slug>     Run only the selected subgroup (repeatable)\n\
           --gate <0..5>            Filter to a specific CTS gate (repeatable)\n\
           --plane <venus|vulkan|join|all>  Separation-of-concerns plane filter\n\
           --compare-sv <json>      Cross-check byte-identical digests vs SV JSON output\n\
           --dump-json <path>       Write machine-readable JSON results\n\
           --no-vk-probe            Skip live host Vulkan 3D engine hardware probe"
    );
}

fn extract_json_str(content: &str, key: &str) -> Option<String> {
    let needle = format!("\"{}\":", key);
    let pos = content.find(&needle)?;
    let rest = &content[pos + needle.len()..];
    let q1 = rest.find('"')?;
    let rest2 = &rest[q1 + 1..];
    let q2 = rest2.find('"')?;
    Some(rest2[..q2].to_string())
}

fn main() {
    let args: Vec<String> = env::args().collect();
    let mut selected_sgs: Vec<String> = Vec::new();
    let mut gate_mask: u8 = 0;
    let mut plane_mask: u8 = 0x07;
    let mut dump_json: Option<String> = None;
    let mut compare_sv: Option<String> = None;
    let mut list_only = false;
    let mut vk_probe = true;

    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "-h" | "--help" => {
                print_help();
                return;
            }
            "--list" => list_only = true,
            "--no-vk-probe" => vk_probe = false,
            "--subgroup" if i + 1 < args.len() => {
                i += 1;
                selected_sgs.push(args[i].clone());
            }
            "--gate" if i + 1 < args.len() => {
                i += 1;
                let g: u8 = args[i].trim_start_matches("CTS-").parse().unwrap_or(0);
                if g < 6 {
                    gate_mask |= 1u8 << g;
                }
            }
            "--plane" if i + 1 < args.len() => {
                i += 1;
                plane_mask = match args[i].as_str() {
                    "venus" => 0x01,
                    "vulkan" => 0x02,
                    "join" => 0x04,
                    _ => 0x07,
                };
            }
            "--dump-json" if i + 1 < args.len() => {
                i += 1;
                dump_json = Some(args[i].clone());
            }
            "--compare-sv" if i + 1 < args.len() => {
                i += 1;
                compare_sv = Some(args[i].clone());
            }
            _ => {}
        }
        i += 1;
    }
    if gate_mask == 0 {
        gate_mask = 0x3F;
    }

    if list_only {
        println!(
            "31 CTS-0..CTS-5 Subgroups ({} isolated tests covering {} must-pass cases):",
            CTS_TOTAL_TESTS, CTS_TOTAL_MUSTPASS_CASES
        );
        for sg in all_subgroups() {
            println!(
                "  {:02} {:26} gate=CTS-{} mustpass={:9} tests={:3} rtl={:22} digest=0x{:016x}",
                sg.id, sg.slug, sg.primary_gate, sg.mustpass_cases, sg.count, sg.rtl_owner, sg.expected_digest
            );
        }
        return;
    }

    // 1. Probe and execute a real Vulkan 1.4 transaction on the local 3D engine
    let vk_rep = if vk_probe {
        vk_ffi::probe_and_verify_local_vulkan_3d((CTS_SUITE_DIGEST & 0xFFFF_FFFF) as u32)
    } else {
        vk_ffi::Local3DEngineReport {
            active: false,
            device_name: "skipped".to_string(),
            api_major: 0,
            api_minor: 0,
            api_patch: 0,
            vendor_id: 0,
            device_id: 0,
            max_image_dim_2d: 0,
            gpu_fill_copy_verified: false,
            gpu_compute_spirv_verified: false,
            gpu_graphics_rp_verified: false,
            gpu_query_pool_verified: false,
            readback_pattern: 0,
            compute_readback: 0,
            graphics_pixel: 0,
            note: "skipped by --no-vk-probe".to_string(),
        }
    };
    println!(
        "LOCAL_3D_ENGINE active={} device=\"{}\" vulkan={}.{}.{} vendor=0x{:04x} dev=0x{:04x} maxImg2D={} gpu_fill_copy={} gpu_compute_spirv={} gpu_graphics_rp={} gpu_query_pool={} pattern=0x{:08x} compute_xor=0x{:08x} gfx_px=0x{:08x}",
        vk_rep.active,
        vk_rep.device_name,
        vk_rep.api_major,
        vk_rep.api_minor,
        vk_rep.api_patch,
        vk_rep.vendor_id,
        vk_rep.device_id,
        vk_rep.max_image_dim_2d,
        vk_rep.gpu_fill_copy_verified,
        vk_rep.gpu_compute_spirv_verified,
        vk_rep.gpu_graphics_rp_verified,
        vk_rep.gpu_query_pool_verified,
        vk_rep.readback_pattern,
        vk_rep.compute_readback,
        vk_rep.graphics_pixel
    );

    // 2. Run selected architectural subgroups & compute exact global aggregate digest
    let t0 = Instant::now();
    let mut sg_results = Vec::new();
    for sg in all_subgroups() {
        let pick = selected_sgs.is_empty()
            || selected_sgs
                .iter()
                .any(|s| s == sg.slug || s == &sg.id.to_string() || s == sg.doc);
        if !pick {
            continue;
        }
        sg_results.push(run_subgroup(sg, gate_mask, plane_mask));
    }

    let mut suite_agg = FNV1A_OFFSET;
    let mut total_run = 0usize;
    let mut total_match = 0usize;
    let mut total_mis = 0usize;
    let mut total_ns = 0usize;
    let mut total_gap = 0usize;

    for r in &sg_results {
        total_run += r.executed;
        total_match += r.matched;
        total_mis += r.mismatched;
        total_ns += r.not_supported;
        total_gap += r.impl_gap;
        for tc in &TESTS[r.meta.start..r.meta.start + r.meta.count] {
            if ((gate_mask >> tc.gate) & 1) == 0 || ((plane_mask >> tc.plane) & 1) == 0 {
                continue;
            }
            let (out, _) = eval_test_case(tc);
            suite_agg = fnv1a_u64_le(suite_agg, out.fnv1a64);
        }
    }
    let wall_s = t0.elapsed().as_secs_f64();

    println!(
        "APU_CTS_RUST_RESULT subgroups={} run={} match={} mismatch={} not_supported={} impl_gap={} agg_fnv1a64=0x{:016x} wall_s={:.6}",
        sg_results.len(),
        total_run,
        total_match,
        total_mis,
        total_ns,
        total_gap,
        suite_agg,
        wall_s
    );

    // 3. Optional strict byte-identical comparison against Verilated SV JSON output
    let mut sv_byte_identical = true;
    if let Some(sv_path) = compare_sv {
        match fs::read_to_string(&sv_path) {
            Ok(txt) => {
                let sv_dig = extract_json_str(&txt, "suite_fnv1a64").unwrap_or_default();
                let rust_dig = format!("0x{:016x}", suite_agg);
                sv_byte_identical = sv_dig.eq_ignore_ascii_case(&rust_dig);
                println!(
                    "SV_RUST_PARITY byte_identical={} sv_fnv1a64={} rust_fnv1a64={}",
                    sv_byte_identical, sv_dig, rust_dig
                );
            }
            Err(e) => {
                eprintln!("ERROR reading SV JSON {}: {}", sv_path, e);
                sv_byte_identical = false;
            }
        }
    }

    if let Some(out_path) = dump_json {
        let mut s = String::new();
        s.push_str("{\n");
        s.push_str(&format!("  \"local_3d_device\": \"{}\",\n", vk_rep.device_name));
        s.push_str(&format!(
            "  \"local_3d_vulkan\": \"{}.{}.{}\",\n",
            vk_rep.api_major, vk_rep.api_minor, vk_rep.api_patch
        ));
        s.push_str(&format!("  \"gpu_fill_copy_verified\": {},\n", vk_rep.gpu_fill_copy_verified));
        s.push_str(&format!("  \"gpu_compute_spirv_verified\": {},\n", vk_rep.gpu_compute_spirv_verified));
        s.push_str(&format!("  \"gpu_graphics_rp_verified\": {},\n", vk_rep.gpu_graphics_rp_verified));
        s.push_str(&format!("  \"gpu_query_pool_verified\": {},\n", vk_rep.gpu_query_pool_verified));
        s.push_str(&format!("  \"run\": {},\n", total_run));
        s.push_str(&format!("  \"match\": {},\n", total_match));
        s.push_str(&format!("  \"mismatch\": {},\n", total_mis));
        s.push_str(&format!("  \"not_supported\": {},\n", total_ns));
        s.push_str(&format!("  \"impl_gap\": {},\n", total_gap));
        s.push_str(&format!("  \"suite_fnv1a64\": \"0x{:016x}\",\n", suite_agg));
        s.push_str(&format!("  \"wall_s\": {:.6},\n", wall_s));
        s.push_str("  \"subgroups\": {\n");
        for (idx, r) in sg_results.iter().enumerate() {
            let comma = if idx + 1 < sg_results.len() { "," } else { "" };
            s.push_str(&format!(
                "    \"{}\": {{\"slug\": \"{}\", \"count\": {}, \"match\": {}, \"fnv1a64\": \"0x{:016x}\"}}{}\n",
                r.meta.id, r.meta.slug, r.executed, r.matched, r.digest, comma
            ));
        }
        s.push_str("  }\n}\n");
        if let Err(e) = fs::write(&out_path, s) {
            eprintln!("ERROR writing {}: {}", out_path, e);
            process::exit(1);
        }
    }

    if total_mis != 0 || !sv_byte_identical {
        process::exit(1);
    }
}
