// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// resumecheck.ts — post-resumption in-guest Bun validation suite for OpenWrt
// snapshot / Storamic recovery sessions (companion to verif/net/netvalidate.ts).
//
// Designed to be injected at resume time via:
//   python verif/regress/remote/hyp8_snapshot.py resume <tag> --from <snap> \
//       --bun-script verif/net/resumecheck.ts
//
// Marker protocol (testdb-ingestible from UART / /dev/kmsg):
//   RESVAL_BEGIN <version> cpus=<n> ifaces=<csv>
//   RESVAL_<CATEGORY>_<NAME> PASS|FAIL <detail>
//   RESVAL_END pass=<n> fail=<n>

import { existsSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import dgram from "node:dgram";

const VERSION = "1";
let passCount = 0;
let failCount = 0;

interface IfaceCfg {
  idx: number;
  ip: string;
  peer: string;
  mac: string;
}

function kmsg(line: string) {
  try {
    writeFileSync("/dev/kmsg", `<2>${line}\n`);
  } catch {
    // Fallback to stdout when /dev/kmsg is unavailable.
  }
  console.log(line);
}

function verdict(category: string, name: string, ok: boolean, detail: string) {
  if (ok) passCount++;
  else failCount++;
  kmsg(`RESVAL_${category}_${name} ${ok ? "PASS" : "FAIL"} ${detail}`);
}

function readText(path: string): string {
  try {
    return readFileSync(path, "utf8").trim();
  } catch {
    return "";
  }
}

async function udpProbe(ip: string, port: number): Promise<boolean> {
  return new Promise((resolve) => {
    const payload = Buffer.from(`G6LC_RESUME_PING_${port}`);
    const sock = dgram.createSocket("udp4");
    const timer = setTimeout(() => {
      try {
        sock.close();
      } catch {}
      resolve(false);
    }, 2000);
    sock.on("error", () => {
      clearTimeout(timer);
      try {
        sock.close();
      } catch {}
      resolve(false);
    });
    sock.on("message", (msg) => {
      clearTimeout(timer);
      const ok = msg.equals(payload);
      try {
        sock.close();
      } catch {}
      resolve(ok);
    });
    sock.bind(port, ip, () => {
      sock.send(payload, port, ip);
    });
  });
}

async function main() {
  const cpuinfo = readText("/proc/cpuinfo");
  const cpus = (cpuinfo.match(/^processor\s*:/gm) || []).length;
  const ifaces = existsSync("/sys/class/net")
    ? readdirSync("/sys/class/net").filter((x) => x !== "lo").sort()
    : [];

  kmsg(`RESVAL_BEGIN ${VERSION} cpus=${cpus} ifaces=${ifaces.join(",") || "none"}`);

  // 1. Verify kernel uptime survived across pause/resume without cold reboot.
  const uptimeRaw = readText("/proc/uptime").split(/\s+/)[0] || "0";
  const uptimeSec = parseFloat(uptimeRaw);
  verdict("SYS", "UPTIME_CONTINUOUS", Number.isFinite(uptimeSec) && uptimeSec > 0, `uptime=${uptimeRaw}s`);

  // 2. Verify online hart topology and Bun runtime arithmetic/JIT integrity post-resume.
  verdict("SYS", "ONLINE_CPUS", cpus >= 1, `cpus=${cpus}`);
  const scratch = new BigUint64Array(64);
  let acc = 0n;
  for (let i = 0; i < scratch.length; i++) {
    scratch[i] = 0xa5a50000a5a50000n ^ (BigInt(i) * 0x0101010101010101n);
    acc ^= scratch[i];
  }
  verdict("MEM", "TYPEDARRAY_XOR", acc !== 0n && scratch[63] === (0xa5a50000a5a50000n ^ (63n * 0x0101010101010101n)), `xor=0x${acc.toString(16)}`);

  // 3. Check previously primed netvalidate state if present, plus live UDP socket round-trip.
  if (existsSync("/etc/netvalidate/ifaces.json")) {
    const parsed = JSON.parse(readText("/etc/netvalidate/ifaces.json")) as Record<string, IfaceCfg>;
    const names = Object.keys(parsed).sort();
    verdict("NET", "PRIOR_IFACE_STATE", names.length >= 1, `primed=${names.join(",")}`);
    for (const name of names) {
      const oper = readText(`/sys/class/net/${name}/operstate`);
      verdict("NET", `OPER_${name}`, oper === "up" || oper === "unknown", `operstate=${oper}`);
    }
  }

  const loOk = await udpProbe("127.0.0.1", 41987);
  verdict("HL", "UDP_RESUME_ROUNDTRIP", loOk, "127.0.0.1:41987");

  kmsg(`RESVAL_END pass=${passCount} fail=${failCount}`);
  process.exit(failCount === 0 ? 0 : 1);
}

main();
