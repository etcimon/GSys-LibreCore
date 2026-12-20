// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// snapshot_bun.test.ts — host-runnable Bun verification suite for the in-guest
// OpenWrt/Linux snapshot-resume and peripheral TypeScript suites (`resumecheck.ts`,
// `periphcheck.ts`, `netvalidate.ts`) and the `--savable` snapshot invariants.

import { describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const NET_DIR = import.meta.dir;
const REPO_ROOT = resolve(NET_DIR, "../..");

function withTempGuestRoot(fn: (guestRoot: string) => Promise<void> | void) {
  return async () => {
    const dir = mkdtempSync(join(tmpdir(), "g6lc-snap-guest-"));
    try {
      await fn(dir);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  };
}

function writeGuestFile(root: string, relPath: string, content: string) {
  const full = join(root, relPath.replace(/^\/+/, ""));
  mkdirSync(resolve(full, ".."), { recursive: true });
  writeFileSync(full, content, "utf8");
}

describe("in-guest Bun snapshot resume & peripheral suites", () => {
  test(
    "resumecheck.ts passes post-resume uptime, CPU, TypedArray XOR, iface, and UDP checks",
    withTempGuestRoot(async (guestRoot) => {
      writeGuestFile(guestRoot, "/proc/uptime", "42.75 81.10\n");
      writeGuestFile(
        guestRoot,
        "/proc/cpuinfo",
        "processor\t: 0\nhart\t\t: 0\nisa\t\t: rv64imafdc\n\nprocessor\t: 1\nhart\t\t: 1\n",
      );
      writeGuestFile(guestRoot, "/sys/class/net/lo/operstate", "unknown\n");
      writeGuestFile(guestRoot, "/sys/class/net/eth0/operstate", "up\n");
      writeGuestFile(
        guestRoot,
        "/etc/netvalidate/ifaces.json",
        JSON.stringify({
          eth0: { idx: 0, ip: "10.10.0.10", peer: "10.10.0.2", mac: "02:00:00:00:00:01" },
        }),
      );

      const proc = Bun.spawn([process.execPath, join(NET_DIR, "resumecheck.ts")], {
        env: { ...process.env, G6LC_GUEST_ROOT: guestRoot },
        stdout: "pipe",
        stderr: "pipe",
      });
      const [stdout, stderr, exitCode] = await Promise.all([
        new Response(proc.stdout).text(),
        new Response(proc.stderr).text(),
        proc.exited,
      ]);
      expect(stderr).toBe("");
      expect(exitCode).toBe(0);
      expect(stdout).toContain("RESVAL_BEGIN 1 cpus=2 ifaces=eth0");
      expect(stdout).toContain("RESVAL_SYS_UPTIME_CONTINUOUS PASS uptime=42.75s");
      expect(stdout).toContain("RESVAL_SYS_ONLINE_CPUS PASS cpus=2");
      expect(stdout).toContain("RESVAL_MEM_TYPEDARRAY_XOR PASS");
      expect(stdout).toContain("RESVAL_NET_PRIOR_IFACE_STATE PASS primed=eth0");
      expect(stdout).toContain("RESVAL_NET_OPER_eth0 PASS operstate=up");
      expect(stdout).toMatch(/RESVAL_HL_UDP_RESUME_ROUNDTRIP PASS 127\.0\.0\.1:\d+/);
      expect(stdout).toContain("RESVAL_END pass=6 fail=0");
    }),
  );

  test(
    "resumecheck.ts fails closed with non-zero exit when uptime or CPU state is invalid",
    withTempGuestRoot(async (guestRoot) => {
      writeGuestFile(guestRoot, "/proc/uptime", "0.00 0.00\n");
      writeGuestFile(guestRoot, "/proc/cpuinfo", "");

      const proc = Bun.spawn([process.execPath, join(NET_DIR, "resumecheck.ts")], {
        env: { ...process.env, G6LC_GUEST_ROOT: guestRoot },
        stdout: "pipe",
        stderr: "pipe",
      });
      const [stdout, exitCode] = await Promise.all([
        new Response(proc.stdout).text(),
        proc.exited,
      ]);
      expect(exitCode).toBe(1);
      expect(stdout).toContain("RESVAL_SYS_UPTIME_CONTINUOUS FAIL");
      expect(stdout).toContain("RESVAL_SYS_ONLINE_CPUS FAIL");
    }),
  );

  test(
    "periphcheck.ts validates present OpenWrt devices and skips absent optional buses",
    withTempGuestRoot(async (guestRoot) => {
      writeGuestFile(guestRoot, "/proc/sys/kernel/ostype", "Linux\n");
      writeGuestFile(guestRoot, "/proc/sys/kernel/hostname", "OpenWrt\n");
      writeGuestFile(guestRoot, "/proc/version", "Linux version 6.6.93 (openwrt@g6lc)\n");
      writeGuestFile(guestRoot, "/proc/cmdline", "earlycon=uart8250,mmio32,0x10000000 rdinit=/init\n");
      writeGuestFile(guestRoot, "/sys/bus/platform/devices/10000000.uart/uevent", "DRIVER=serial8250\n");
      writeGuestFile(guestRoot, "/proc/interrupts", "           CPU0\n  1:         12  SiFive PLIC  10000000.uart\n  5:        200  RISC-V INTC  riscv-timer\n");
      writeGuestFile(guestRoot, "/proc/cpuinfo", "processor\t: 0\nhart\t\t: 0\n");
      writeGuestFile(guestRoot, "/sys/devices/system/cpu/possible", "0\n");
      writeGuestFile(guestRoot, "/sys/devices/system/cpu/online", "0\n");
      writeGuestFile(guestRoot, "/sys/class/net/eth0/carrier", "1\n");
      writeGuestFile(guestRoot, "/sys/class/net/eth0/operstate", "up\n");
      writeGuestFile(guestRoot, "/sys/class/net/eth0/speed", "10000\n");
      writeGuestFile(guestRoot, "/sys/class/net/eth0/duplex", "full\n");
      writeGuestFile(guestRoot, "/sys/class/net/eth0/mtu", "1500\n");
      writeGuestFile(guestRoot, "/sys/class/net/eth0/device/driver/uevent", "DRIVER=virtio_net\n");
      writeGuestFile(guestRoot, "/sys/bus/virtio/devices/virtio0/device", "0x0001\n");
      writeGuestFile(guestRoot, "/sys/class/tty/ttyS0/dev", "4:64\n");
      writeGuestFile(guestRoot, "/proc/tty/drivers", "serial               /dev/ttyS       4 64-95 serial\n");

      const proc = Bun.spawn([process.execPath, join(NET_DIR, "periphcheck.ts")], {
        env: { ...process.env, G6LC_GUEST_ROOT: guestRoot },
        stdout: "pipe",
        stderr: "pipe",
      });
      const [stdout, stderr, exitCode] = await Promise.all([
        new Response(proc.stdout).text(),
        new Response(proc.stderr).text(),
        proc.exited,
      ]);
      expect(stderr).toBe("");
      expect(exitCode).toBe(0);
      expect(stdout).toContain("PERIPH_BEGIN 1 host=Linux@OpenWrt");
      expect(stdout).toContain("PERIPH_SYS_KERNEL PASS");
      expect(stdout).toContain("PERIPH_NET_CARRIER_ETH0 PASS");
      expect(stdout).toContain("PERIPH_TTY_DRIVERS PASS");
      expect(stdout).toMatch(/PERIPH_END pass=\d+ fail=0 skip=\d+/);
    }),
  );
});

describe("snapshot/save & OpenWrt console invariants", () => {
  test("snapready_init.sh opens /dev/ttyS0 before emitting G6LC_OPENWRT_READY", () => {
    const initPath = join(REPO_ROOT, "verif/openwrt/snapready_init.sh");
    expect(existsSync(initPath)).toBe(true);
    const code = readFileSync(initPath, "utf8")
      .split(/\r?\n/)
      .filter((line) => !line.trimStart().startsWith("#"))
      .join("\n");
    const openIdx = code.indexOf("exec </dev/ttyS0 >/dev/ttyS0 2>&1");
    const markerIdx = code.indexOf("printf 'G6LC_OPENWRT_READY\\n'");
    const shIdx = code.indexOf("exec /bin/sh -i");
    expect(openIdx).toBeGreaterThan(0);
    expect(markerIdx).toBeGreaterThan(openIdx);
    expect(shIdx).toBeGreaterThan(markerIdx);
  });

  test("hyp8_tb.cpp and snap_probe.cpp clear top-level DMI & SimDTM wires post-restore", () => {
    for (const rel of [
      "verif/regress/remote/hyp8/hyp8_tb.cpp",
      "verif/tools/snap_probe/snap_probe.cpp",
    ]) {
      const text = readFileSync(join(REPO_ROOT, rel), "utf8");
      expect(text).toContain("debug_resp_valid) = 0;");
      expect(text).toContain("debug_resp_ready) = 0;");
      expect(text).toContain("dmi_req_valid_c) = 0;");
      expect(text).toContain("genblk3__DOT__i_SimDTM__DOT_____05Fdebug_req_valid) = 0;");
      expect(text).toContain("genblk3__DOT__i_SimDTM__DOT_____05Fdebug_resp_ready) = 0;");
    }
  });

  test("promoted snapshot, Bun rootfs, and Storamic shard scripts exist", () => {
    for (const rel of [
      "verif/openwrt/snapready_init.sh",
      "verif/openwrt/run_openwrt_snapshot.py",
      "verif/openwrt/build_netboot_asset.py",
      "verif/net/build_bun_rootfs.py",
      "verif/net/netvalidate.ts",
      "verif/net/periphcheck.ts",
      "verif/net/resumecheck.ts",
      "verif/regress/remote/hyp8_snapshot.py",
      "verif/regress/remote/hyp8/SNAPSHOTS.md",
      "verif/regress/remote/hyp8/storamic_ckpt_shards.py",
      "verif/regress/remote/hyp8/refresh_closure.py",
    ]) {
      expect(existsSync(join(REPO_ROOT, rel))).toBe(true);
    }
  });
});
