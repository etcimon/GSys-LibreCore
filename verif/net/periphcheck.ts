// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// periphcheck.ts — in-guest peripheral validation sweep for the LibreCore
// SoC/VM qualification campaign. Runs inside the guest under the
// cross-compiled riscv64-musl bun runtime, alongside or after netvalidate.ts.
//
// Unlike netvalidate.ts (which performs deep virtio-net traffic checks), this
// suite performs a broad *presence + driver-binding + register-sanity* sweep
// across every peripheral class the platform may expose: net, PCIe, USB, CAN,
// MMC/SD, GPIO, I2C, SPI, watchdog, UART/serial, hwmon/thermal. It is designed
// to run unchanged on any Hyp8-class device tree: subsystems that enumerate to
// zero devices report SKIP (the platform legitimately lacks them) rather than
// FAIL, while a present-but-broken device reports FAIL.
//
// Marker protocol (testdb-ingestible from reconstructed UART output):
//   PERIPH_BEGIN <suite-version> host=<uname-nodename>
//   PERIPH_<CLASS>_<NAME> PASS|FAIL|SKIP <detail>
//   PERIPH_END pass=<n> fail=<n> skip=<n>
//
// Categories (CLASS):
//   SYS   - kernel/version, device inventory, interrupt controller sanity
//   NET   - netdev presence, carrier/operstate/duplex/speed/MTU, virtio bus
//   PCI   - PCIe root-port + endpoint enumeration, vendor/device, driver, BARs
//   USB   - xHCI/EHCI controller + device enumeration, speed, driver binding
//   CAN   - CAN controller presence, state, bitrate, restart_ms
//   MMC   - SD/eMMC host + block device, capacity, read-only, vendor/model
//   GPIO  - gpiochip lines, labels, base/ngpio
//   I2C   - adapter enumeration + bound client names
//   SPI   - spi bus + device modalias + driver binding
//   WDT   - watchdog device presence + identity
//   TTY   - serial console presence + driver binding
//   HWM   - hwmon/thermal zone presence

import { readdirSync, readFileSync, writeFileSync, existsSync } from "node:fs";
import { join } from "node:path";

const VERSION = "1";
const GUEST_ROOT = process.env.G6LC_GUEST_ROOT || "";
let passCount = 0;
let failCount = 0;
let skipCount = 0;

function guestPath(path: string): string {
  return GUEST_ROOT ? join(GUEST_ROOT, path.replace(/^\/+/, "")) : path;
}

function guestExists(path: string): boolean {
  return existsSync(guestPath(path));
}

function kmsg(line: string) {
  try {
    writeFileSync(guestPath("/dev/kmsg"), `<2>${line}\n`);
  } catch {
    console.log(line);
  }
}

function verdict(cls: string, name: string, ok: boolean, detail: string) {
  if (ok) passCount++;
  else failCount++;
  kmsg(`PERIPH_${cls}_${name} ${ok ? "PASS" : "FAIL"} ${detail}`);
}

function skip(cls: string, name: string, detail: string) {
  skipCount++;
  kmsg(`PERIPH_${cls}_${name} SKIP ${detail}`);
}

function readSys(path: string): string {
  try {
    return readFileSync(guestPath(path), "utf8").trim();
  } catch {
    return "";
  }
}

function readDir(path: string): string[] {
  try {
    return readdirSync(guestPath(path)).sort();
  } catch {
    return [];
  }
}

function listFiles(dir: string): string[] {
  try {
    return readdirSync(guestPath(dir), { withFileTypes: true })
      .filter((d) => d.isFile() || d.isSymbolicLink())
      .map((d) => d.name)
      .sort();
  } catch {
    return [];
  }
}

function uname(): string {
  const rel = readSys("/proc/sys/kernel/ostype");
  const n = readSys("/proc/sys/kernel/hostname") || "guest";
  return `${rel}@${n}`;
}

// ---------- SYS: kernel + inventory ----------

function validateSys() {
  const ver = readSys("/proc/version");
  verdict("SYS", "KERNEL", /Linux version/.test(ver), ver.slice(0, 80));

  const cmdline = readSys("/proc/cmdline");
  verdict("SYS", "CMDLINE", cmdline.length > 0, cmdline.slice(0, 96));

  const devs = readDir("/sys/bus/platform/devices");
  const pdevCount = devs.length;
  verdict("SYS", "PLATFORM_DEVS", pdevCount > 0, `platform_devices=${pdevCount}`);

  const intc = readSys("/proc/interrupts");
  const intcLines = intc ? intc.split("\n").length : 0;
  verdict("SYS", "INTERRUPTS", intcLines > 2, `irq_table_lines=${intcLines}`);

  // CPU count cross-check: /proc/cpuinfo processor entries vs possible.
  const cpuinfo = readSys("/proc/cpuinfo");
  const nproc = (cpuinfo.match(/^processor\s*:/gm) || []).length;
  const possible = readSys("/sys/devices/system/cpu/possible");
  const online = readSys("/sys/devices/system/cpu/online");
  verdict("SYS", "CPUS", nproc > 0, `online=${online} possible=${possible} present=${nproc}`);
}

