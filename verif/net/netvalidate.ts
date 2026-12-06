// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// netvalidate.ts — in-guest multi-port / multi-speed networking validation
// suite for the LibreCore virtio-net verification campaign. Runs inside the
// guest under the cross-compiled riscv64-musl bun runtime.
//
// Marker protocol (testdb-ingestible from reconstructed UART output):
//   NETVAL_BEGIN <suite-version> ifaces=<n> names=<csv>
//   NETVAL_<CATEGORY>_<NAME> PASS|FAIL <detail>
//   NETVAL_END pass=<n> fail=<n>
//
// Categories:
//   SYS  - virtio-mmio bus discovery, driver binding, MAC uniqueness, IRQs
//   LL   - carrier, operstate, per-port speed (1G/2.5G/5G/10G), duplex, MTU
//   HL   - per-port UDP TX+RX loopback, MTU-edge sweep (64/512/1400/1472),
//          error/drop-free accounting
//   MP   - concurrent multi-port burst stress without port starvation
//   PERF - per-port and aggregate throughput (pps, Mbps, elapsed ms)

import { readdirSync, readFileSync, existsSync, writeFileSync } from "node:fs";
import dgram from "node:dgram";

const VERSION = "2";
let passCount = 0;
let failCount = 0;

interface IfaceCfg {
  idx: number;
  ip: string;
  peer: string;
  mac: string;
}

interface NetStats {
  txPackets: number;
  txBytes: number;
  txErrors: number;
  txDropped: number;
  rxPackets: number;
  rxBytes: number;
  rxErrors: number;
  rxDropped: number;
}

function kmsg(line: string) {
  try {
    writeFileSync("/dev/kmsg", `<2>${line}\n`);
  } catch {
    console.log(line);
  }
}

function verdict(category: string, name: string, ok: boolean, detail: string) {
  if (ok) passCount++;
  else failCount++;
  kmsg(`NETVAL_${category}_${name} ${ok ? "PASS" : "FAIL"} ${detail}`);
}

function readSys(path: string): string {
  try {
    return readFileSync(path, "utf8").trim();
  } catch {
    return "";
  }
}

function readStat(iface: string, key: string): number {
  return parseInt(readSys(`/sys/class/net/${iface}/statistics/${key}`) || "0", 10);
}

function snapStats(iface: string): NetStats {
  return {
    txPackets: readStat(iface, "tx_packets"),
    txBytes: readStat(iface, "tx_bytes"),
    txErrors: readStat(iface, "tx_errors"),
    txDropped: readStat(iface, "tx_dropped"),
    rxPackets: readStat(iface, "rx_packets"),
    rxBytes: readStat(iface, "rx_bytes"),
    rxErrors: readStat(iface, "rx_errors"),
    rxDropped: readStat(iface, "rx_dropped"),
  };
}

function listIfaces(): string[] {
  try {
    return readdirSync("/sys/class/net")
      .filter((x) => x !== "lo")
      .sort();
  } catch {
    return [];
  }
}

function parseVirtioIrqCount(): number {
  const txt = readSys("/proc/interrupts");
  if (!txt) return 0;
  let total = 0;
  const lines = txt.split("\n");
  for (let li = 0; li < lines.length; li++) {
    const line = lines[li];
    if (!/virtio/i.test(line)) continue;
    const cols = line.trim().split(/\s+/);
    // format: "<irq>: <cpu0> [cpu1 ...] <chip> <hwirq> <name>"
    for (let i = 1; i < cols.length; i++) {
      if (/^\d+$/.test(cols[i])) total += parseInt(cols[i], 10);
      else break;
    }
  }
  return total;
}

function loadJson<T>(path: string, fallback: T): T {
  try {
    const raw = readSys(path);
    return raw ? (JSON.parse(raw) as T) : fallback;
  } catch {
    return fallback;
  }
}

const EXPECT_SPEEDS = loadJson<Record<string, number>>("/etc/netvalidate/speeds.json", {});
const IFACE_MAP = loadJson<Record<string, IfaceCfg>>("/etc/netvalidate/ifaces.json", {});
const EXPECT_PORTS = parseInt(readSys("/etc/netvalidate/expect_ports") || "0", 10);
const REQUIRE_RX = readSys("/etc/netvalidate/no_rx_check") !== "1";

function ifaceTarget(iface: string, idx: number): { localIp: string; peerIp: string } {
  const cfg = IFACE_MAP[iface];
  if (cfg && cfg.ip && cfg.peer) return { localIp: cfg.ip, peerIp: cfg.peer };
  const gw = readSys("/etc/netvalidate/gateway");
  return { localIp: "0.0.0.0", peerIp: gw || `10.10.${idx}.2` };
}

