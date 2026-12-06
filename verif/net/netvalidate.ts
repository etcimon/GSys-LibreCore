// SPDX-License-Identifier: MIT
// netvalidate.ts — in-guest networking validation suite for the LibreCore
// virtio-net verification campaign. Runs INSIDE the OpenWrt/busybox guest under
// a riscv64 cross-compiled bun interpreter, on the RTL simulation.
//
// Marker protocol (testdb-ingestible, harvested from reconstructed UART output):
//   NETVAL_BEGIN <suite-version> ifaces=<n>
//   NETVAL_<CATEGORY>_<NAME> PASS|FAIL <detail>     (single line each)
//   NETVAL_END pass=<n> fail=<n>
//
// Categories: SYS (low-level device surface), LL (link-level), HL (high-level
// socket traffic), MP (multi-port matrix, mc builds).

import { readdirSync, readFileSync, existsSync, writeFileSync } from "node:fs";
import dgram from "node:dgram";

const VERSION = "1";
let passCount = 0;
let failCount = 0;

function kmsg(line: string) {
  // KERN_CRIT so the message reaches the console even under quiet boot.
  try {
    writeFileSync("/dev/kmsg", `<2>${line}\n`);
  } catch {
    // fallback: console echo still lands in the UART stream
    console.log(line);
  }
}

function verdict(category: string, name: string, ok: boolean, detail: string) {
  if (ok) passCount++; else failCount++;
  kmsg(`NETVAL_${category}_${name} ${ok ? "PASS" : "FAIL"} ${detail}`);
}

function readSys(path: string): string {
  try {
    return readFileSync(path, "utf8").trim();
  } catch {
    return "";
  }
}

function sleep(ms: number) {
  return new Promise(r => setTimeout(r, ms));
}

function listIfaces(): string[] {
  try {
    return readdirSync("/sys/class/net").filter(x => x !== "lo");
  } catch {
    return [];
  }
}

// ---------- low-level: device surface ----------

function validateDeviceSurface(ifaces: string[]) {
  // virtio devices visible on the virtio-mmio bus
  let virtioDevs: string[] = [];
  try {
    virtioDevs = readdirSync("/sys/bus/virtio/devices");
  } catch {}
  verdict("SYS", "VIRTIO_BUS", virtioDevs.length > 0, `devices=${virtioDevs.length}`);

  // each netdev has a driver symlink back to a virtio device
  let bound = 0;
  for (const iface of ifaces) {
    if (existsSync(`/sys/class/net/${iface}/device/driver`)) bound++;
  }
  verdict("SYS", "DRIVER_BOUND", bound === ifaces.length && ifaces.length > 0,
    `bound=${bound}/${ifaces.length}`);

  // MAC addresses are the fixed witness 02:00:00:00:00:XX sequence
  for (let i = 0; i < ifaces.length; i++) {
    const mac = readSys(`/sys/class/net/${ifaces[i]}/address`);
    const ok = /^02:00:00:00:00:[0-9a-f]{2}$/.test(mac);
    verdict("SYS", `MAC_${ifaces[i].toUpperCase()}`, ok, `mac=${mac}`);
  }
}

// ---------- link-level: speed/duplex/mtu per interface ----------

// expected speed table indexed by interface order; populated by the build
// integration for the mc multi-speed model. 1G=1000 2.5G=2500 5G=5000 10G=10000.
const EXPECT_SPEEDS: Record<string, number> = JSON.parse(
  readSys("/etc/netvalidate/speeds.json") || "{}"
);

function validateLinkLevel(ifaces: string[]) {
  for (const iface of ifaces) {
    const carrier = readSys(`/sys/class/net/${iface}/carrier`);
    const operstate = readSys(`/sys/class/net/${iface}/operstate`);
    verdict("LL", `CARRIER_${iface.toUpperCase()}`, carrier === "1",
      `carrier=${carrier} state=${operstate}`);

    const speed = parseInt(readSys(`/sys/class/net/${iface}/speed`), 10);
    const duplex = readSys(`/sys/class/net/${iface}/duplex`);
    const expect = EXPECT_SPEEDS[iface] ?? 1000;
    verdict("LL", `SPEED_${iface.toUpperCase()}`, speed === expect,
      `speed=${speed} expect=${expect}`);
    verdict("LL", `DUPLEX_${iface.toUpperCase()}`, duplex === "full",
      `duplex=${duplex}`);

    const mtu = parseInt(readSys(`/sys/class/net/${iface}/mtu`), 10);
    verdict("LL", `MTU_${iface.toUpperCase()}`, mtu === 1500, `mtu=${mtu}`);
  }
}

