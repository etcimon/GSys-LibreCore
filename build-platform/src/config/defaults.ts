// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: LicenseRef-Proprietary
//
// defaults.ts — The complete, resolved baseline configuration.
//
// Every option the platform understands has a value here, sourced from the
// real CVA6 flow (Makefile, verif/regress/*.sh, verif/sim/setup-env.sh,
// .gitmodules). A user's `.config.ts` only needs to override what differs, so
// adding a new option = adding one default here (never editing existing
// configs). This is the mechanism behind "minimal customization for new
// features".

import type { ResolvedBuildConfig } from "./schema.ts";

export const DEFAULT_CONFIG: ResolvedBuildConfig = {
  meta: {
    name: "CVA6",
    description: "OpenHW Group CVA6 application-class RISC-V core.",
  },

  workspace: {
    root: "workspace",
    buildDir: "build",
    toolingDir: "tooling",
    cacheDir: ".cache",
    clean: {
      remoteRunsDir: "remote-runs",
      // `builds/*.manifest.json` are referenced by qualification entries below.
      remoteRunsProtect: ["builds"],
      // `.tree`: Verilator --dump-tree stage dumps (debug model builds).
      traceSuffixes: [".dasm", ".traces", ".vcd", ".fst", ".fsdb", ".tree"],
      activeAgeDays: 3,
      keepRunsPerFamily: 2,
      // Holds expire: an uncited family head older than keptMaxAgeDays is
      // deleted by `clean runs`; a cited (evidence) run is never deleted whole,
      // but after citedMaxAgeDays its trace dumps go (`clean traces`) and its big
      // logs are gzipped (`clean logs`). --include-cited lifts both holds now.
      keptMaxAgeDays: 7,
      citedMaxAgeDays: 7,
      logSuffixes: [".log", ".txt", ".out"],
      logCompressMinMiB: 64,
      repoCacheDir: ".cache",
      regenerableDirs: [
        "g6lc_qemu/target",
        "g6lc_bios/target",
        "ai-tensor/target",
        "mbgen/target",
        "quantum_ai/intuition_synthetics/target",
        "mbgen/mbsim/MbgenSim/Intermediate",
        "mbgen/mbsim/MbgenSim/Saved",
        "mbgen/mbsim/MbgenSim/Binaries",
        "docs/website/.next",
        "docs/website/node_modules",
        "g6lc_qemu/qemu/build",
        "riscv-compilers/ldc2-build",
      ],
      citationExtensions: [".md", ".mdx", ".json", ".ts", ".py", ".sh", ".toml", ".txt"],
    },
  },

  soc: {
    storamic: { enable: false, profile: "skeleton", maxSticks: 1 },
    // Aligned with AGENTS-configuration.md §1.1 (router-class target of record).
    // Open-PDK study (sky130/gf180) is for flow bring-up only — see physicalDesign.
    coreConfig: "cv64a6_imafdc_sv39",
    xlen: 64,
    extensions: ["i", "m", "a", "f", "d", "c", "zicsr", "zifencei"],
    targetFrequencyMHz: 1250,
    targetVoltageV: 0.8,
    process: "tsmc12ffc-class",
    // SI overlay pins (architecture/ai-matrix/log-2026-09.md, "island on any
    // configuration"): generated <pkg>_ai packages + DTS, drift-tested. The base
    // g6lc64_ai / g6lc64_smt2_ai packages are hand-stated and are not pins.
    //   ooo_int2_l3   : the all-on target (2 cores x 2 harts, OoO, L2 + L3, RV64GC+B)
    //   stream8_l3    : in-order two-core HPDCACHE + L3
    //   smt2_ooo_int  : mixed residency, integer core, FP island (the island's
    //                   float plane no longer requires RVF/RVD -- WP-E)
    aiOverlayPins: [
      { target: "g6lc64_ooo_int2_l3" },
      { target: "g6lc64_stream8_l3" },
      { target: "g6lc64_smt2_ooo_int" },
    ],
  },

  toolchain: {
    riscvGcc: {
      source: "prebuilt",
      version: "gcc13.2.0/xpack-14.2.0",
      // Embecosm Linux tarball (CI); Windows xPack zip (native dual-hart/OpenSBI payload).
      prebuiltUrl: {
        // xPack linux-x64 matches toolPrefix riscv-none-elf- (rv64 dual-hart / sim).
        // Embecosm 32-bit tarball remains available for pure rv32 CI via override.
        linux:
          "https://github.com/xpack-dev-tools/riscv-none-elf-gcc-xpack/releases/download/v14.2.0-3/xpack-riscv-none-elf-gcc-14.2.0-3-linux-x64.tar.gz",
        windows:
          "https://github.com/xpack-dev-tools/riscv-none-elf-gcc-xpack/releases/download/v14.2.0-3/xpack-riscv-none-elf-gcc-14.2.0-3-win32-x64.zip",
        darwin:
          "https://github.com/xpack-dev-tools/riscv-none-elf-gcc-xpack/releases/download/v14.2.0-3/xpack-riscv-none-elf-gcc-14.2.0-3-darwin-x64.tar.gz",
      },
      git: {
        url: "https://github.com/riscv-collab/riscv-gnu-toolchain.git",
        ref: "2024.09.03",
      },
      toolPrefix: "riscv-none-elf-",
    },
    python: {
      minVersion: "3.8",
      requirements: ["PyYAML", "pandas", "tabulate", "Mako", "regex"],
      // Repo-relative requirement sets the CVA6 flows already ship.
      requirementsFiles: [
        "verif/sim/dv/requirements.txt",
        "config/gen_from_riscv_config/requirements.txt",
      ],
    },
    // The fork (tools/verilator gitlink) is the build of record; "pinned" keeps
    // the upstream v5.008 + patches for qualification cross-checks.
    verilatorFlavour: "g6lc",
    versions: {
      // Upstream base of both flavours; the g6lc flavour's exact source is the
      // tools/verilator gitlink (install-verilator.sh VERILATOR_PIN).
      verilator: "v5.008",
      spike: "vendored",
      iverilog: "v12_0",
      dtc: "1.6.1",
      // Fallback clone ref when tools/yosys is absent. The version of record
      // is that submodule (branch g6lc). It must stay >= v0.67: that is where
      // the sv-elab/slang frontend became integrated (no plugin .so). Below it,
      // `read_slang` does not exist and the classic frontend cannot parse
      // core/include/config_pkg.sv -- it rejects `ai_cfg_t'(0)`.
      yosys: "main",
      sby: "main",
      // Fallback clone ref when tools/openroad is absent; the pin of record is
      // that submodule's gitlink (install-openroad-g6lc.sh OPENROAD_PIN).
      openroad: "g6lc",
    },
    // Sign-off STA: the tools/openroad fork, built like the Verilator model
    // (host ISA floor + PGO) — both are layout-only and leave every flow
    // metric identical (OPPORTUNITIES.md "Flow-metric parity" / "Profile-guided
    // build"). pgo doubles the install time; set false for a quick first build.
    openroad: {
      flavour: "g6lc",
      march: "auto",
      pgo: true,
      jobs: 0,
      threads: 0,
      cmakeArgs: [],
    },
    packageManager: {
      windows: "chocolatey",
      linux: "apt",
      darwin: "brew",
    },
  },

  simulation: {
    enabled: ["verilator", "spike"],
    default: "verilator",
    maxCycles: 10_000_000,
    verilator: {
      trace: false,
      traceFormat: "fst",
      threads: 0,
      timing: false,
      // The build of record (agents/guides/AGENTS-verilator-performance.md §7.4a,
      // §10): harness recipe, split-loops .vlt, -O2, PGO, host ISA x86-64-v3 where
      // the host has it. Each is a measured win on the LibreCore models;
      // `recipe: "make"` is the plain upstream path.
      recipe: "harness",
      pgo: true,
      splitVlt: true,
      opt: "-O2",
      march: "auto",
    },
  },

  tests: {
    // Catalog of every non-vendored regression script under verif/regress.
    // `openSource: true` suites run on the managed Verilator+Spike toolchain;
    // `requiresUvm`/`requiresSubmodule` suites are preflight-skipped unless the
    // extra dependency is present. Scripts read their own DV_TARGET default, so
    // dvTarget is only pinned where it documents that same default.
    suites: [
      {
        id: "storamic-remote-leaf",
        description: "First-party Storamic refusal/configuration leaf on an isolated remote snapshot; not media or CXL qualification.",
        script: "verif/tb/storamic/run-remote.sh",
        group: "directed",
        target: "g6lc64_smt2",
        dvSimulators: "none",
        tools: [],
        openSource: true,
        optional: true,
        execution: "remote-proxy",
      },
      {
        id: "apu-profile-audit",
        description: "Bounded static Vulkan capability audit; expected to fail until the experimental APU profile meets the checked requirements. Not RTL or CTS qualification.",
        script: "verif/tb/apu/run-apu-regress.sh",
        args: ["--stages", "profile"],
        group: "directed",
        target: "g6lc64_stream8",
        dvSimulators: "none",
        tools: [],
        openSource: true,
        optional: true,
        execution: "host",
      },
      // --- coverage-aware subproject gates (G6LC_COVERAGE quick|standard|full)
      {
        id: "apu-ci",
        description:
          "APU/Venus CI gate: quick = generator checks + verif/tb/apu + Venus model unittests; standard adds a bounded RTL unit-sim cohort; full runs every unit-stage bench. Not Vulkan conformance.",
        script: "verif/tb/apu/run-apu-ci.sh",
        group: "directed",
        target: "g6lc64_stream8",
        dvSimulators: "none",
        tools: [],
        coverageTools: { standard: ["verilator"] },
        openSource: true,
        optional: true,
        execution: "host",
      },
      {
        id: "usb-ci",
        description:
          "USB subsystem leaf CI: directed self-checking benches for the USB2/3/3.1 primitive, protocol, xHCI host and device-mode leaves in corev_apu/usb (Icarus; not driver-visible validation).",
        script: "verif/tb/usb/run-usb-ci.sh",
        group: "directed",
        target: "g6lc64_smt2",
        dvSimulators: "none",
        tools: ["iverilog"],
        openSource: true,
        optional: true,
        execution: "host",
      },
      {
        id: "pcie-ci",
        description:
          "PCIe subsystem leaf CI: directed self-checking benches for the Gen1-4 primitive, link, transaction and role leaves in corev_apu/pcie, including the RC<->EP loopback capstone (Icarus; not driver-visible validation).",
        script: "verif/tb/pcie/run-pcie-ci.sh",
        group: "directed",
        target: "g6lc64_smt2",
        dvSimulators: "none",
        tools: ["iverilog"],
        openSource: true,
        optional: true,
        execution: "host",
      },
      {
        id: "storamic-ci",
        description:
          "Storamic CI gate: quick = host unittests; standard adds Verilator lint + protocol/config/region benches with negative oracles; full adds every stick/slot profile and the slow unittests. Not media or CXL qualification.",
        script: "verif/tb/storamic/run-storamic-ci.sh",
        group: "directed",
        target: "g6lc64_smt2",
        dvSimulators: "none",
        tools: [],
        coverageTools: { standard: ["verilator"] },
        openSource: true,
        optional: true,
        execution: "host",
      },
      {
        id: "apu-remote-leaf",
        description:
          "Entire APU/Venus regression launcher on an isolated remote source snapshot through the testharness proxy (selected stages; evidence, not device qualification).",
        script: "verif/tb/apu/run-apu-remote-leaf.sh",
        args: [],
        group: "directed",
        target: "g6lc64_stream8",
        dvSimulators: "none",
        tools: [],
        openSource: true,
        optional: true,
        execution: "remote-proxy",
      },
      // --- smoke: fast per-target sanity -----------------------------------
      {
        id: "smoke-cv64a6",
        description: "Smoke sanity for cv64a6_imafdc_sv39 (compliance/tests/arch subset).",
        script: "verif/regress/smoke-tests-cv64a6_imafdc_sv39.sh",
        group: "smoke",
        target: "cv64a6_imafdc_sv39",
        dvSimulators: "veri-testharness,spike",
        dvTarget: "cv64a6_imafdc_sv39",
        tools: ["riscv-gcc", "verilator", "spike"],
        testSuiteInstallers: ["riscv-compliance", "riscv-tests", "riscv-arch-test"],
        openSource: true,
      },
      {
        id: "smoke-cv32a6",
        description: "Smoke sanity for cv32a6_imac_sv32 (compliance/tests/arch subset).",
        script: "verif/regress/smoke-tests-cv32a6_imac_sv32.sh",
        group: "smoke",
        target: "cv32a6_imac_sv32",
        dvSimulators: "veri-testharness,spike",
        dvTarget: "cv32a6_imac_sv32",
        tools: ["riscv-gcc", "verilator", "spike"],
        testSuiteInstallers: ["riscv-compliance", "riscv-tests", "riscv-arch-test"],
        openSource: true,
      },
      {
        id: "smoke-cv32a65x",
        description: "Smoke sanity for the embedded cv32a65x target (hello-world).",
        script: "verif/regress/smoke-tests-cv32a65x.sh",
        group: "smoke",
        target: "cv32a65x",
        dvSimulators: "veri-testharness,spike",
        dvTarget: "cv32a65x",
        tools: ["riscv-gcc", "verilator", "spike"],
        openSource: true,
      },
      // --- arch: ISA suites (riscv-tests / arch-test / compliance) ---------
      {
        id: "riscv-tests",
        description: "riscv-tests ISA regression (rv32/rv64 unit tests).",
        script: "verif/regress/dv-riscv-tests.sh",
        group: "arch",
        target: "cv64a6_imafdc_sv39",
        dvSimulators: "veri-testharness,spike",
        dvTarget: "cv64a6_imafdc_sv39",
        tools: ["riscv-gcc", "verilator", "spike"],
        testSuiteInstallers: ["riscv-tests"],
        openSource: true,
      },
      {
        id: "riscv-arch-test",
        description: "riscv-arch-test architectural compatibility suite.",
        script: "verif/regress/dv-riscv-arch-test.sh",
        group: "arch",
        target: "cv64a6_imafdc_sv39",
        dvSimulators: "veri-testharness,spike",
        dvTarget: "cv64a6_imafdc_sv39",
        tools: ["riscv-gcc", "verilator", "spike"],
        testSuiteInstallers: ["riscv-arch-test"],
        openSource: true,
      },
      {
        id: "riscv-compliance",
        description: "Legacy riscv-compliance ISA suite.",
        script: "verif/regress/dv-riscv-compliance.sh",
        group: "arch",
        target: "cv64a6_imafdc_sv39",
        dvSimulators: "veri-testharness,spike",
        dvTarget: "cv64a6_imafdc_sv39",
        tools: ["riscv-gcc", "verilator", "spike"],
        testSuiteInstallers: ["riscv-compliance"],
        openSource: true,
      },
      {
        id: "csr-access",
        description: "CSR access architectural test (cv32a6_imac_sv32).",
        script: "verif/regress/dv-riscv-csr-access-test.sh",
        group: "arch",
        target: "cv32a6_imac_sv32",
        dvSimulators: "veri-testharness,spike",
        dvTarget: "cv32a6_imac_sv32",
        tools: ["riscv-gcc", "verilator", "spike"],
        testSuiteInstallers: ["riscv-arch-test"],
        openSource: true,
      },
      {
        id: "mmu-sv32",
        description: "Sv32 MMU architectural test (cv32a6_imac_sv32).",
        script: "verif/regress/dv-riscv-mmu-sv32-test.sh",
        group: "arch",
        target: "cv32a6_imac_sv32",
        dvSimulators: "veri-testharness,spike",
        dvTarget: "cv32a6_imac_sv32",
        tools: ["riscv-gcc", "verilator", "spike"],
        testSuiteInstallers: ["riscv-arch-test"],
        openSource: true,
      },
      // --- directed: hand-written C/asm regressions ------------------------
      {
        id: "iss-tests",
        description: "Instruction-set simulator directed tests.",
        script: "verif/regress/iss-tests.sh",
        group: "directed",
        target: "cv64a6_imafdc_sv39",
        dvSimulators: "veri-testharness,spike",
        tools: ["riscv-gcc", "verilator", "spike"],
        testSuiteInstallers: ["riscv-compliance"],
        openSource: true,
      },
      {
        id: "issue-tests",
        description: "Regression tests for previously-filed issues.",
        script: "verif/regress/issue-tests.sh",
        group: "directed",
        target: "cv64a6_imafdc_sv39",
        dvSimulators: "veri-testharness,spike",
        tools: ["riscv-gcc", "verilator", "spike"],
        testSuiteInstallers: ["riscv-compliance", "riscv-tests"],
        openSource: true,
      },
      {
        id: "iti",
        description: "Instruction-trace-interface (ITI) directed test.",
        script: "verif/regress/iti_test.sh",
        group: "directed",
        target: "cv64a6_imafdc_sv39",
        dvSimulators: "veri-testharness",
        tools: ["riscv-gcc", "verilator", "spike"],
        openSource: true,
        optional: true,
      },
      {
        id: "instr-tracing",
        description: "Instruction tracing directed test.",
        script: "verif/regress/Instr_tracing_test.sh",
        group: "directed",
        target: "cv64a6_imafdc_sv39",
        dvSimulators: "veri-testharness",
        tools: ["riscv-gcc", "verilator"],
        openSource: true,
        optional: true,
      },
      {
        id: "debug",
        description: "Debug-module test (needs OpenOCD + riscv-gdb on PATH).",
        script: "verif/regress/debug_test.sh",
        group: "directed",
        target: "cv64a6_imafdc_sv39",
        dvSimulators: "veri-testharness",
        tools: ["riscv-gcc", "verilator", "spike"],
        openSource: false,
        optional: true,
      },
      // --- benchmark: performance workloads --------------------------------
      {
        id: "dhrystone",
        description: "Dhrystone benchmark (veri-testharness).",
        script: "verif/regress/dhrystone.sh",
        group: "benchmark",
        target: "cv64a6_imafdc_sv39",
        dvSimulators: "veri-testharness",
        tools: ["riscv-gcc", "verilator"],
        openSource: true,
        optional: true,
      },
      {
        id: "dhrystone-smoke",
        description: "Fast single-run Dhrystone smoke.",
        script: "verif/regress/dhrystone_smoke.sh",
        group: "benchmark",
        target: "cv64a6_imafdc_sv39",
        dvSimulators: "veri-testharness",
        tools: ["riscv-gcc", "verilator"],
        openSource: true,
        optional: true,
      },
      {
        id: "coremark",
        description: "CoreMark benchmark (veri-testharness).",
        script: "verif/regress/coremark.sh",
        group: "benchmark",
        target: "cv64a6_imafdc_sv39",
        dvSimulators: "veri-testharness",
        tools: ["riscv-gcc", "verilator"],
        openSource: true,
        optional: true,
      },
      {
        id: "benchmark",
        description: "Combined benchmark regression driver.",
        script: "verif/regress/benchmark.sh",
        group: "benchmark",
        target: "cv64a6_imafdc_sv39",
        dvSimulators: "veri-testharness",
        tools: ["riscv-gcc", "verilator"],
        openSource: true,
        optional: true,
      },
      // --- directed per-config test batteries (CI tier1) -------------------
      {
        id: "cv32a6-tests",
        description: "cv32a6 directed test battery (CI execute-riscv32-tests).",
        script: "verif/regress/cv32a6_tests.sh",
        group: "directed",
        target: "cv32a65x",
        dvSimulators: "veri-testharness,spike",
        tools: ["riscv-gcc", "verilator", "spike"],
        openSource: true,
        optional: true,
      },
      {
        id: "cv64a6-tests",
        description: "cv64a6 directed test battery (CI execute-riscv64-tests).",
        script: "verif/regress/cv64a6_imafdc_tests.sh",
        group: "directed",
        target: "cv64a6_imafdc_sv39",
        dvSimulators: "veri-testharness,spike",
        tools: ["riscv-gcc", "verilator", "spike"],
        openSource: true,
        optional: true,
      },
      {
        id: "ooo-l3-tests",
        description:
          "OPTIONAL / lengthy: U5 production OoO directed. Runs cva6.py when DV ready, else real lint of DV_TARGET.",
        script: "verif/regress/ooo-l3-tests.sh",
        group: "directed",
        target: "cv64a6_ooo_server",
        dvTarget: "cv64a6_ooo_server",
        dvSimulators: "veri-testharness,spike",
        // Empty tools: script falls back to build.ps1 lint; full sim needs setup.
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        id: "mc-stream-tests",
        description:
          "OPTIONAL: U6/p6 stream plane × multicore (inclusive L3→L2/L1, ServerPrefetch, multi-stream, Zacas/spo). Default DV_TARGET=cv64a6_ooo_server.",
        script: "verif/regress/mc-stream-tests.sh",
        group: "directed",
        target: "cv64a6_ooo_server",
        dvTarget: "cv64a6_ooo_server",
        dvSimulators: "veri-testharness,spike",
        tools: [],
        openSource: true,
        optional: true,
      },
      // --- sv-timing host gates (build-platform timings → svt.py) -------------
      {
        id: "sv-timing-smoke",
        description:
          "sv-timing host smoke: timings analyze on package fixture project_mini (workspace out-dir).",
        script: "verif/regress/sv-timing-smoke.sh",
        group: "directed",
        target: "cv64a6_imafdc_sv39",
        dvSimulators: "none",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        id: "sv-timing-core-sparse",
        description:
          "sv-timing sparse core EX (packages+alu/mult/…): timings flist+analyze; soft-pass if packages need param-map.",
        script: "verif/regress/sv-timing-core-sparse.sh",
        group: "directed",
        target: "cv64a6_imafdc_sv39",
        dvSimulators: "none",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        id: "sv-timing-autocorrect",
        description:
          "sv-timing auto-correct dry-run + emit on fixture (and soft sparse core) under workspace build/sv-timing/verif-tests.",
        script: "verif/regress/sv-timing-autocorrect.sh",
        group: "directed",
        target: "cv64a6_imafdc_sv39",
        dvSimulators: "none",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        id: "sv-timing-advanced",
        description:
          "sv-timing advanced: multi sparse flists + correct emit + optional pyslang smoke on emit tree.",
        script: "verif/regress/sv-timing-advanced.sh",
        group: "directed",
        target: "cv64a6_imafdc_sv39",
        dvSimulators: "none",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        id: "timings-sta-handoff",
        description:
          "OpenSTA handoff S0–S2/S4a: pure-Verilog sta_smoke (comb_adder) → seeds.sdc + optional Yosys netlist/OpenSTA/OpenROAD (soft-skip without tools).",
        script: "verif/regress/timings-sta-handoff.sh",
        group: "directed",
        target: "cv64a6_imafdc_sv39",
        dvSimulators: "none",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        id: "mc-spo-soak",
        description:
          "OPTIONAL: Soak assemble + dual-target lint for multi-core stream × spo/CF/CAS narrow diagnostics.",
        script: "verif/regress/mc-spo-soak.sh",
        group: "directed",
        target: "g6lc64_ooo_server",
        dvTarget: "g6lc64_ooo_server",
        dvSimulators: "none",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        id: "mc-spo-spike",
        description:
          "OPTIONAL: Spike ISS soak of mc_stream spo/CF/Zacas narrow tests (Linux/WSL: gcc+spike+make+dtc).",
        script: "verif/regress/mc-spo-spike.sh",
        group: "directed",
        target: "cv64a6_server_math",
        dvTarget: "cv64a6_server_math",
        dvSimulators: "spike",
        tools: ["riscv-gcc", "spike"],
        openSource: true,
        optional: true,
      },
      {
        // Hard CAS golden: Spike has no zacas — do not soft-pass AMOCAS on ISS-only paths.
        id: "mc-mini-veri",
        description:
          "OPTIONAL: Verilator bare-metal mini gate (no CRT) — mini_tohost/jumps + hard AMOCAS.W/D on Variane. Default DV_TARGET=cv64a6_imafdc_sv39 (RVZacas). Prefer over CRT for CAS.",
        script: "verif/regress/mc-mini-veri.sh",
        group: "directed",
        target: "cv64a6_imafdc_sv39",
        dvTarget: "cv64a6_imafdc_sv39",
        dvSimulators: "veri-testharness",
        tools: ["riscv-gcc", "verilator"],
        openSource: true,
        optional: true,
      },
      {
        id: "zacas-policy",
        description:
          "OPTIONAL: §8 Zacas residual — AMOCAS.W/D/Q hard mini golden + odd-pair illegal; Spike never CAS golden.",
        script: "verif/regress/zacas-policy.sh",
        group: "directed",
        target: "cv64a6_imafdc_sv39",
        dvTarget: "cv64a6_imafdc_sv39",
        dvSimulators: "veri-testharness",
        tools: ["riscv-gcc", "verilator"],
        openSource: true,
        optional: true,
      },
      {
        id: "s9-lab-gate",
        description:
          "OPTIONAL: §9 lab FO4/STA residual — host timings doctor+lab-run offline; soft-skip real S3b-lab/S4b without liberty/OpenSTA/OpenROAD.",
        script: "verif/regress/s9-lab-gate.sh",
        group: "directed",
        target: "cv64a6_imafdc_sv39",
        dvSimulators: "spike",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        // Full CRT residual: budget/density sensitive; mini remains hard CAS golden.
        id: "mc-spo-veri",
        description:
          "OPTIONAL / residual: Verilator CRT multicore stream×spo/CF/Zacas soak (Variane). Default server_math; MC_SPO_VERI_FORCE_IMAFDC=1 for single-core smoke. Prefer mc-mini-veri for hard AMOCAS.",
        script: "verif/regress/mc-spo-veri.sh",
        group: "directed",
        target: "cv64a6_server_math",
        dvTarget: "cv64a6_server_math",
        dvSimulators: "veri-testharness",
        tools: ["riscv-gcc", "verilator", "spike"],
        openSource: true,
        optional: true,
      },
      {
        id: "ara-vector-path",
        description:
          "OPTIONAL: U10ᵇ Ara path gate (Flist.ara + upstream + server_math_v package). Live flist via verify.extraFlists.",
        script: "verif/regress/ara-vector-path.sh",
        group: "directed",
        target: "cv64a6_server_math",
        dvSimulators: "veri-testharness",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        id: "ara-vector-cosim",
        description:
          "OPTIONAL: §7 Ara cosim + OpenSBI VRF/Linux ISA_V contract (soft skip/misa; live lmul via ARA_COSIM_LIVE).",
        script: "verif/regress/ara-vector-cosim.sh",
        group: "directed",
        target: "g6lc64_server_math_v",
        dvTarget: "g6lc64_server_math_v",
        dvSimulators: "veri-testharness",
        tools: ["riscv-gcc", "verilator"],
        openSource: true,
        optional: true,
      },
      {
        id: "spec-deep-path",
        description:
          "OPTIONAL: FSE S1–S5 path gate + real lint of cv64a6_spec_deep and cv64a6_ooo.",
        script: "verif/regress/spec-deep-path.sh",
        group: "directed",
        target: "cv64a6_spec_deep",
        dvTarget: "cv64a6_spec_deep",
        dvSimulators: "veri-testharness",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        id: "spec-deep-tests",
        description:
          "OPTIONAL: FSE S6 directed suite (mispredict, STQ, fence, RVWMO/A litmus). DV_TARGET=cv64a6_spec_deep; lint fallback.",
        script: "verif/regress/spec-deep-tests.sh",
        group: "directed",
        target: "cv64a6_spec_deep",
        dvTarget: "cv64a6_spec_deep",
        dvSimulators: "veri-testharness,spike",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        id: "server-math-tests",
        description:
          "OPTIONAL: U10 server-math C-light (misa B/H, cbo.zero, scalar memcpy). DV_TARGET=cv64a6_server_math.",
        script: "verif/regress/server-math-tests.sh",
        group: "directed",
        target: "cv64a6_server_math",
        dvSimulators: "veri-testharness,spike",
        tools: ["riscv-gcc", "verilator", "spike"],
        openSource: true,
        optional: true,
      },
      {
        id: "kvm-h-tests",
        description:
          "OPTIONAL: KVM/H stress + H-edge (hedeleg WARL, VTSR/VTVM/VTW→22). DV_TARGET=g6lc64_server_math.",
        script: "verif/regress/kvm-h-tests.sh",
        group: "directed",
        target: "g6lc64_server_math",
        dvTarget: "g6lc64_server_math",
        dvSimulators: "veri-testharness,spike",
        tools: ["riscv-gcc", "verilator", "spike"],
        openSource: true,
        optional: true,
      },
      {
        id: "kvm-h-spike",
        description:
          "OPTIONAL: Spike-first H-edge directed (h_edge_diag + kvm_h_stress). No Verilator required.",
        script: "verif/regress/kvm-h-spike.sh",
        group: "directed",
        target: "g6lc64_server_math",
        dvTarget: "g6lc64_server_math",
        dvSimulators: "spike",
        tools: ["riscv-gcc", "spike"],
        openSource: true,
        optional: true,
      },
      {
        id: "stability-regress",
        description:
          "OPTIONAL: §4 residual battery (kvm-h-spike + mc-spo-spike + mini compile). STABILITY_PROFILE=artifact|spike|full.",
        script: "verif/regress/stability-regress.sh",
        group: "directed",
        target: "g6lc64_server_math",
        dvTarget: "g6lc64_server_math",
        dvSimulators: "spike",
        tools: ["riscv-gcc", "spike"],
        openSource: true,
        optional: true,
      },
      {
        id: "dual-iss-regress",
        description:
          "OPTIONAL: §5 dual-ISS residual — same ELF on Spike+Variane (tohost golden; optional trace). Not Zacas golden.",
        script: "verif/regress/dual-iss-regress.sh",
        group: "directed",
        target: "g6lc64_server_math",
        dvTarget: "g6lc64_server_math",
        dvSimulators: "spike,veri-testharness",
        tools: ["riscv-gcc", "spike", "verilator"],
        openSource: true,
        optional: true,
      },
      {
        id: "stream8-smoke",
        description:
          "OPTIONAL: stream8-class package contract + mini golden compile + soft lint of g6lc64_stream8.",
        script: "verif/regress/stream8-smoke.sh",
        group: "directed",
        target: "g6lc64_stream8",
        dvTarget: "g6lc64_stream8",
        dvSimulators: "veri-testharness",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        // Xg6lcai SI matrix — config surface smoke (package + check_cfg).
        // Not in defaultSuites. Map: architecture/ai-matrix/README.md · AGENTS-todo AI-1
        id: "ai-config-smoke",
        description:
          "OPTIONAL: Xg6lcai config-surface smoke (g6lc64_ai package, AiCfg defaults/legality).",
        script: "verif/regress/ai-config-smoke.sh",
        group: "directed",
        target: "g6lc64_ai",
        dvTarget: "g6lc64_ai",
        dvSimulators: "veri-testharness",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        // Xg6lcai directed: CSR/AI-X + ai.dot4/mma/requant contract + ELF compile.
        id: "ai-matrix-directed",
        description:
          "OPTIONAL: Xg6lcai directed gate (RTL contract, CSR addr, compile CSR/dot4/mma/requant smokes).",
        script: "verif/regress/ai-matrix-directed.sh",
        group: "directed",
        target: "g6lc64_ai",
        dvTarget: "g6lc64_ai",
        dvSimulators: "veri-testharness",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        // Live Variane on g6lc64_ai (rebuild with AI_MATRIX_VERI_REBUILD=1).
        id: "ai-matrix-veri",
        description:
          "OPTIONAL: live Variane run of Xg6lcai directed ELFs on g6lc64_ai (work-ver-ai).",
        script: "verif/regress/ai-matrix-veri.sh",
        group: "directed",
        target: "g6lc64_ai",
        dvTarget: "g6lc64_ai",
        dvSimulators: "veri-testharness",
        tools: ["verilator", "riscv-gcc"],
        openSource: true,
        optional: true,
      },
      {
        // Quick per-format cycles-per-operation bench on the LOCAL host (Linux/WSL with the
        // pinned Verilator 5.008): the reduced backend bench `measure`/`measure_k` cases through
        // the same runner + snapshot discipline as the remote gate, reduced by
        // verif/regress/remote/ai_bench_report.py. Sequencer behaviour, not live geometry.
        id: "ai-ops-bench",
        description:
          "OPTIONAL local: 8-lane GEMM backend bench over 7 numeric formats (phase/stall counters -> cycles per op, MAC efficiency, bottleneck); tuning aid, not a timing claim.",
        script: "verif/regress/ai-ops-bench.sh",
        group: "benchmark",
        target: "g6lc64_ai",
        dvSimulators: "veri-testharness",
        tools: ["verilator"],
        openSource: true,
        optional: true,
      },
      {
        // Scaling ladder (architecture/ai-matrix/scaling-100tops.md, V1..V4): SKU literal
        // legality + nameplates, the flat-panel/stripe/slot bounded proof, the V2 column
        // array on the backend bench at OutCols 1/2/4 (OutCols=1 cycle-identical), and the
        // derived ladder table. Local, minutes; SoC and synthesis points are remote gates.
        id: "ai-scale-ladder",
        description:
          "OPTIONAL local: SI island scaling ladder -- SKU literals, bounded formal, V2 column array at OutCols 1/2/4 on the 8-lane bench, derived V1..V4 table (derived, not measured).",
        script: "verif/regress/ai-scale-ladder.sh",
        group: "benchmark",
        target: "g6lc64_ai",
        dvSimulators: "veri-testharness",
        tools: ["verilator"],
        openSource: true,
        optional: true,
      },
      {
        // The full bench matrix on the SoC model (bench SKU: island VaTurboEn + IslandFpEn +
        // all-format grant, `G6LC_AI_TB_BENCH_SKU`, library work-ver-ai-bench):
        // [GEMM x 7 formats x MxNxK shapes x {mmio, ai.enq} x {cold, reuse_a, reuse_b}] from
        // ai_bench_gemm.S plus the T0/T1 instruction bench (dot4, dot4a, mma, mvta+mvacc)
        // from ai_bench_t0.S; AI_JOB records + rdcycle reduced by ai_bench_report.py --soc.
        // Knobs: AI_MATRIX_BENCH_{FMTS,SHAPES,PATHS,REUSE,T0,ITER}; AI_MATRIX_VERI_REBUILD=1.
        id: "ai-ops-bench-soc",
        description:
          "OPTIONAL: SI ops bench matrix on the g6lc64_ai bench SKU (formats x shapes x mmio/ai.enq x cold/reuse_a/reuse_b + T0 ops) -> cycles per op at the built geometry; not a timing claim.",
        script: "verif/regress/ai-ops-bench-soc.sh",
        group: "benchmark",
        target: "g6lc64_ai",
        dvTarget: "g6lc64_ai",
        dvSimulators: "veri-testharness",
        tools: ["verilator", "riscv-gcc"],
        openSource: true,
        optional: true,
      },
      {
        id: "ai-policy-codec",
        description:
          "OPTIONAL remote: eight-state codec and format-aware benefit steering; validated scheduling-model percentages, not production MAC/s. Local synthesis/formal via --synth-only.",
        script: "verif/regress/ai-policy-codec.sh",
        group: "directed",
        target: "g6lc64_ai",
        dvSimulators: "veri-testharness",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        id: "ai-policy-subcode",
        description:
          "OPTIONAL remote: bounded per-group 3-bit topology selection, native-format cost scoreboard and modeled MAC/cycle comparisons; not live PE throughput.",
        script: "verif/regress/ai-policy-subcode.sh",
        group: "directed",
        target: "g6lc64_ai",
        dvSimulators: "veri-testharness",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        id: "ai-policy-calibration",
        description:
          "OPTIONAL: captured-model provenance, offline topology autotuning, held-out split and cost-bound unit tests; no model downloads or framework dependency.",
        script: "verif/regress/ai-policy-calibration.sh",
        group: "directed",
        target: "g6lc64_ai",
        dvSimulators: "veri-testharness",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        id: "ai-native-eval",
        description:
          "OPTIONAL: ai-tensor/B3 native-format evaluation against live grants and software fixtures; not QEMU guest execution or RTL cycles. Requires a built native g6lc-qemu binary.",
        script: "verif/regress/ai-native-eval.sh",
        group: "directed",
        target: "g6lc64_ai",
        dvSimulators: "native-model",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        id: "ai-desc-formats",
        description:
          "OPTIONAL remote: descriptor-mode legality, effective INT4 aliases/grants, and actual engine refusal/handoff; not a full SoC run.",
        script: "verif/regress/ai-desc-formats.sh",
        group: "directed",
        target: "g6lc64_ai",
        dvSimulators: "veri-testharness",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        id: "ai-fp-mac",
        description:
          "OPTIONAL remote: exact scalar FP8/FP16/BF16/FP32 widen plus separate RNE multiply/add, handshake and flags; not integrated floating GEMM.",
        script: "verif/regress/ai-fp-mac.sh",
        group: "directed",
        target: "g6lc64_ai",
        dvSimulators: "veri-testharness",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        id: "ai-pe-dot-float",
        description:
          "OPTIONAL: FP8 E4M3/E5M2 block-floating dot product (Lanes=4) vs exact double oracle; not integrated floating GEMM.",
        script: "verif/regress/ai-pe-dot-float.sh",
        group: "directed",
        target: "g6lc64_ai",
        dvSimulators: "veri-testharness",
        tools: ["verilator"],
        openSource: true,
        optional: true,
      },
      {
        id: "ai-island-veri",
        description:
          "OPTIONAL: standalone Verilator smoke for Xg6lcai P3 island spine (AI-3 addr check + desc engine).",
        script: "verif/regress/ai-island-veri.sh",
        group: "directed",
        target: "g6lc64_ai",
        dvSimulators: "veri-testharness",
        tools: ["verilator"],
        openSource: true,
        optional: true,
      },
      {
        // I3 S4 remote testharness: xbar × L2 8 MSHR × MaxAROut=8 (ai-dt default).
        // CLI: test --ai-remote  |  test --ai --channels 4 --ai-dram 1
        id: "ai-s4-mshr-xbar",
        description:
          "OPTIONAL remote: I3 S4 Variane xbar×8 MSHR×MaxAROut on testharness_proxy (default flavour ai-dt). Env S4_FLAVOUR / --ai-flavour. Not cookie. Not 400 GB/s.",
        script: "verif/regress/remote/s4-mshr-xbar.sh",
        group: "directed",
        target: "g6lc64_ai",
        dvTarget: "g6lc64_ai",
        dvSimulators: "veri-testharness",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        id: "ai-dram-atomics",
        description:
          "OPTIONAL: testharness exclusive-monitor (pulp LRSC=1 cookie; g6lc_axi_lrsc eight AR/AW + LR/SC snoop for S4/CLASS1). Not Variane.",
        script: "verif/regress/ai-dram-atomics.sh",
        group: "directed",
        target: "g6lc64_ai",
        dvSimulators: "none",
        tools: ["verilator"],
        openSource: true,
        optional: true,
      },
      {
        id: "ai-litedram-wrap",
        description:
          "OPTIONAL: class-1 LiteDRAM AXI→native wrap TB (size 0–3, L1 16 B, dual AR, WRAP SLVERR). Needs generated litedram_core.v.",
        script: "verif/regress/ai-litedram-wrap.sh",
        group: "directed",
        target: "g6lc64_ai",
        dvSimulators: "none",
        tools: ["verilator"],
        openSource: true,
        optional: true,
      },
      {
        id: "ai-dram-channels",
        description:
          "OPTIONAL: class-1 LiteDRAM DramChannels stripe N=1/2/4/8. Selected by test --ai --channels 4 --ai-dram 1. Honors AI_ISLAND_DRAM_CHANNELS. Not Variane.",
        script: "verif/regress/ai-dram-channels.sh",
        group: "directed",
        target: "g6lc64_ai",
        dvSimulators: "none",
        tools: ["verilator"],
        openSource: true,
        optional: true,
      },
      {
        id: "ai-dram-stripe",
        description:
          "OPTIONAL: class-0 SRAM DramChannels stripe (cores+L2+island). Selected by test --ai --channels 4. Honors AI_ISLAND_DRAM_CHANNELS. Not Variane.",
        script: "verif/regress/ai-dram-stripe.sh",
        group: "directed",
        target: "g6lc64_ai",
        dvSimulators: "none",
        tools: ["verilator"],
        openSource: true,
        optional: true,
      },
      {
        id: "ai-dram-timing",
        description:
          "OPTIONAL: class-0 Cas=14 page-timing TB (G6LC_AI_DRAM_TIMING / --ai-ghz / --from-timing). Not STA.",
        script: "verif/regress/ai-dram-timing.sh",
        group: "directed",
        target: "g6lc64_ai",
        dvSimulators: "none",
        tools: ["verilator"],
        openSource: true,
        optional: true,
      },
      {
        // Higher-level g6lc_qemu Linux/emulation — NOT Variane evidence.
        id: "ai-qemu-linux",
        description:
          "OPTIONAL higher-level: g6lc_qemu doctor + g6lc64_ai ingest/bridge path (Linux emulation). Not Variane; not 400 GB/s. CLI: test --ai-qemu | g6q --ai doctor.",
        script: "verif/regress/ai-qemu-linux.sh",
        group: "linux",
        target: "g6lc64_ai",
        dvSimulators: "none",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        id: "kvm-h-veri",
        description:
          "OPTIONAL: H-edge Variane 3/3 (h_edge_diag/kvm_h_stress/hlv_hsv). Prefers work-ver-stream8.",
        script: "verif/regress/kvm-h-veri.sh",
        group: "directed",
        target: "g6lc64_stream8",
        dvTarget: "g6lc64_stream8",
        dvSimulators: "veri-testharness",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        id: "dual-hart-ci",
        description:
          "OPTIONAL: dual-hart/SMT2 artifact + real lint of cv64a6_smt2.",
        script: "verif/regress/dual-hart-ci.sh",
        group: "directed",
        target: "cv64a6_smt2",
        dvTarget: "cv64a6_smt2",
        dvSimulators: "veri-testharness",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        // Residual scaffold P1: bare DI minis (B1). Prefers work-ver-smt2-fw64 harness.
        // Not in defaultSuites. Map: architecture/multi-threading/soft-ladder/README.md
        id: "soft-ladder-di",
        description:
          "OPTIONAL residual: soft-ladder B1 directed DI minis (AMO/LRSC/CSR/c.mv + FDT minis). Prefers SOFT_LADDER_HARNESS=work-ver-smt2-fw64; COMPILE_ONLY=1 without harness. Not Zacas golden.",
        script: "verif/regress/soft-ladder-di-regress.sh",
        group: "directed",
        target: "g6lc64_smt2",
        dvTarget: "g6lc64_smt2",
        dvSimulators: "veri-testharness",
        tools: ["riscv-gcc"],
        openSource: true,
        optional: true,
      },
      {
        // Residual scaffold P3: OpenSBI cookie soak. SUCCESS = trapdump 51b1babe only.
        // PEEL_* bisect only; soft getprop may be holding. Not defaultSuites.
        id: "soft-ladder-osbi",
        description:
          "OPTIONAL residual: OpenSBI DI soft-ladder cookie soak. SUCCESS=cookie 51b1babe only (not tohost). Prefers work-ver-smt2-fw64; PEEL_* env for bisect; needs oracle ELF source + prebuilt harness.",
        script: "verif/regress/soft-ladder-opensbi-soak.sh",
        group: "directed",
        target: "g6lc64_smt2",
        dvTarget: "g6lc64_smt2",
        dvSimulators: "veri-testharness",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        // SMT2 × ai-tensor staged track — default profile is **fast** (artifact /
        // compile-only). Climb with SMT2_TRACK=di|hold|peel|dual|tensor|mt-soft|hard|full.
        // Map: architecture/multi-threading/smt2-ai-tensor-linux.md
        id: "smt2-ai-tensor-track",
        description:
          "OPTIONAL: SMT2×ai-tensor staged track (default profile=fast: paths+dual-hart artifacts+soft-ladder COMPILE_ONLY). Env SMT2_TRACK=di|hold|peel|dual|tensor|mt-soft|hard|full. No Verilator rebuild unless SMT2_REBUILD=1. Not defaultSuites.",
        script: "verif/regress/smt2-ai-tensor-track.sh",
        group: "directed",
        target: "g6lc64_smt2",
        dvTarget: "g6lc64_smt2",
        dvSimulators: "veri-testharness",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        id: "smt-linux-boot-path",
        description:
          "OPTIONAL: SMT Linux boot path gate + real lint of cv64a6_smt2.",
        script: "verif/regress/smt-linux-boot-path.sh",
        group: "directed",
        target: "cv64a6_smt2",
        dvTarget: "cv64a6_smt2",
        dvSimulators: "veri-testharness",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        id: "smt-linux-rootfs",
        description:
          "OPTIONAL: SMT OpenSBI/rootfs track (R1–R3a). Auto-builds software/smt2-linux OpenSBI when toolchain+dtc present; sim if fw_payload.elf or CVA6_LINUX_PAYLOAD.",
        script: "verif/regress/smt-linux-rootfs.sh",
        group: "linux",
        target: "cv64a6_smt2",
        dvTarget: "cv64a6_smt2",
        dvSimulators: "veri-testharness",
        tools: [],
        openSource: true,
        optional: true,
      },
      {
        // Strict-qualification entry: remote proxy soak bound to a build
        // manifest, host-side pulled-log classification, terminal G6LC_EVIDENCE
        // record. Only runnable via `verify --sim --qualification <profile>`;
        // the ordinary `test` path never selects it (not in defaultSuites).
        id: "qual-soft-ladder-osbi",
        description:
          "STRICT qualification: remote SMT2 OpenSBI cookie soak bound to a fresh build manifest (g6lc64_smt2, proxy+pulled-log classified).",
        script: "verif/regress/remote/qualify-soft-ladder-osbi.sh",
        group: "directed",
        target: "g6lc64_smt2",
        dvTarget: "g6lc64_smt2",
        dvSimulators: "veri-testharness",
        tools: [],
        openSource: true,
        optional: true,
        execution: "remote-proxy",
      },
      {
        // Strict-qualification entry: stream8 multicore minis bound to a build
        // manifest; pulled-log classification; terminal G6LC_EVIDENCE record.
        id: "qual-stream8-minis",
        description:
          "STRICT qualification: remote stream8 AMOCAS W/D/Q + stream-plane minis bound to a fresh work-ver-stream8 manifest (g6lc64_stream8).",
        script: "verif/regress/remote/qualify-stream8-minis.sh",
        group: "directed",
        target: "g6lc64_stream8",
        dvTarget: "g6lc64_stream8",
        dvSimulators: "veri-testharness",
        tools: ["riscv-gcc"],
        openSource: true,
        optional: true,
        execution: "remote-proxy",
      },
      {
        id: "qual-checked-work",
        description:
          "Isolated overlay + geometry-sized checked-work payload (experimental N=1/N=2; not a Linux SKU or performance promotion).",
        script: "verif/regress/remote/qualify-checked-work.sh",
        group: "directed",
        target: "g6lc64_stream8",
        dvTarget: "g6lc64_stream8",
        dvSimulators: "veri-testharness",
        tools: ["riscv-gcc"],
        openSource: true,
        optional: true,
        execution: "remote-proxy",
      },
      // --- pk: proxy-kernel hosted suites ----------------------------------
      {
        id: "pk-tests",
        description: "Proxy-kernel (pk) hosted tests via veri-testharness-pk.",
        script: "verif/regress/veri-testharness-pk-tests.sh",
        group: "pk",
        target: "cv64a6_imafdc_sv39",
        dvSimulators: "veri-testharness-pk",
        tools: ["riscv-gcc", "verilator"],
        testSuiteInstallers: ["pk"],
        openSource: true,
        optional: true,
      },
      // --- uvm: UVM testbench suites (need a UVM-class simulator) -----------
      {
        id: "interrupt",
        description: "Interrupt UVM test (coverage-enabled).",
        script: "verif/regress/dv-interrupt-test.sh",
        group: "uvm",
        target: "cv32a65x",
        dvSimulators: "vcs-uvm,spike",
        dvTarget: "cv32a65x",
        tools: ["riscv-gcc", "verilator", "spike"],
        requiresUvm: true,
        openSource: false,
      },
      {
        id: "r3b-linux-image",
        description:
          "OPTIONAL: R3b Linux Image gate (contract + soft-skip without Image; CVA6_R3B_BUILD embeds Image in OpenSBI).",
        script: "verif/regress/r3b-linux-image.sh",
        group: "linux",
        target: "g6lc64_smt2",
        dvTarget: "g6lc64_smt2",
        dvSimulators: "veri-testharness,spike",
        tools: ["riscv-gcc"],
        openSource: true,
        optional: true,
      },
      {
        id: "csr-embedded",
        description: "Embedded CSR UVM tests.",
        script: "verif/regress/dv-csr-embedded-tests.sh",
        group: "uvm",
        target: "cv32a65x",
        dvSimulators: "vcs-uvm,spike",
        tools: ["riscv-gcc", "spike"],
        requiresUvm: true,
        openSource: false,
      },
      {
        id: "hwconfig",
        description: "Hardware-config permutation UVM tests.",
        script: "verif/regress/hwconfig_tests.sh",
        group: "uvm",
        target: "cv32a65x",
        dvSimulators: "vcs-uvm",
        dvTarget: "cv32a65x",
        tools: ["riscv-gcc", "verilator", "spike"],
        requiresUvm: true,
        openSource: false,
      },
      {
        id: "pmp",
        description: "PMP UVM tests for cv32a65x.",
        script: "verif/regress/pmp_cv32a65x_tests.sh",
        group: "uvm",
        target: "cv32a65x",
        dvSimulators: "vcs-uvm",
        tools: ["riscv-gcc", "spike"],
        requiresUvm: true,
        openSource: false,
      },
      {
        id: "cvxif",
        description: "CV-X-IF coprocessor-interface UVM regression.",
        script: "verif/regress/cvxif_verif_regression.sh",
        group: "uvm",
        target: "cv32a65x",
        dvSimulators: "vcs-uvm",
        tools: ["riscv-gcc", "verilator", "spike"],
        requiresUvm: true,
        openSource: false,
      },
      // --- generated: riscv-dv / corev-dv constrained-random ----------------
      {
        id: "smoke-gen",
        description: "Smoke of the corev-dv constrained-random generator flow.",
        script: "verif/regress/smoke-gen_tests.sh",
        group: "generated",
        target: "cv32a65x",
        dvSimulators: "vcs-uvm",
        dvTarget: "cv32a65x",
        tools: ["riscv-gcc", "verilator", "spike"],
        requiresSubmodule: "riscv-dv",
        requiresUvm: true,
        openSource: false,
      },
      {
        id: "generated",
        description: "riscv-dv generated random program regression.",
        script: "verif/regress/dv-generated-tests.sh",
        group: "generated",
        target: "cv32a65x",
        dvSimulators: "vcs-uvm,spike",
        dvTarget: "cv32a65x",
        tools: ["riscv-gcc", "spike"],
        requiresSubmodule: "riscv-dv",
        requiresUvm: true,
        openSource: false,
      },
      {
        id: "generated-xif",
        description: "riscv-dv generated CV-X-IF program regression.",
        script: "verif/regress/dv-generated-xif-tests.sh",
        group: "generated",
        target: "cv32a65x",
        dvSimulators: "vcs-uvm,spike",
        dvTarget: "cv32a65x",
        tools: ["riscv-gcc", "spike"],
        requiresSubmodule: "riscv-dv",
        requiresUvm: true,
        openSource: false,
      },
      // --- linux: full boot (heavy) ----------------------------------------
      {
        id: "linux",
        description: "Boot Linux (buildroot/opensbi image) on veri-testharness.",
        script: "verif/regress/linux.sh",
        group: "linux",
        target: "cv64a6_imafdc_sv39",
        dvSimulators: "veri-testharness",
        tools: ["riscv-gcc", "verilator"],
        openSource: false,
        optional: true,
      },
      // --- loader build-only scaffolding (U0/E0) ---------------------------
      {
        id: "u-boot-build",
        description:
          "OPTIONAL: U-Boot U0 build-only scaffolding (dry-run board package + build script).",
        script: "g6lc_qemu/tools/u-boot-build.sh",
        group: "linux",
        target: "g6lc64_smt2",
        dvSimulators: "spike",
        tools: ["riscv-gcc"],
        openSource: true,
        optional: true,
      },
      {
        id: "edk2-build",
        description:
          "OPTIONAL: EDK2 E0 build-only scaffolding (dry-run platform package + build script).",
        script: "g6lc_qemu/tools/edk2-build.sh",
        group: "linux",
        target: "g6lc64_smt2",
        dvSimulators: "spike",
        tools: ["riscv-gcc"],
        openSource: true,
        optional: true,
      },
    ],
    defaultSuites: ["smoke-cv64a6"],
    coverage: "quick",
    parallelism: 1,
    seed: 1,
    uvmVerbosity: "UVM_NONE",
  },

  dependencies: {
    submodules: {
      "core-v-verif": {
        path: "verif/core-v-verif",
        url: "https://github.com/openhwgroup/core-v-verif",
        enabled: true,
      },
      cvfpu: {
        path: "core/cvfpu",
        url: "https://github.com/openhwgroup/cvfpu.git",
        enabled: true,
      },
      hpdcache: {
        path: "core/cache_subsystem/hpdcache",
        url: "https://github.com/openhwgroup/cv-hpdcache.git",
        enabled: true,
      },
      "riscv-dv": {
        path: "verif/sim/dv",
        url: "https://github.com/google/riscv-dv.git",
        enabled: true,
      },
    },
    gitTools: [],
    shallow: true,
    jobs: 4,
  },

  // Uncore controller + PHY catalog (the corev_apu "surrounding die"). This is
  // the typed migration of ad-hoc vendor/*.vendor.hjson pins into one control
  // surface the `vendor` command drives. Every entry is planned + disabled by
  // default: nothing is fetched until a contributor runs `vendor sync <id>` (or
  // `--all`). Refs are intentionally left to the default branch here; pin each
  // to a commit SHA before it moves from "vendored" to "integrated". Domains
  // and PHY notes are the source of the AGENTS-core-platform-vendor-actives.md
  // substructure table. See AGENTS-vendor.md for behaviour + licensing scope.
  vendor: {
    root: "vendor",
    jobs: 4,
    shallow: true,
    controllers: [
      // --- compute: RVV / Ara (U10ᵇ) ----------------------------------------
      {
        id: "ara",
        description: "PULP Ara RVV 1.0 vector unit for CVA6 accelerator seam (U10ᵇ).",
        domain: "util",
        kind: "support",
        mechanism: "submodule",
        url: "https://github.com/pulp-platform/ara.git",
        path: "vendor/ara/upstream",
        license: "Solderpad-0.51 / Apache-2.0 (upstream)",
        status: "vendored",
        enabled: false, // opt-in: do not auto-fetch; tree present after `vendor sync ara`
        scanPaths: ["hardware", "src", "ara"],
        integrationSeam: "core/acc_dispatcher.sv + vendor/ara/Flist.ara; package cv64a6_server_math_v",
        phyNote: "Soft vector datapath; place as own clock/power island on ASIC.",
        architectureDoc: "architecture/ara-vector-attach.md",
      },
      // --- memory: DDR4/LPDDR controller + PHY -----------------------------
      {
        id: "litedram",
        description: "LiteDRAM DDR3/DDR4/LPDDR4 controller + FPGA PHYs (Migen-generated Verilog).",
        domain: "memory",
        kind: "controller+phy",
        mechanism: "submodule",
        url: "https://github.com/enjoy-digital/litedram.git",
        path: "vendor/litex/litedram",
        ref: "3cf585a60a37113f18a9f6c6f3ee774be521623e",
        license: "BSD-2-Clause",
        status: "vendored",
        enabled: false,
        scanPaths: ["litedram/core", "litedram/phy", "litedram/frontend", "litedram/gen.py"],
        integrationSeam: "corev_apu/src/g6lc_ai_litedram_wrap.sv (native user_port_native_0_* → AXI)",
        phyNote:
          "Controller is Migen; testharness uses gen.py --sim (LiteDRAMCoreSimPHY). FPGA PHY is USDDRPHY/K7DDRPHY or an ASIC hard macro. vendor scan of .sv/.v is empty until generate.",
        architectureDoc: "architecture/uncore/ddr4-controller.md",
      },
      // --- network: Ethernet MAC / NIC -------------------------------------
      {
        id: "verilog-ethernet",
        description: "Hand-written Verilog Ethernet MAC (MII/GMII/RGMII/XGMII); Corundum's base library.",
        domain: "network",
        kind: "controller",
        mechanism: "submodule",
        url: "https://github.com/alexforencich/verilog-ethernet.git",
        path: "vendor/forencich/verilog-ethernet",
        license: "MIT",
        status: "planned",
        enabled: false,
        scanPaths: ["rtl"],
        integrationSeam: "corev_apu/fpga/src (AXI-Stream ↔ AXI bridge)",
        phyNote:
          "MAC is on-die; external Ethernet PHY chip (e.g. RTL8211/DP83867) + magnetics + RJ45 on the board.",
        architectureDoc: "architecture/uncore/ethernet-controller.md",
      },
      {
        id: "liteeth",
        description: "LiteEth MAC + UDP/IP core (Migen-generated); alternative to verilog-ethernet.",
        domain: "network",
        kind: "controller",
        mechanism: "submodule",
        url: "https://github.com/enjoy-digital/liteeth.git",
        path: "vendor/litex/liteeth",
        license: "BSD-2-Clause",
        status: "planned",
        enabled: false,
        scanPaths: ["liteeth"],
        integrationSeam: "corev_apu/fpga/src",
        phyNote: "MAC on-die; external PHY on board.",
        architectureDoc: "architecture/uncore/ethernet-controller.md",
      },
      {
        id: "corundum",
        description: "Corundum 10/25/100G NIC (verilog-ethernet + verilog-pcie based); high-end networking.",
        domain: "network",
        kind: "controller",
        mechanism: "submodule",
        url: "https://github.com/corundum/corundum.git",
        path: "vendor/corundum/corundum",
        license: "BSD-2-Clause",
        status: "planned",
        enabled: false,
        scanPaths: ["fpga/common/rtl"],
        integrationSeam: "corev_apu (PCIe/AXI) — heavy; a stretch-goal NIC",
        phyNote: "MAC/PCS on-die; high-speed SerDes PHY is FPGA/ASIC vendor IP.",
        architectureDoc: "architecture/uncore/ethernet-controller.md",
      },
      // --- interconnect: PCIe root complex ---------------------------------
      {
        id: "verilog-pcie",
        description: "Hand-written Verilog PCIe DMA/host glue over vendor hard IP; NVMe/GPU expansion path.",
        domain: "interconnect",
        kind: "controller",
        mechanism: "submodule",
        url: "https://github.com/alexforencich/verilog-pcie.git",
        path: "vendor/forencich/verilog-pcie",
        license: "MIT",
        status: "planned",
        enabled: false,
        scanPaths: ["rtl"],
        integrationSeam: "corev_apu (AXI master/slave bridge to PCIe hard IP)",
        phyNote:
          "Controller glue is soft RTL; the PCIe SerDes PHY + link layer is a vendor hard block (Xilinx/Intel) on FPGA or DesignWare-class IP on ASIC. NVMe/GPU are PCIe endpoints reached through this + a Linux driver.",
        architectureDoc: "architecture/uncore/pcie-root-complex.md",
      },
      {
        id: "litepcie",
        description: "LitePCIe endpoint/DMA core (Migen-generated); alternative PCIe path for FPGA.",
        domain: "interconnect",
        kind: "controller",
        mechanism: "submodule",
        url: "https://github.com/enjoy-digital/litepcie.git",
        path: "vendor/litex/litepcie",
        license: "BSD-2-Clause",
        status: "planned",
        enabled: false,
        scanPaths: ["litepcie"],
        integrationSeam: "corev_apu (AXI bridge to PCIe hard IP)",
        phyNote: "Uses FPGA PCIe hard block + transceivers; ASIC needs a hard PCIe PHY.",
        architectureDoc: "architecture/uncore/pcie-root-complex.md",
      },
      // --- display: HDMI/DVI encoder ---------------------------------------
      {
        id: "hdmi",
        description: "hdl-util/hdmi: pure-SystemVerilog HDMI 1.4b TMDS transmitter (video + audio).",
        domain: "display",
        kind: "controller",
        mechanism: "submodule",
        url: "https://github.com/hdl-util/hdmi.git",
        path: "vendor/hdl-util/hdmi",
        license: "MIT",
        status: "planned",
        enabled: false,
        scanPaths: ["src"],
        integrationSeam: "corev_apu/fpga/src (framebuffer/AXI-VDMA ↔ TMDS)",
        phyNote:
          "TMDS encoder is on-die; board carries the HDMI connector and (often) an ESD/level-shift or re-driver (e.g. TPD12S016 / SN65DP159).",
        architectureDoc: "architecture/uncore/hdmi-display.md",
      },
      // --- storage: SATA / SD (+ NVMe over PCIe, see storage doc) ----------
      {
        id: "litesata",
        description: "LiteSATA AHCI-style SATA controller (Migen-generated).",
        domain: "storage",
        kind: "controller",
        mechanism: "submodule",
        url: "https://github.com/enjoy-digital/litesata.git",
        path: "vendor/litex/litesata",
        license: "BSD-2-Clause",
        status: "planned",
        enabled: false,
        scanPaths: ["litesata"],
        integrationSeam: "corev_apu (AXI) / corev_apu/fpga/src",
        phyNote: "Controller on-die; SATA SerDes PHY is FPGA transceiver / ASIC hard PHY.",
        architectureDoc: "architecture/uncore/storage-controllers.md",
      },
      {
        id: "litesdcard",
        description: "LiteSDCard SD/eMMC controller (Migen-generated).",
        domain: "storage",
        kind: "controller",
        mechanism: "submodule",
        url: "https://github.com/enjoy-digital/litesdcard.git",
        path: "vendor/litex/litesdcard",
        license: "BSD-2-Clause",
        status: "planned",
        enabled: false,
        scanPaths: ["litesdcard"],
        integrationSeam: "corev_apu (AXI) / corev_apu/fpga/src",
        phyNote: "Controller on-die; SD card slot + level shift on board.",
        architectureDoc: "architecture/uncore/storage-controllers.md",
      },
      // --- existing, already integrated (documented, not re-fetched) -------
      {
        id: "ariane-ethernet",
        description: "lowRISC RGMII 1G Ethernet already used by the Xilinx FPGA top (existing submodule).",
        domain: "network",
        kind: "controller",
        mechanism: "submodule",
        url: "https://github.com/lowRISC/ariane-ethernet.git",
        path: "corev_apu/fpga/src/ariane-ethernet",
        license: "SHL-0.51",
        status: "integrated",
        enabled: false,
        integrationSeam: "corev_apu/fpga/src/ariane_xilinx.sv",
        phyNote: "MAC on-die (FPGA); board RGMII PHY. Managed by .gitmodules, listed here for the map.",
        architectureDoc: "architecture/uncore/ethernet-controller.md",
      },
    ],
  },

  // Motherboard (corev-mb): no board is active by default so existing configs
  // and CI are untouched. `mb select <id>` sets activeBoard (via the gitignored
  // overlay) and adapts soc.coreConfig to the board's declared requirement.
  motherboard: {
    activeBoard: null,
    boardsRoot: "corev-mb/boards",
    architectureRoot: "corev-mb/architecture",
    libRoot: "corev-mb/lib",
    pcbParts: {
      mcpUrl: "https://pcbparts.dev/mcp",
      timeoutMs: 30000,
      retries: 2,
      // Under the managed workspace cache (gitignored), so re-queries are fast.
      cacheDir: ".cache/pcbparts",
      // Never hit the network unless a subcommand explicitly asks for it.
      requireExplicit: true,
      maxFixIterations: 4,
    },
    // `mb simulate`: discover ngspice on PATH; a missing simulator yields
    // `incomplete` results, never a pass.
    simulation: {
      ngspiceBin: null,
      timeoutSec: 120,
    },
  },

  physicalDesign: {
    flow: "none",
    constraintFiles: [],
    // sv-timing before STA, at the deep-pipeline budget the package documents
    // (10 FO4 = 4000 MHz at fo4_ps 20 / margin 0.2): -O3 multi-cut, 13 stages
    // per region, origin RHS rewrites, and --assume-clk (clk_i / rst_ni).
    // Assumed gate names do not prove a domain or legal data/control latency.
    // ALGORITHMS-EXPERTS Parts LI/LII separate frozen measurements, fresh
    // planner results and experimental arithmetic. A budget miss stops
    // mapping unless allowOverBudget is explicitly enabled for a study.
    // `timings sta-rtl --fo4 0` runs the live RTL instead;
    // `--emit-balance-mux-rtl` is opt-in via --svt-args.
    structural: {
      allowOverBudget: false,
      fo4Budget: 10,
      fo4Ps: 20,
      // A121: the probed platform FO4 is reported beside the budget, not
      // substituted for its unit unless asked.
      fo4PsFromPlatform: false,
      budgetMargin: 0.2,
      optLevel: "3",
      svtArgs: ["--opt-max-stages-per-region", "13", "--real-cut-feeds", "--assume-clk"],
      // Dial 11 at the -O3 preset (16 cells per FO4 of gain); the previous
      // run's calibration.tsv scales it per module. 24 trade-off rows listed.
      maxCellsPerFo4: 16,
      tradeoffRows: 24,
    },
  },

  // Technology optimization pass: OFF + "omitted" PDK by default, so every
  // existing config elaborates the generic, macro-protected tech-cell path and
  // CI is untouched. Arming needs BOTH technology.optimizationPass = true AND a
  // *.tech-spec.md doc under core/** or corev_apu/**; proprietary PDK views are
  // dropped under pdkRoot (gitignored). See AGENTS-technology.md / `cva6-build
  // tech`. The guard macro gates the RTL adaptation: undefined ⇒ generic path.
  technology: {
    optimizationPass: false,
    pdkMode: "omitted",
    activeTechnology: null,
    pdkRoot: "pd/pdk",
    areaRoots: ["pd/pdk/core", "pd/pdk/corev_apu"],
    specGlobs: ["core/**/*.tech-spec.md", "corev_apu/**/*.tech-spec.md"],
    guardMacro: "CVA6_TECH_OPT",
    protectedGlobs: ["pd/pdk/**"],
    requireExplicit: true,
  },

  // Per-change verification gate (AGENTS.md §0.2). One extracted OSS CAD Suite
  // supplies Verilator (lint/elab), SymbiYosys (bounded formal) and Yosys
  // (synthesis smoke); the sim stage reuses the regression suites above. The
  // suite root is relative to workspace/tooling and is fully gitignored.
  verify: {
    suite: {
      root: "oss-cad-suite",
      version: "2026-07-24",
    },
    flist: "core/Flist.cva6",
    // Global extras: empty so default targets stay free of opt-in IP deps.
    extraFlists: [],
    // Per-target extras: Ara RVV IP only when linting/synthing the _v package.
    // Requires `cva6-build vendor sync ara` (upstream tree + Flist.ara present).
    extraFlistsByTarget: {
      g6lc64_server_math_v: ["vendor/ara/Flist.ara"],
      // The uncore cache hierarchy is not reachable from top `cva6`, so a gate
      // run on this target would elaborate none of the L2/L3/prefetch path it
      // enables. Appending the cluster flist and retargeting the top below puts
      // the production wiring, including the direct L2-to-L3 abutment, under the
      // gate.
      g6lc64_ooo_server: ["corev_apu/Flist.cluster"],
      g6lc64_ooo_int2: ["corev_apu/Flist.cluster"],
      g6lc64_ooo_int2_l3: ["corev_apu/Flist.cluster"],
      g6lc64_ooo_int2_l3_v_ai: ["corev_apu/Flist.cluster", "vendor/ara/Flist.ara"],
      g6lc64_smt2_l3: ["corev_apu/Flist.cluster"],
      // In-order two-core non-inclusive L3 packages (M6): same reasoning — the
      // L2/L3 hierarchy is only reachable through the cluster lint top.
      g6lc64_server_math_l3: ["corev_apu/Flist.cluster"],
      g6lc64_stream8_l3: ["corev_apu/Flist.cluster"],
    },
    waiverFile: "verilator_config.vlt",
    top: "cva6",
    // RVV package needs typed accelerator interfaces for LSU/acc paths.
    topByTarget: {
      g6lc64_server_math_v: "g6lc_ara_lint_top",
      g6lc64_ooo_server: "g6lc_cluster_lint_top",
      g6lc64_ooo_int2: "g6lc_cluster_lint_top",
      g6lc64_ooo_int2_l3: "g6lc_cluster_lint_top",
      g6lc64_ooo_int2_l3_v_ai: "g6lc_cluster_lint_top",
      g6lc64_smt2_l3: "g6lc_cluster_lint_top",
      g6lc64_server_math_l3: "g6lc_cluster_lint_top",
      g6lc64_stream8_l3: "g6lc_cluster_lint_top",
    },
    // Synthesis still elaborates the cluster wiring via lint above, but the
    // four-core server cluster is not a practical yosys unit (`opt -fast`
    // ≈16 cells/min from ~292k cells), so its synth smoke runs the core-only
    // top. The uncore/cluster tops are covered by
    // verif/regress/remote/run_cluster_synth_review.py.
    synthTopByTarget: {
      g6lc64_ooo_server: "cva6",
    },
    // The server's g6lc_iq (NR_SB_ENTRIES=64 × issue-depth predicate loops)
    // exhausts slang's default 4000-op unroll tally during read_slang.
    synthSlangArgsByTarget: {
      g6lc64_ooo_server: ["--unroll-limit=262144"],
    },
    // `opt -fast`'s OPT_MERGE pass is asymptotic on the server core (~11
    // merges/min from ~273k cells, no convergence observed over 6h), and the
    // full `check -assert` on the un-merged 287k-cell netlist falls back to
    // the bit-level loop TopoSort and is OOM-killed at 118 GB. The server
    // smoke therefore reports `stat` first and asserts the latch/SR check
    // only (`check -latchonly`): inferred latches are what the smoke exists
    // for; the loop/driver check for this profile is owed on a bigger host.
    synthPassesByTarget: {
      g6lc64_ooo_server: ["proc", "opt_clean", "stat", "check -latchonly -assert"],
    },
    // Default gate: full-feature 64-bit + minimal 32-bit. Production-heavy
    // packages (g6lc64_ooo / ooo_server, server_math, smt2, spec_deep) are
    // opt-in so every PR stays fast:
    //   cva6-build verify --target g6lc64_ooo_server
    //   cva6-build test --suite ooo-l3-tests
    targets: ["cv64a6_imafdc_sv39", "cv32a65x"],
    // Strict qualification profiles: `verify --sim --qualification <name>`.
    // Each requirement names a remote-proxy suite, the evidence kind it must
    // produce, the DUT top, and the build manifest the run must be bound to.
    // Refresh the manifest after every source/config change:
    //   python3 verif/regress/remote/testharness_proxy.py build B \
    //     --manifest-out remote-runs/builds/work-ver-smt2-fw64-B.manifest.json
    qualifications: {
      "smt2-cookie": {
        targets: {
          g6lc64_smt2: [
            {
              suite: "qual-soft-ladder-osbi",
              kind: "rtl-core",
              top: "ariane_testharness",
              buildManifest: "remote-runs/builds/work-ver-smt2-fw64-B.manifest.json",
            },
          ],
        },
      },
      // Foundation profile: stream8 multicore envelope + the SMT2 control.
      // Refresh manifests first:
      //   proxy build B --target g6lc64_stream8 --verlib work-ver-stream8 \
      //     --manifest-out remote-runs/builds/work-ver-stream8.manifest.json
      //   proxy build B --manifest-out remote-runs/builds/work-ver-smt2-fw64-B.manifest.json
      "perf-foundation": {
        targets: {
          g6lc64_stream8: [
            {
              suite: "qual-stream8-minis",
              kind: "rtl-cluster",
              top: "ariane_testharness",
              buildManifest: "remote-runs/builds/work-ver-stream8.manifest.json",
            },
          ],
          g6lc64_smt2: [
            {
              suite: "qual-soft-ladder-osbi",
              kind: "rtl-core",
              top: "ariane_testharness",
              buildManifest: "remote-runs/builds/work-ver-smt2-fw64-B.manifest.json",
            },
          ],
        },
      },
    },
    // Mirrors the accepted Verilator flag set in the repo-root Makefile
    // (`verilate_command`): -Wall with the project's long-standing waivers, and
    // PINMISSING/IMPLICIT promoted to errors. -Wno-fatal keeps Verilator's exit
    // code clean so the gate below can judge warnings against a baseline.
    lintArgs: [
      "--no-timing",
      "-Wall",
      "-Werror-PINMISSING",
      "-Werror-IMPLICIT",
      "-Wno-fatal",
      "-Wno-PINCONNECTEMPTY",
      "-Wno-ASSIGNDLY",
      "-Wno-DECLFILENAME",
      "-Wno-UNUSED",
      "-Wno-UNOPTFLAT",
      "-Wno-BLKANDNBLK",
      "-Wno-style",
    ],
    // Synthesis does not consume SVA. HPDCACHE_ASSERT_OFF is the hpdcache IP's
    // own guard (see hpdcache/rtl/src/common/hpdcache_fxarb.sv); SYNTHESIS is
    // the conventional macro. Neither is defined for lint or simulation.
    synthDefines: ["HPDCACHE_ASSERT_OFF", "SYNTHESIS"],
    // U5 OoO bounded formal scaffolds (architecture/remaining-upgrade-sequence.md
    // next-work #3; AGENTS-specs-to-impl.md "OoO formal"). Self-contained prop
    // modules under core/ooo/formal/ — do not require full-core elaboration.
    formalTasks: [
      "core/ooo/formal/g6lc_ooo_freelist.sby",
      "core/ooo/formal/g6lc_ooo_rob.sby",
      "core/ooo/formal/g6lc_ooo_cancel.sby",
      "core/ooo/formal/g6lc_ooo_rename.sby",
      // T1: the program-order key and the LSQ alias-validation scan against the
      // live g6lc_lsq under a scoreboard-window model (abc bmc3, 74 asserts).
      "core/ooo/formal/g6lc_ooo_age.sby",
      // g6lc_ooo_rename_cover.sby is path-checked only: local yices cover PASS
      // (alloc/dual/exhaust/ckpt); testharness has no yices and z3 timed out.
      // Fetch bounded formal (M2 in architecture/AGENTS-g6lc-opensbi-dev-heuristics.md
      // section 5). `core/fetch_B/g6lc_fetch_pkg.sv` is already pure functions, so
      // invariants I3/I5 (leftover), I2/I7 (packet order) and I8 (redirect
      // priority) are proof obligations over a closed tuple rather than soak
      // candidates. These are the L2 rung of the feedback-latency ladder: a
      // violation is a counterexample in seconds instead of a firmware pin ten
      // million cycles downstream.
      // SI island GEMM sequencer: flat-panel pitch/capacity, row disjointness, burst
      // length, DRAM stripe cap and resident-B slot placement over the pure functions
      // of g6lc_ai_island_cfg_pkg the sequencer's address paths call. Swept over the
      // 8-lane bench and the 512-lane live geometries (WP2 of the SI scaling plan).
      "corev_apu/ai_island/formal/g6lc_ai_gemm_flat.sby",
      "core/fetch_B/formal/g6lc_fetch_align.sby",
      "core/fetch_B/formal/g6lc_fetch_order.sby",
      "core/fetch_B/formal/g6lc_fetch_redirect.sby",
      // T23: the prediction-time checkpoint buffer (g6lc_bp_ckpt) as a unit --
      // own-entry identity against an independent position model (bmc 14 /
      // cover 18, abc bmc3 + z3). The fetch_B tasks elaborate BPCkptDepth 0,
      // so this is the buffer's only formal gate.
      "core/frontend/formal/g6lc_bp_ckpt.sby",
      // SMT-facing fetch contracts: I4/R1 packet provenance, I8 commit-hart
      // filter, I10 switch progress. `en.restore` / `en_smt` are free inputs,
      // so one run proves both the T=1 and T>1 envelopes.
      "core/fetch_B/formal/g6lc_fetch_smt.sby",
      // Geometry contract, swept: FW=32/64/128/256 with RVC and 64/128 without.
      // This is the one fetch proof that pins a geometry, so it is a multi-task
      // sweep; every other fetch proof is geometry-free by construction.
      "core/fetch_B/formal/g6lc_fetch_geo.sby",
      // Against the LIVE instr_realign (not the pure functions): I1/I2
      // no-fabricate versus the actual window data, and I4 per-hart leftover
      // isolation. Both quantify over module state or the I$ line, which a
      // pure-function proof cannot express. Runs in the smt2 configuration.
      "core/fetch_B/formal/g6lc_fetch_realign.sby",
      // I6 as NON-INTERFERENCE: two live instr_queue copies, identical
      // control, different raw instruction payloads, identical control
      // outputs. "Head selection must not depend on opcode/rd/FU" is an
      // information-flow claim, so no single-trace assertion can witness it.
      "core/fetch_B/formal/g6lc_fetch_iq.sby",
      // I6 clause 1: FIFO insertion order (discharges IQ pseq_monotone), then
      // live-queue age-select / monotone issue.
      "core/fetch_B/formal/cva6_fifo_v3_order.sby",
      // T3: fetch-response ownership by request token against the live
      // frontend with an independent I$ ledger; stimulus enters through ports.
      "core/fetch_B/formal/g6lc_fetch_token.sby",
      // M3: hart-blind frontend state vs SMT restore — an accepted restore
      // must leave no pre-restore entry in the FTQ and must leave the loop
      // buffer unarmed. Bounds the FtqDepth=8/LoopBufEn=1 two-hart uplift.
      "core/fetch_B/formal/g6lc_fetch_restore.sby",
    ],
    formal: {
      // null = one sby process per host core, and tasks dispatched concurrently.
      // These proofs are small and numerous, so wall time is dominated by how
      // many run at once, not by any single solver call.
      jobs: null,
      taskJobs: null,
      // Keep solver working directories off a mounted host filesystem. On WSL a
      // workdir under /mnt/<drive> (DrvFs) is markedly slower and was observed
      // to destabilise the VM; `null` here means "beside the .sby file", which
      // the runner overrides with a workspace path when the repo is on /mnt.
      workdirRoot: null,
      remote: false,
      remoteHost: null,
    },
    simSuites: ["smoke-cv64a6", "smoke-cv32a65x"],
    stages: { lint: true, formal: true, sim: true, synth: true },
    // Measured 2026-07-24 with the flag set above. Dominated by vendored cvfpu
    // and cache IP: WIDTHEXPAND 207, ASCRANGE 101, WIDTHTRUNC 72, SELRANGE 61,
    // LATCH 38. New RTL must not push these up.
    warningBaseline: {
      // 483 at the 2026-07-24 measurement; ratcheted to 482 when U8a's explicit
      // mhpmevent WARL slice removed a WIDTHTRUNC warning; ratcheted to 481
      // when U7a landed; 482 with U1 TAGE-lite; 483 with U3 I$ way-predictor.
      // cv32a65x: was 138 when g6lc_* instances failed to elaborate (under-count);
      // re-measured 2026-08-06 after g6lc instance rename (full elab): 146.
      cv64a6_imafdc_sv39: 483,
      cv32a65x: 146,
    },
    // Remote route, measured 2026-09-16 across repeated runs in one session and
    // stable at these values throughout the HPDCACHE invalidation-retention work
    // (the D$ read-response path changed on every one of these targets, and the
    // counts did not move). Recorded because an UNSET baseline means warnings are
    // not gated at all on the remote route — the gate says so on every run
    // ("NO remote baseline recorded, warnings not gated"), which is a hole, not a
    // default: a change that added twenty warnings would still have passed.
    //
    // Deliberately NOT copied from `warningBaseline` above: the builder's
    // Verilator emits a different diagnostic set (8/54 here versus 483/146
    // locally), so transferring those numbers would hide real regressions under a
    // much larger accepted count. Lower these whenever a change removes warnings;
    // never raise one without saying why.
    warningBaselineRemote: {
      cv64a6_imafdc_sv39: 8,
      cv32a65x: 54,
      g6lc64_stream8: 7,
      // Raised 4 -> 36 (2026-10-03): the +smt_stats drain/stall dumps in
      // core/cva6.sv (N1d/T10g, translate_off) add WIDTH* warnings on every
      // drained multi-hart target; the server had not elaborated since the
      // probe landed (FP-3/T12), so the old count predates it. 0 errors.
      g6lc64_ooo_server: 36,
      g6lc64_server_math: 7,
      // First full-core OoO configuration that legally elaborates: g6lc64_ooo
      // and _server both trip check_cfg (FpPresent / NrHarts>1), so this is the
      // only OoO target whose warning count can be gated end to end today.
      g6lc64_ooo_int: 11,
      // Two-core COH_OOO cluster lint (g6lc_cluster_lint_top), measured on the
      // promotion archive gate ooocoh-promoted-int2-r5: WIDTH* only.
      g6lc64_ooo_int2: 24,
      // L3 variants: cluster top, same file set as int2 plus g6lc_l3_top inside
      // the cluster (non-inclusive 1 MiB). Baselines measured on the Phase 2
      // archive gates ooocoh-p2-gate-int2l3-r1 / ooocoh-p2-gate-smt2l3-r1.
      // Raised 25 -> 29 (2026-10-03): same +smt_stats dump WIDTH* warnings as
      // the server above (N1d/T10g); measured 29w/0e on every remote lint
      // since the N1d gate (ooocoh-n1d-*, fp2, t13c, t16fix).
      g6lc64_ooo_int2_l3: 29,
      g6lc64_ooo_int2_l3_v_ai: 29,
      g6lc64_smt2_l3: 5,
      // In-order two-core L3 packages (M6): cluster top, measured on the M6
      // archive gates ooocoh-m6-gate-s8l3-r1 / ooocoh-m6-gate-sml3-r1.
      g6lc64_stream8_l3: 9,
      g6lc64_server_math_l3: 9,
    },
    failOnMissingBaseline: false,
  },

  // Compartmentalized diagnostics: each test owns Verilator surface / probe caps.
  // Run: `cva6-build diag run` or `probe diag`. Not a substitute for full verify.
  diagnostics: {
    defaultCompartments: ["host", "core"],
    tests: [
      // --- host: probe-style capability gates (no Verilator) ---------------
      {
        id: "diag-host-bun",
        description: "Bun runtime on PATH (build-platform CLI).",
        compartment: "host",
        kind: "probe-cap",
        probeCaps: ["bun"],
      },
      {
        id: "diag-host-git",
        description: "git on PATH (submodules / vendor).",
        compartment: "host",
        kind: "probe-cap",
        probeCaps: ["git"],
      },
      {
        id: "diag-host-shell",
        description: "bash or pwsh available for regress scripts.",
        compartment: "host",
        kind: "probe-cap",
        probeCaps: ["bash"],
        optional: true,
      },
      {
        id: "diag-host-wsl",
        description: "WSL on Windows for Spike / R3 cosim (n/a on Linux).",
        compartment: "host",
        kind: "probe-cap",
        probeCaps: ["linux-or-wsl"],
      },
      // --- core: ISA red lines as code (M3) --------------------------------
      // architecture/firmware-boot-principles.md section E lists five classes
      // that CF-0 reverted and that must not be re-landed. Prose did not hold:
      // the commit value filter came back, and the bootrom was then edited to
      // work around it. A prohibition that lives only in prose is not a
      // prohibition, so it runs by default (`core` is in defaultCompartments).
      {
        id: "diag-isa-red-lines",
        description: "ISA red lines (firmware-boot-principles section E) absent from core RTL.",
        compartment: "core",
        kind: "source-scan",
        sourceScan: {
          roots: ["core"],
          extensions: [".sv", ".svh"],
          exclude: [
            "core/cache_subsystem/hpdcache",
            "core/fpu",
            "core/cvfpu",
            "core/ooo/formal",
            "core/fetch_B/formal",
          ],
          forbid: [
            {
              id: "RL-COMMIT-VALUE",
              // A commit write disabled by a test on that write's own result.
              pattern:
                "commit_instr_i\\[[^\\]]*\\]\\.result\\[[^;{]{0,80}\\)[^;{]{0,40}we_(gpr|fpr)_o\\[[^\\]]*\\] = 1'b0",
              rationale:
                "Commit value filter: a control decision (whether an architectural write happens) taken from a data value. Speculation visibility channel 5; not expressible over any closed tuple, which is the tell that it is a filter and not a contract. A config gate does not launder it.",
              remedy:
                "Fix the mechanism that made the filter look necessary: squash membership, forwarding transparency, or redirect priority.",
            },
            {
              id: "RL-CANCEL-WB",
              // A GPR/FPR write forced on for an entry the scoreboard dropped.
              // The lookbehind matters: `!commit_drop_i[..]` guarding a write is
              // the CORRECT polarity (write only when not dropped) and must not
              // trip. Only an un-negated drop reaching a write is the red line.
              pattern:
                "(?<![!~])commit_drop_i\\[[^\\]]*\\][^;{]{0,300}we_(gpr|fpr)_o\\[[^\\]]*\\] = 1'b1",
              rationale:
                "Cancelled writeback: a squashed operation performs an architectural write (visibility channel 1). If a use observes a stale destination the defect is the squash window or the issue-stage RAW interlock, not the retire.",
              remedy:
                "Widen or correct the squash window; do not resurrect the write at commit.",
            },
            {
              id: "RL-RESOLVE-PMA",
              // Mispredict suppressed because the target misses an exec region.
              pattern:
                "is_mispredict[^;{]{0,200}is_inside_\\w*regions|is_inside_execute_regions[^;{]{0,200}is_mispredict",
              rationale:
                "Resolve-by-PMA: branch resolution is architectural and must not consult a physical-memory attribute. Prediction may be filtered (I19/I21); resolution may not (I11).",
              remedy:
                "Move the fetchability test to the predict path (predict_fetchable) and leave resolve unconditional.",
            },
            {
              id: "RL-FWD-BY-VALUE",
              // Operand source (RF vs forward) chosen by a property of the value.
              pattern:
                "forward_rs\\d\\[[^\\]]*\\][^;{]{0,300}(exec_region_base|is_inside_\\w*regions|page_zero)",
              rationale:
                "Forward-by-value: whether an operand comes from the register file or the forwarding network is decided by inspecting the forwarded value (page-zero / PMA / execute-region). Visibility channel 5, and it silently corrupts any program whose legitimate data happens to look like an address.",
              remedy:
                "Make forwarding transparent. If a forwarded value is wrong, the defect is the squash window or the writeback ordering that produced it.",
            },
            {
              id: "RL-SQUASH-EXEMPT",
              // Keep-by-register / keep-by-immediate exemption lists.
              pattern: "g6lc_sb_keep::",
              rationale:
                "Squash exemption list: keep-by-register/immediate/FU. An exemption list patches visibility channels 1 and 2 one instruction at a time while the actual defect is a wrong squash window, which no per-register clause can reach. A-only; it must not migrate.",
              remedy:
                "Correct the squash window itself; retire the keep list rather than extending it.",
            },
          ],
          allow: [
            {
              path: "core/smt_legacy/",
              id: "RL-SQUASH-EXEMPT",
              note:
                "A-path oracle only (firmware-boot-principles section E: 'A-only and must not migrate'). Retires with the smt_legacy frontend.",
            },
            {
              path: "core/scoreboard.sv",
              id: "RL-SQUASH-EXEMPT",
              note:
                "Pre-existing debt: the shared scoreboard still consults the A-path keep list. Owed artifact is a squash-window contract at the EX->commit boundary; tracked in AGENTS-todo.md.",
            },
            {
              path: "core/smt/g6lc_issue_barrier.sv",
              id: "RL-SQUASH-EXEMPT",
              note:
                "Recorded debt (2026-09-30): the SMT2 issue barrier consults the A-path keep list at five sites since e64864263 (dual-hart OpenSBI boot). Section E says the list must not migrate; the owed artifact is the squash-window contract that retires it together with core/scoreboard.sv. Do not extend. Tracked in AGENTS-todo.md.",
            },
            {
              path: "core/issue_read_operands.sv",
              id: "RL-SQUASH-EXEMPT",
              note:
                "A-path only: every g6lc_sb_keep call site here is inside `ifndef G6LC_FETCH_B`, so B compiles without them. Retires with smt_legacy. Do not extend, and do not let one escape the guard.",
            },
            {
              path: "core/issue_read_operands.sv",
              id: "RL-FWD-BY-VALUE",
              note:
                "A-path only (`ifndef G6LC_FETCH_B`): g6lc_sb_keep::exec_region_base falls back to the RF when a forwarded rs2 looks like an execute-region base. This is section E 'Forward-by-value' verbatim and is why B must never inherit it.",
            },
          ],
        },
      },
      {
        id: "diag-fw-accommodation",
        description: "Firmware/bootrom sources not edited to work around an RTL mechanism.",
        compartment: "core",
        kind: "source-scan",
        sourceScan: {
          // The cheapest red-line detector in the repo: if firmware source had
          // to change to suit the RTL, the RTL is the defect and the firmware
          // edit is a peel in disguise. Firmware is a witness, not a variable.
          roots: ["corev_apu/bootrom", "software/smt2-linux"],
          extensions: [".S", ".s", ".c", ".h"],
          forbid: [
            {
              id: "FW-ACCOMMODATION",
              pattern:
                "(#|//)[^\\n]{0,200}?(commit filter|we_gpr|does not forward|issue pipe|drain the (issue )?pipe|SMT2 issue|scoreboard (does|will) not|fetch_B|leftover)",
              flags: "i",
              rationale:
                "A firmware or bootrom comment names an RTL mechanism, which means the program was changed to avoid it. The avoided encoding is legal RISC-V: every other program that uses it is still broken, and no test will show it.",
              remedy:
                "Revert the firmware edit and fix the RTL mechanism it was avoiding.",
            },
          ],
        },
      },
      // --- core: default verify surface (imafdc) ---------------------------
      {
        id: "diag-core-lint-imafdc",
        description: "Verilator --lint-only for cv64a6_imafdc_sv39 (default top cva6).",
        compartment: "core",
        kind: "verilator-lint",
        tools: ["verilator"],
        verilator: {
          target: "cv64a6_imafdc_sv39",
          // inherit verify.lintArgs + baseline
        },
      },
      {
        id: "diag-core-lint-cv32a65x",
        description: "Verilator lint of minimal 32-bit package (elaboration hygiene).",
        compartment: "core",
        kind: "verilator-lint",
        tools: ["verilator"],
        verilator: {
          target: "cv32a65x",
        },
      },
      {
        id: "diag-core-flist",
        description: "core/Flist.cva6 and verilator_config.vlt present.",
        compartment: "core",
        kind: "path-check",
        paths: ["core/Flist.cva6", "verilator_config.vlt", "core/include/config_pkg.sv"],
      },
      // --- smt2: dual-hart package (own TARGET_CFG) ------------------------
      {
        id: "diag-smt2-paths",
        description: "SMT2 config package + dual-hart DTS artifacts.",
        compartment: "smt2",
        kind: "path-check",
        paths: [
          "core/include/g6lc64_smt2_config_pkg.sv",
          "corev_apu/bootrom/ariane-smt2.dts",
          "verif/regress/smt-linux-r3-cosim.sh",
        ],
      },
      {
        // WP4 SMT2+SI: the two-hart SI package and its DTS (strict boot + boot-load bench).
        id: "diag-smt2-ai-paths",
        description: "SMT2+SI config package, DTS, dual-issue mini and two-hart bench on disk.",
        compartment: "smt2",
        kind: "path-check",
        paths: [
          "core/include/g6lc64_smt2_ai_config_pkg.sv",
          "corev_apu/bootrom/ariane-smt2-ai.dts",
          "verif/tests/custom/ai/mini_ai_dual_issue.S",
          "verif/tests/custom/ai/ai_bench_smt2.S",
        ],
      },
      {
        // Residual scaffold P0: scripts + docs present (not a sim gate).
        id: "diag-soft-ladder-paths",
        description:
          "Soft-ladder residual scaffold: suite drivers + architecture map + oracle path.",
        compartment: "residual",
        kind: "path-check",
        paths: [
          "verif/regress/soft-ladder-di-regress.sh",
          "verif/regress/soft-ladder-opensbi-soak.sh",
          "architecture/multi-threading/soft-ladder/README.md",
          "software/smt2-linux/soft-ladder/mk_plat_skip.py",
        ],
      },
      {
        id: "diag-smt2-ai-tensor-track",
        description:
          "SMT2×ai-tensor staged track driver + architecture map (fast iteration).",
        compartment: "residual",
        kind: "path-check",
        paths: [
          "verif/regress/smt2-ai-tensor-track.sh",
          "architecture/multi-threading/smt2-ai-tensor-linux.md",
          "architecture/multi-threading/smt2-bringup.md",
          "ai-tensor/AGENTS.md",
        ],
      },
      {
        id: "diag-smt2-lint",
        description: "Verilator lint of g6lc64_smt2 (NrHarts=2 package).",
        compartment: "smt2",
        kind: "verilator-lint",
        tools: ["verilator"],
        optional: true,
        verilator: {
          target: "g6lc64_smt2",
          // SMT2 may add warnings; own budget so core baseline is not polluted.
          warningBudget: 600,
          // SL-W gate-6: test the fixup queue without the VoidKeep containment.
        },
      },
      // --- smt2: combinational-loop visibility ------------------------------
      // `verify.lintArgs` carries `-Wno-UNOPTFLAT` project-wide, which silences
      // the ENTIRE combinational-loop class. That waiver is defensible for the
      // vendored IP it was added for, but it also means the fetch plane cannot
      // see a loop it introduces -- and a loop is an AGENTS.md section 0
      // violation (the `g6lc_icache` vaddr_d -> cl_hit -> dreq_o.ready -> vaddr_d
      // loop was found and fixed by hand, not by lint). Verilator honours the
      // LAST -W flag, so appending `-Wwarn-UNOPTFLAT` re-enables it for this
      // diagnostic only, leaving the main gate's baseline untouched.
      //
      // Optional because the count is not yet ratcheted: treat it as a report,
      // and do not add a new loop on top of whatever it shows.
      {
        id: "diag-smt2-comb-loops",
        description: "Combinational loops (UNOPTFLAT) in g6lc64_smt2, un-waived.",
        compartment: "smt2",
        kind: "verilator-lint",
        tools: ["verilator"],
        optional: true,
        verilator: {
          target: "g6lc64_smt2",
          lintArgs: ["-Wwarn-UNOPTFLAT"],
          warningBudget: null,
        },
      },
      {
        id: "diag-smt2-payload",
        description: "OpenSBI fw_payload.elf present (R3a).",
        compartment: "smt2",
        kind: "path-check",
        optional: true,
        paths: ["build-platform/workspace/smt2-linux/fw_payload.elf"],
      },
      {
        id: "diag-smt2-caps",
        description: "Probe caps for dual-hart residual path.",
        compartment: "smt2",
        kind: "probe-cap",
        optional: true,
        probeCaps: ["riscv-gcc", "opensbi-smt2"],
      },
      // --- ooo: formal props present (path) + package lint -----------------
      {
        id: "diag-ooo-formal-paths",
        description: "OoO formal property packages on disk.",
        compartment: "ooo",
        kind: "path-check",
        paths: [
          "core/ooo/formal/g6lc_ooo_freelist.sby",
          "core/ooo/formal/g6lc_ooo_rob.sby",
          "core/ooo/formal/g6lc_ooo_rename.sby",
          "core/ooo/formal/g6lc_ooo_rename_cover.sby",
          "core/ooo/formal/g6lc_ooo_age.sby",
          "core/ooo/formal/g6lc_ooo_age_props.sv",
        ],
      },
      // --- core: fetch bounded formal present (L2 rung) --------------------
      {
        id: "diag-ai-formal-paths",
        description: "SI island bounded-formal property packages on disk (flat panel, stripe cap, slots).",
        compartment: "core",
        kind: "path-check",
        paths: [
          "corev_apu/ai_island/formal/g6lc_ai_gemm_flat.sby",
          "corev_apu/ai_island/formal/g6lc_ai_gemm_flat_props.sv",
        ],
      },
      {
        id: "diag-fetch-formal-paths",
        description: "Fetch bounded-formal property packages on disk (I3/I5, I2/I7, I8).",
        compartment: "core",
        kind: "path-check",
        paths: [
          "core/fetch_B/formal/g6lc_fetch_align.sby",
          "core/fetch_B/formal/g6lc_fetch_align_props.sv",
          "core/fetch_B/formal/g6lc_fetch_order.sby",
          "core/fetch_B/formal/g6lc_fetch_order_props.sv",
          "core/fetch_B/formal/g6lc_fetch_redirect.sby",
          "core/fetch_B/formal/g6lc_fetch_redirect_props.sv",
          "core/fetch_B/formal/g6lc_fetch_smt.sby",
          "core/fetch_B/formal/g6lc_fetch_smt_props.sv",
          "core/fetch_B/formal/g6lc_fetch_geo.sby",
          "core/fetch_B/formal/g6lc_fetch_geo_props.sv",
          "core/fetch_B/formal/g6lc_fetch_token.sby",
          "core/fetch_B/formal/g6lc_fetch_token_props.sv",
          "core/fetch_B/formal/g6lc_fetch_realign.sby",
          "core/fetch_B/formal/g6lc_fetch_realign_props.sv",
          "core/fetch_B/formal/g6lc_fetch_iq.sby",
          "core/fetch_B/formal/g6lc_fetch_iq_props.sv",
        ],
      },
      {
        id: "diag-ooo-lint",
        description: "Verilator lint of g6lc64_ooo config package.",
        compartment: "ooo",
        kind: "verilator-lint",
        tools: ["verilator"],
        optional: true,
        verilator: {
          target: "g6lc64_ooo",
          warningBudget: 650,
        },
      },
      {
        // g6lc64_ooo trips check_cfg's !(OoOEn && FpPresent) guard because it
        // sets RVF/RVD=1. This integer-only package is the OoO configuration
        // that legally elaborates today, so it is the one that can be linted
        // end to end rather than refused.
        id: "diag-ooo-int-lint",
        description: "Verilator lint of the legal integer-only g6lc64_ooo_int package.",
        compartment: "ooo",
        kind: "verilator-lint",
        tools: ["verilator"],
        optional: true,
        verilator: {
          target: "g6lc64_ooo_int",
          warningBudget: 650,
        },
      },
      {
        // T6a: integer multi-hart OoO under the drained SMT2 handoff. RVF/RVD=0
        // keeps FpPresent=0, so this is the multi-hart OoO package that legally
        // elaborates (g6lc64_smt2+OoOEn with FP trips the fp_mh guard).
        id: "diag-smt2-ooo-int-lint",
        description: "Verilator lint of the integer-only SMT2 OoO g6lc64_smt2_ooo_int package.",
        compartment: "ooo",
        kind: "verilator-lint",
        tools: ["verilator"],
        optional: true,
        verilator: {
          target: "g6lc64_smt2_ooo_int",
          warningBudget: 650,
        },
      },
      {
        id: "diag-ooo-int2-lint",
        description: "Verilator lint of the two-core integer OoO coherence g6lc64_ooo_int2 package.",
        compartment: "ooo",
        kind: "verilator-lint",
        tools: ["verilator"],
        optional: true,
        verilator: {
          target: "g6lc64_ooo_int2",
          warningBudget: 650,
        },
      },
      {
        id: "diag-ooo-int2-l3-lint",
        description: "Verilator lint of the two-core OoO non-inclusive L3 g6lc64_ooo_int2_l3 package.",
        compartment: "ooo",
        kind: "verilator-lint",
        tools: ["verilator"],
        optional: true,
        verilator: {
          target: "g6lc64_ooo_int2_l3",
          warningBudget: 650,
        },
      },
      {
        id: "diag-ooo-int2-l3-v-ai-lint",
        description:
          "Verilator lint of OoO+L2+L3+RVV/Ara+island seam-I package g6lc64_ooo_int2_l3_v_ai.",
        compartment: "ooo",
        kind: "verilator-lint",
        tools: ["verilator"],
        optional: true,
        verilator: {
          target: "g6lc64_ooo_int2_l3_v_ai",
          warningBudget: 800,
        },
      },
      {
        id: "diag-smt2-l3-lint",
        description: "Verilator lint of the single-core SMT2 non-inclusive L3 g6lc64_smt2_l3 package.",
        compartment: "ooo",
        kind: "verilator-lint",
        tools: ["verilator"],
        optional: true,
        verilator: {
          target: "g6lc64_smt2_l3",
          warningBudget: 650,
        },
      },
      // --- ai: island / matrix / DRAM channels / tensor / qemu -------------
      {
        id: "diag-ai-cfg-paths",
        description:
          "Xg6lcai config + shared DramChannels RTL (cores + L2 + island slave).",
        compartment: "ai",
        kind: "path-check",
        paths: [
          "core/include/g6lc64_ai_config_pkg.sv",
          "corev_apu/include/g6lc_ai_island_cfg_pkg.sv",
          "corev_apu/src/g6lc_ai_dram_backend.sv",
          "corev_apu/src/g6lc_ai_dram_channels.sv",
          "corev_apu/src/g6lc_ai_litedram_wrap.sv",
          "corev_apu/ai_island/g6lc_ai_dram_timing.sv",
          "core/cvxif_g6lc_ai/g6lc_ai_coprocessor.sv",
        ],
      },
      {
        id: "diag-ai-island-paths",
        description: "Island TBs + directed scripts for wrap / channels / S4.",
        compartment: "ai",
        kind: "path-check",
        paths: [
          "verif/tb/ai_island/tb_g6lc_ai_atomics_aw.sv",
          "verif/tb/ai_island/tb_g6lc_axi_lrsc.sv",
          "verif/tb/ai_island/run-dram-atomics.sh",
          "corev_apu/src/g6lc_axi_lrsc.sv",
          "corev_apu/src/g6lc_axi_atomics_wrap.sv",
          "verif/tb/ai_island/tb_g6lc_ai_litedram_wrap.sv",
          "verif/tb/ai_island/run-litedram-wrap.sh",
          "verif/tb/ai_island/tb_g6lc_ai_dram_channels.sv",
          "verif/tb/ai_island/run-dram-channels.sh",
          "verif/tb/ai_island/nch-from-env.inc.sh",
          "verif/regress/ai-dram-stripe.sh",
          "verif/tb/ai_island/run-dram-timing.sh",
          "verif/regress/ai-matrix-directed.sh",
          "verif/regress/ai-config-smoke.sh",
          "verif/tests/custom/ai/ai_s4_mshr_xbar_smoke.S",
          "architecture/uncore/dram-channel-scaling.md",
          "architecture/ai-matrix/hard-tests.md",
        ],
      },
      {
        id: "diag-ai-remote-proxy",
        description:
          "Remote testharness SI flavours (ai/ai-dt/ai-d1/ai-d*) + S4 driver.",
        compartment: "ai",
        kind: "path-check",
        paths: [
          "verif/regress/remote/testharness_proxy.py",
          "verif/regress/remote/s4-mshr-xbar.sh",
          "verif/regress/ai-matrix-build-harness.sh",
          "architecture/multi-threading/testharness-proxy.md",
        ],
      },
      {
        id: "diag-ai-tensor-paths",
        description: "ai-tensor host package + spawn script (tensor CLI).",
        compartment: "ai",
        kind: "path-check",
        optional: true,
        paths: [
          "ai-tensor/AGENTS.md",
          "monorepo-soak/run-ai-tensor.sh",
          "architecture/ai-matrix/frameworks-virt-pcie.md",
        ],
      },
      {
        id: "diag-ai-qemu-bridge",
        description:
          "g6lc_qemu SI bridge (higher-level Linux emulation, not Variane evidence).",
        compartment: "ai",
        kind: "path-check",
        optional: true,
        paths: [
          "g6lc_qemu/tools/g6q.py",
          "g6lc_qemu/tools/ai_tensor_bridge.py",
          "g6lc_qemu/architecture/AI_BRIDGE.md",
          "verif/regress/ai-qemu-linux.sh",
        ],
      },
      {
        id: "diag-ai-lint",
        description: "Verilator lint of g6lc64_ai config package (optional, like ooo).",
        compartment: "ai",
        kind: "verilator-lint",
        tools: ["verilator"],
        optional: true,
        verilator: {
          target: "g6lc64_ai",
          warningBudget: 700,
        },
      },
      // --- apu / ara residual ----------------------------------------------
      {
        id: "diag-ara-flist",
        description: "Ara Flist present when RVV path is in-tree.",
        compartment: "apu",
        kind: "path-check",
        optional: true,
        paths: ["vendor/ara/Flist.ara", "verif/tb/g6lc_ara_lint_top.sv"],
      },
      {
        id: "diag-ara-lint",
        description: "Verilator lint of server_math_v with Ara extras (own flist/top).",
        compartment: "apu",
        kind: "verilator-lint",
        tools: ["verilator"],
        optional: true,
        verilator: {
          target: "g6lc64_server_math_v",
          top: "g6lc_ara_lint_top",
          extraFlists: ["vendor/ara/Flist.ara"],
          warningBudget: 800,
        },
      },
      // --- residual: managed tooling paths ---------------------------------
      {
        id: "diag-residual-spike",
        description: "Managed Spike binary under workspace/tooling.",
        compartment: "residual",
        kind: "probe-cap",
        optional: true,
        probeCaps: ["spike"],
      },
      {
        id: "diag-residual-verilator",
        description: "Verilator available (managed, PATH, or WSL residual).",
        compartment: "residual",
        kind: "probe-cap",
        optional: true,
        probeCaps: ["verilator"],
      },
    ],
  },

  platform: {
    // Installing OS packages is destructive/side-effecting, so it is opt-in.
    allowSystemInstall: false,
    windowsUseVsBuildTools: true,
    vsBuildToolsEdition: "2026",
  },

  logging: {
    level: "info",
    color: true,
    timestamps: false,
  },
};