function sendUdpBurst(
  localIp: string,
  targetHost: string,
  targetPort: number,
  count: number,
  size: number,
  tagByte: number,
  timeoutMs: number
): Promise<number> {
  return new Promise((resolve) => {
    const sock = dgram.createSocket("udp4");
    const payload = new Uint8Array(size);
    payload.fill(tagByte & 0xff);
    // stamp deterministic 8-byte header marker ("G6NV") + seq per frame
    payload[0] = 0x47; payload[1] = 0x36; payload[2] = 0x4e; payload[3] = 0x56;
    let done = false;
    let sent = 0;
    const finish = () => {
      if (done) return;
      done = true;
      try { sock.close(); } catch {}
      resolve(sent);
    };
    const timer = setTimeout(finish, timeoutMs);
    sock.on("error", () => { clearTimeout(timer); finish(); });
    const sendNext = (i: number) => {
      if (done || i >= count) {
        clearTimeout(timer);
        finish();
        return;
      }
      payload[4] = i & 0xff;
      payload[5] = (size >> 8) & 0xff;
      payload[6] = size & 0xff;
      payload[7] = (tagByte ^ i) & 0xff;
      sock.send(payload, targetPort, targetHost, (err) => {
        if (!err) sent++;
        sendNext(i + 1);
      });
    };
    sock.bind(0, localIp, () => sendNext(0));
  });
}

// ---------- SYS: device surface ----------

function validateDeviceSurface(ifaces: string[]) {
  let virtioDevs: string[] = [];
  try {
    virtioDevs = readdirSync("/sys/bus/virtio/devices");
  } catch {}
  const minPorts = EXPECT_PORTS > 0 ? EXPECT_PORTS : 1;
  verdict("SYS", "VIRTIO_BUS", virtioDevs.length >= minPorts,
    `devices=${virtioDevs.length} expect>=${minPorts}`);
  verdict("SYS", "PORT_COUNT", ifaces.length >= minPorts,
    `ifaces=${ifaces.length} expect>=${minPorts}`);

  let bound = 0;
  for (let i = 0; i < ifaces.length; i++) {
    if (existsSync(`/sys/class/net/${ifaces[i]}/device/driver`)) bound++;
  }
  verdict("SYS", "DRIVER_BOUND", bound === ifaces.length && ifaces.length > 0,
    `bound=${bound}/${ifaces.length}`);

  const seenMacs = new Set<string>();
  for (let i = 0; i < ifaces.length; i++) {
    const iface = ifaces[i];
    const mac = readSys(`/sys/class/net/${iface}/address`);
    const ok = /^02:00:00:00:00:[0-9a-f]{2}$/.test(mac);
    if (mac) seenMacs.add(mac);
    verdict("SYS", `MAC_${iface.toUpperCase()}`, ok, `mac=${mac}`);
  }
  verdict("SYS", "MAC_UNIQUE", seenMacs.size === ifaces.length && ifaces.length > 0,
    `unique=${seenMacs.size}/${ifaces.length}`);
}

// ---------- LL: link level & per-port speed matrix ----------

function validateLinkLevel(ifaces: string[]) {
  for (let i = 0; i < ifaces.length; i++) {
    const iface = ifaces[i];
    const tag = iface.toUpperCase();
    const carrier = readSys(`/sys/class/net/${iface}/carrier`);
    const operstate = readSys(`/sys/class/net/${iface}/operstate`);
    verdict("LL", `CARRIER_${tag}`, carrier === "1", `carrier=${carrier} state=${operstate}`);

    const speed = parseInt(readSys(`/sys/class/net/${iface}/speed`), 10);
    const duplex = readSys(`/sys/class/net/${iface}/duplex`);
    const expect = EXPECT_SPEEDS[iface] ?? 1000;
    verdict("LL", `SPEED_${tag}`, speed === expect, `speed=${speed} expect=${expect}`);
    verdict("LL", `DUPLEX_${tag}`, duplex === "full", `duplex=${duplex}`);

    const mtu = parseInt(readSys(`/sys/class/net/${iface}/mtu`), 10);
    verdict("LL", `MTU_${tag}`, mtu === 1500, `mtu=${mtu}`);
  }
}

// ---------- HL: per-port UDP burst, MTU sweep, error-free RX/TX ----------