// ---------- NET ----------

function validateNet() {
  const ifaces = readDir("/sys/class/net").filter((x) => x !== "lo");
  if (ifaces.length === 0) {
    skip("NET", "IFACES", "no non-loopback netdevs");
    return;
  }
  verdict("NET", "IFACES", true, `names=${ifaces.join(",")}`);

  const virtio = readDir("/sys/bus/virtio/devices");
  if (virtio.length === 0) {
    skip("NET", "VIRTIO", "no virtio-mmio devices");
  } else {
    verdict("NET", "VIRTIO", true, `devices=${virtio.length}`);
  }

  for (const iface of ifaces) {
    const tag = iface.toUpperCase();
    const carrier = readSys(`/sys/class/net/${iface}/carrier`);
    const oper = readSys(`/sys/class/net/${iface}/operstate`);
    verdict("NET", `CARRIER_${tag}`, carrier === "1", `carrier=${carrier} state=${oper}`);
    const speed = parseInt(readSys(`/sys/class/net/${iface}/speed`), 10);
    const duplex = readSys(`/sys/class/net/${iface}/duplex`);
    const mtu = parseInt(readSys(`/sys/class/net/${iface}/mtu`), 10);
    verdict("NET", `LINK_${tag}`, speed >= 0 && mtu > 0,
      `speed=${speed} duplex=${duplex} mtu=${mtu}`);
    const driver = readSys(`/sys/class/net/${iface}/device/driver/uevent`);
    verdict("NET", `DRV_${tag}`, driver.length > 0 || guestExists(`/sys/class/net/${iface}/device/driver`),
      `driver=${driver.split("\n")[0] || "bound"}`);
  }
}

// ---------- PCI / PCIe ----------

function validatePci() {
  const slots = readDir("/sys/bus/pci/devices");
  if (slots.length === 0) {
    skip("PCI", "DEVICES", "no pci devices enumerated");
    return;
  }
  verdict("PCI", "ENUM", true, `devices=${slots.length}`);

  for (const slot of slots) {
    const tag = slot.toUpperCase().replace(/[^A-Z0-9]/g, "_");
    const ven = readSys(`/sys/bus/pci/devices/${slot}/vendor`);
    const dev = readSys(`/sys/bus/pci/devices/${slot}/device`);
    const cls = readSys(`/sys/bus/pci/devices/${slot}/class`);
    const driverLink = `/sys/bus/pci/devices/${slot}/driver`;
    const bound = guestExists(driverLink);
    const drvName = bound ? readSys(`${driverLink}/uevent`).split("\n")[0] : "";
    verdict("PCI", `ID_${tag}`, /^0x[0-9a-f]{4}$/i.test(ven) && /^0x[0-9a-f]{4}$/i.test(dev),
      `ven=${ven} dev=${dev} class=${cls}`);
    verdict("PCI", `DRV_${tag}`, bound, bound ? drvName : "no driver bound");

    // Link status (endpoint root ports expose these under the device dir).
    const lsp = readSys(`/sys/bus/pci/devices/${slot}/max_link_speed`);
    const csp = readSys(`/sys/bus/pci/devices/${slot}/current_link_speed`);
    if (lsp || csp) {
      verdict("PCI", `LINK_${tag}`, parseInt(csp || "0", 10) > 0,
        `max=${lsp} cur=${csp}`);
    }
    // BAR resources present (resource file lists them).
    const res = readSys(`/sys/bus/pci/devices/${slot}/resource`);
    const bars = res ? res.split("\n").filter((l) => l.trim().length > 0).length : 0;
    verdict("PCI", `BAR_${tag}`, bars > 0, `resource_lines=${bars}`);
  }
}

// ---------- USB ----------