// counter-based traffic evidence from sysfs statistics
function rxPackets(iface: string): number {
  return parseInt(readSys(`/sys/class/net/${iface}/statistics/rx_packets`) || "0", 10);
}
function txPackets(iface: string): number {
  return parseInt(readSys(`/sys/class/net/${iface}/statistics/tx_packets`) || "0", 10);
}

// ---------- high-level: UDP traffic through the interface ----------

async function validateUdp(iface: string, targetHost: string, targetPort: number) {
  const before = txPackets(iface);
  const tag = `UDP_${iface.toUpperCase()}`;
  try {
    await new Promise<void>((resolve) => {
      const sock = dgram.createSocket("udp4");
      // near-MTU payload: 1400 bytes stays inside a single 1500-MTU frame
      const payload = new Uint8Array(1400).fill(0x41);
      let sent = 0;
      for (let i = 0; i < 16; i++) {
        sock.send(payload, targetPort, targetHost, () => { if (++sent === 16) resolve(); });
      }
      setTimeout(() => { try { sock.close(); } catch {} ; resolve(); }, 600);
    });
    const after = txPackets(iface);
    verdict("HL", tag, after > before, `tx_packets ${before}->${after}`);
  } catch (e) {
    verdict("HL", tag, false, `error=${String(e).slice(0, 40)}`);
  }
}

// near-MTU sizing sweep: exercises batched DMA writes across alignment cases
async function validateMtuSweep(iface: string, targetHost: string, targetPort: number) {
  const tag = `MTUSWEEP_${iface.toUpperCase()}`;
  const sizes = [64, 512, 1400, 1472]; // 1472+20+8 = 1500 exactly at MTU edge
  let failures: string[] = [];
  try {
    for (const sz of sizes) {
      const before = txPackets(iface);
      await new Promise<void>((resolve) => {
        const sock = dgram.createSocket("udp4");
        const payload = new Uint8Array(sz).fill(0x42);
        let sent = 0;
        for (let i = 0; i < 4; i++) {
          sock.send(payload, targetPort, targetHost, () => { if (++sent === 4) resolve(); });
        }
        setTimeout(() => { try { sock.close(); } catch {} ; resolve(); }, 300);
      });
      const after = txPackets(iface);
      if (after <= before) failures.push(`sz${sz}`);
    }
    verdict("HL", tag, failures.length === 0,
      failures.length === 0 ? `sizes=${sizes.join(",")} all tx` : `fails=${failures.join(",")}`);
  } catch (e) {
    verdict("HL", tag, false, `error=${String(e).slice(0, 40)}`);
  }
}

// ---------- main ----------

async function main() {
  const ifaces = listIfaces();
  kmsg(`NETVAL_BEGIN ${VERSION} ifaces=${ifaces.length} names=${ifaces.join(",")}`);

  validateDeviceSurface(ifaces);
  validateLinkLevel(ifaces);

  // traffic target: the slirp-style gateway used by the witness network config;
  // for multi-port mc builds the cross-port peer address is used instead.
  const gateway = readSys("/etc/netvalidate/gateway") || "10.0.2.2";
  const port = 9; // discard port — no listener needed for TX-side validation

  for (const iface of ifaces) {
    await validateUdp(iface, gateway, port);
    await validateMtuSweep(iface, gateway, port);
  }

  // RX-side evidence: any inbound traffic at all (gratuitous ARP replies,
  // switch loopback flood, cross-port frames) must increment rx counters.
  for (const iface of ifaces) {
    const rx = rxPackets(iface);
    verdict("HL", `RXSEEN_${iface.toUpperCase()}`, rx > 0, `rx_packets=${rx}`);
  }

  kmsg(`NETVAL_END pass=${passCount} fail=${failCount}`);
}

main();