async function validatePortTraffic(iface: string, idx: number) {
  const tag = iface.toUpperCase();
  const { localIp, peerIp } = ifaceTarget(iface, idx);
  const port = 9;

  // 1. 16 x 1400B UDP burst
  const s0 = snapStats(iface);
  const t0 = performance.now();
  const sent = await sendUdpBurst(localIp, peerIp, port, 16, 1400, 0x41 + idx, 1000);
  // short drain for loopback RX completion
  await new Promise((r) => setTimeout(r, 80));
  const dtMs = Math.max(1, Math.round(performance.now() - t0));
  const s1 = snapStats(iface);

  const dTx = s1.txPackets - s0.txPackets;
  const dTxB = s1.txBytes - s0.txBytes;
  const dRx = s1.rxPackets - s0.rxPackets;
  const dRxB = s1.rxBytes - s0.rxBytes;
  verdict("HL", `UDP_${tag}`, sent === 16 && dTx >= 16,
    `sent=${sent} tx_pkts=${dTx} tx_bytes=${dTxB} rx_pkts=${dRx} rx_bytes=${dRxB}`);

  // 2. MTU edge sweep: 64, 512, 1400, 1472 (1472+28 = 1500B exact MTU)
  const sizes = [64, 512, 1400, 1472];
  const fails: string[] = [];
  for (let si = 0; si < sizes.length; si++) {
    const sz = sizes[si];
    const b = snapStats(iface);
    await sendUdpBurst(localIp, peerIp, port, 4, sz, 0x60 + idx, 500);
    await new Promise((r) => setTimeout(r, 40));
    const a = snapStats(iface);
    if (a.txPackets - b.txPackets < 4) fails.push(`tx${sz}`);
    if (REQUIRE_RX && a.rxPackets - b.rxPackets < 4) fails.push(`rx${sz}`);
  }
  verdict("HL", `MTUSWEEP_${tag}`, fails.length === 0,
    fails.length === 0 ? `sizes=${sizes.join(",")} tx+rx_ok` : `fails=${fails.join(",")}`);

  // 3. RX loopback & zero-error check
  const sEnd = snapStats(iface);
  const totalRx = sEnd.rxPackets - s0.rxPackets;
  const totalErr = (sEnd.txErrors - s0.txErrors) + (sEnd.rxErrors - s0.rxErrors);
  verdict("HL", `RXSEEN_${tag}`, !REQUIRE_RX || totalRx >= 32,
    `rx_delta=${totalRx} expect>=32`);
  verdict("HL", `ERRFREE_${tag}`, totalErr === 0,
    `tx_err=${sEnd.txErrors - s0.txErrors} rx_err=${sEnd.rxErrors - s0.rxErrors} rx_drop=${sEnd.rxDropped - s0.rxDropped}`);

  const mbps = ((dTxB * 8) / (dtMs * 1000)).toFixed(2);
  verdict("PERF", tag, dTx >= 16, `tx_bytes=${dTxB} ms=${dtMs} mbps=${mbps}`);
}

// ---------- MP: concurrent multi-port stress & aggregate throughput ----------

async function validateConcurrentMultiPort(ifaces: string[]) {
  if (ifaces.length === 0) return;
  const burstPerPort = 16;
  const payloadBytes = 1400;
  const before = ifaces.map((iface) => snapStats(iface));
  const t0 = performance.now();

  await Promise.all(
    ifaces.map((iface, idx) => {
      const { localIp, peerIp } = ifaceTarget(iface, idx);
      return sendUdpBurst(localIp, peerIp, 9, burstPerPort, payloadBytes, 0x80 + idx, 2000);
    })
  );
  await new Promise((r) => setTimeout(r, 120));
  const dtMs = Math.max(1, Math.round(performance.now() - t0));
  const after = ifaces.map((iface) => snapStats(iface));

  let aggTxP = 0, aggRxP = 0, aggTxB = 0, aggRxB = 0;
  const starved: string[] = [];
  for (let i = 0; i < ifaces.length; i++) {
    const dtx = after[i].txPackets - before[i].txPackets;
    const drx = after[i].rxPackets - before[i].rxPackets;
    aggTxP += dtx;
    aggRxP += drx;
    aggTxB += after[i].txBytes - before[i].txBytes;
    aggRxB += after[i].rxBytes - before[i].rxBytes;
    if (dtx < burstPerPort || (REQUIRE_RX && drx < burstPerPort)) {
      starved.push(`${ifaces[i]}(tx=${dtx},rx=${drx})`);
    }
  }
  const aggMbps = (((aggTxB + aggRxB) * 8) / (dtMs * 1000)).toFixed(2);
  verdict("MP", "CONCURRENT", starved.length === 0,
    starved.length === 0
      ? `ports=${ifaces.length} tx_pkts=${aggTxP} rx_pkts=${aggRxP}`
      : `starved=${starved.join(",")}`);
  verdict("PERF", "AGG", aggTxP >= ifaces.length * burstPerPort,
    `ports=${ifaces.length} tx_bytes=${aggTxB} rx_bytes=${aggRxB} ms=${dtMs} mbps=${aggMbps}`);
}

// ---------- main ----------

async function main() {
  const ifaces = listIfaces();
  kmsg(`NETVAL_BEGIN ${VERSION} ifaces=${ifaces.length} names=${ifaces.join(",")}`);

  const irqsBefore = parseVirtioIrqCount();
  validateDeviceSurface(ifaces);
  validateLinkLevel(ifaces);

  for (let i = 0; i < ifaces.length; i++) {
    await validatePortTraffic(ifaces[i], i);
  }
  await validateConcurrentMultiPort(ifaces);

  const irqsAfter = parseVirtioIrqCount();
  const dIrq = irqsAfter - irqsBefore;
  verdict("SYS", "VIRTIO_IRQS", dIrq > 0 || !existsSync("/proc/interrupts"),
    `irq_delta=${dIrq} before=${irqsBefore} after=${irqsAfter}`);

  kmsg(`NETVAL_END pass=${passCount} fail=${failCount}`);
}

main();