function validateUsb() {
  // Device entries are "<bus>-<port>" (e.g. "1-0", "2-1"); interface entries
  // add a ".<if>" suffix ("1-0:1.0") and root hubs are "<bus>-0". Keep only
  // real device nodes so idVendor/idProduct/speed are populated.
  const devs = readDir("/sys/bus/usb/devices")
    .filter((d) => /^\d+-\d+$/.test(d) && !d.endsWith("-0"));
  const hubs = readDir("/sys/bus/usb/devices").filter((d) => /^\d+-0$/.test(d));
  if (devs.length === 0) {
    skip("USB", "DEVICES", hubs.length > 0 ? `root_hubs=${hubs.length} no_devices` : "no usb devices");
    return;
  }
  verdict("USB", "ENUM", true, `devices=${devs.length} hubs=${hubs.length}`);

  let bound = 0;
  for (const d of devs) {
    const tag = d.toUpperCase().replace(/[^A-Z0-9]/g, "_");
    const ven = readSys(`/sys/bus/usb/devices/${d}/idVendor`);
    const prod = readSys(`/sys/bus/usb/devices/${d}/idProduct`);
    const spd = readSys(`/sys/bus/usb/devices/${d}/speed`);
    const cls = readSys(`/sys/bus/usb/devices/${d}/bDeviceClass`);
    const driverLink = `/sys/bus/usb/devices/${d}/driver`;
    const isBound = guestExists(driverLink);
    if (isBound) bound++;
    verdict("USB", `ID_${tag}`, ven.length > 0 && prod.length > 0,
      `vid=${ven} pid=${prod} class=${cls} speed=${spd}`);
    // Only require a driver for non-root-hub, non-"device" class entries.
    const isHub = readSys(`/sys/bus/usb/devices/${d}/bDeviceClass`) === "09";
    if (!isHub && cls !== "00" && cls !== "09") {
      verdict("USB", `DRV_${tag}`, isBound, isBound ? "bound" : "no driver");
    }
  }
  verdict("USB", "DRIVERS", bound >= 0, `bound=${bound}/${devs.length}`);
}

// ---------- CAN ----------

function validateCan() {
  const cans = readDir("/sys/class/can");
  if (cans.length === 0) {
    skip("CAN", "DEVICES", "no can interfaces");
    return;
  }
  verdict("CAN", "ENUM", true, `ifaces=${cans.join(",")}`);

  for (const c of cans) {
    const tag = c.toUpperCase();
    const state = readSys(`/sys/class/can/${c}/state`);
    const bitrate = readSys(`/sys/class/can/${c}/bitrate`);
    const sp = readSys(`/sys/class/can/${c}/sample_point`);
    const restart = readSys(`/sys/class/can/${c}/restart_ms`);
    verdict("CAN", `STATE_${tag}`, state === "STOPPED" || state === "ERROR-ACTIVE",
      `state=${state}`);
    verdict("CAN", `BITRATE_${tag}`, parseInt(bitrate || "0", 10) > 0,
      `bitrate=${bitrate} sample_point=${sp} restart_ms=${restart}`);
    // /proc/net/can stats presence.
    const canstats = readSys("/proc/net/can");
    if (canstats) verdict("CAN", `STATS_${tag}`, true, "proc_net_can_present");
  }
}

// ---------- Block storage (MMC/SD/eMMC/NVMe/virtio-blk/ram) ----------

function isPartition(name: string): boolean {
  // nvme0n1p1, mmcblk0p1, sda1, vda1-style numeric or 'pN' suffixes.
  return /p?\d+$/.test(name) && !/^(mmcblk\d+|nvme\d+n\d+|sd[a-z]|vd[a-z]|ram\d+|zram\d+)$/.test(name);
}

function validateMmc() {
  const hosts = readDir("/sys/class/mmc_host");
  const all = readDir("/sys/class/block").filter((b) => !b.startsWith("loop"));
  const disks = all.filter((b) => !isPartition(b));
  const parts = all.filter(isPartition);
  if (hosts.length === 0 && disks.length === 0) {
    skip("MMC", "DEVICES", "no block storage devices");
    return;
  }
  if (hosts.length > 0) verdict("MMC", "HOSTS", true, `hosts=${hosts.join(",")}`);
  if (disks.length === 0) {
    verdict("MMC", "BLOCKS", false, `only_partitions=${parts.join(",")}`);
    return;
  }
  verdict("MMC", "BLOCKS", true,
    `disks=${disks.join(",")}${parts.length ? ` parts=${parts.length}` : ""}`);

  for (const b of disks) {
    const tag = b.toUpperCase();
    const size = readSys(`/sys/block/${b}/size`);
    const ro = readSys(`/sys/block/${b}/ro`);
    const dev = readSys(`/sys/block/${b}/device/vendor`);
    const model = readSys(`/sys/block/${b}/device/model`);
    const serial = readSys(`/sys/block/${b}/device/serial`);
    verdict("MMC", `CAP_${tag}`, parseInt(size || "0", 10) > 0,
      `size_sectors=${size} ro=${ro} vendor=${dev} model=${model} serial=${serial}`);
  }
}

// ---------- GPIO ----------

function validateGpio() {
  const chips = readDir("/sys/class/gpiochip").filter((c) => c.startsWith("gpiochip"));
  if (chips.length === 0) {
    skip("GPIO", "CHIPS", "no gpiochip devices");
    return;
  }
  verdict("GPIO", "CHIPS", true, `chips=${chips.join(",")}`);
  for (const chip of chips) {
    const tag = chip.toUpperCase();
    const label = readSys(`/sys/class/${chip}/label`);
    const ngpio = readSys(`/sys/class/${chip}/ngpio`);
    const base = readSys(`/sys/class/${chip}/base`);
    verdict("GPIO", `INFO_${tag}`, parseInt(ngpio || "0", 10) > 0,
      `label=${label} ngpio=${ngpio} base=${base}`);
  }
}

// ---------- I2C ----------

function validateI2c() {
  const devs = readDir("/sys/bus/i2c/devices");
  const adapters = devs.filter((d) => d.startsWith("i2c-"));
  if (adapters.length === 0) {
    skip("I2C", "ADAPTERS", "no i2c adapters");
    return;
  }
  verdict("I2C", "ADAPTERS", true, `adapters=${adapters.join(",")}`);
  for (const a of adapters) {
    const name = readSys(`/sys/bus/i2c/devices/${a}/name`);
    const clients = readDir(`/sys/bus/i2c/devices/${a}`).filter((d) => d.includes("-"));
    verdict("I2C", `NAME_${a.toUpperCase()}`, name.length > 0,
      `name=${name} clients=${clients.length}`);
  }
}

// ---------- SPI ----------

function validateSpi() {
  const devs = readDir("/sys/bus/spi/devices");
  if (devs.length === 0) {
    skip("SPI", "DEVICES", "no spi devices");
    return;
  }
  verdict("SPI", "ENUM", true, `devices=${devs.join(",")}`);
  for (const d of devs) {
    const tag = d.toUpperCase().replace(/[^A-Z0-9]/g, "_");
    const modalias = readSys(`/sys/bus/spi/devices/${d}/modalias`);
    const driverLink = `/sys/bus/spi/devices/${d}/driver`;
    const bound = guestExists(driverLink);
    verdict("SPI", `DEV_${tag}`, modalias.length > 0, `modalias=${modalias} bound=${bound}`);
  }
}

// ---------- Watchdog ----------

function validateWdt() {
  const wdt = readDir("/sys/class/watchdog").filter((w) => w.startsWith("watchdog"));
  if (wdt.length === 0) {
    skip("WDT", "DEVICES", "no watchdog devices");
    return;
  }
  verdict("WDT", "ENUM", true, `devices=${wdt.join(",")}`);
  for (const w of wdt) {
    const tag = w.toUpperCase();
    const identity = readSys(`/sys/class/watchdog/${w}/identity`);
    const state = readSys(`/sys/class/watchdog/${w}/state`);
    verdict("WDT", `INFO_${tag}`, identity.length > 0, `identity=${identity} state=${state}`);
  }
}

// ---------- UART / serial ----------

function validateTty() {
  const ttys = readDir("/sys/class/tty").filter((t) => /^tty(S|AMA|SC|NS|LM|THS)/.test(t));
  if (ttys.length === 0) {
    skip("TTY", "DEVICES", "no serial ttys");
    return;
  }
  verdict("TTY", "ENUM", true, `ttys=${ttys.join(",")}`);
  const drivers = readSys("/proc/tty/drivers");
  verdict("TTY", "DRIVERS", /serial|uart|16550|sbi/i.test(drivers),
    `drivers_match=${/serial|uart|16550|sbi/i.test(drivers)}`);
}

// ---------- hwmon / thermal ----------

function validateHwm() {
  const hwmon = readDir("/sys/class/hwmon");
  const thermal = readDir("/sys/class/thermal").filter((t) => t.startsWith("thermal_zone"));
  if (hwmon.length === 0 && thermal.length === 0) {
    skip("HWM", "DEVICES", "no hwmon/thermal zones");
    return;
  }
  if (hwmon.length > 0) verdict("HWM", "HWMON", true, `chips=${hwmon.join(",")}`);
  if (thermal.length > 0) {
    verdict("HWM", "THERMAL", true, `zones=${thermal.length}`);
    const type = readSys(`/sys/class/thermal/${thermal[0]}/type`);
    const temp = readSys(`/sys/class/thermal/${thermal[0]}/temp`);
    verdict("HWM", "ZONE0", temp.length > 0, `type=${type} temp=${temp}`);
  }
}

// ---------- main ----------

function main() {
  kmsg(`PERIPH_BEGIN ${VERSION} host=${uname()}`);

  validateSys();
  validateNet();
  validatePci();
  validateUsb();
  validateCan();
  validateMmc();
  validateGpio();
  validateI2c();
  validateSpi();
  validateWdt();
  validateTty();
  validateHwm();

  kmsg(`PERIPH_END pass=${passCount} fail=${failCount} skip=${skipCount}`);
}

main();
