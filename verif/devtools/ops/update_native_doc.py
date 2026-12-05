from pathlib import Path
p=Path('architecture/uncore/g6lc-embedded-network-controller.md')
s=p.read_bytes().decode('utf-8').replace('\r\n','\n')
needle='''Port `p` uses virtio-mmio base `0x3000_8000 + p*0x200`. An eight-port router configuration occupies `0x8000..0x8fff`. This placement is deliberately above the legacy RX window (`0x4000..0x7fff`) so the two software-visible personalities do not overlap.

## 4. Interrupt map
'''
insert='''Port `p` uses virtio-mmio base `0x3000_8000 + p*0x200`. An eight-port router configuration occupies `0x8000..0x8fff`. This placement is deliberately above the legacy RX window (`0x4000..0x7fff`) so the two software-visible personalities do not overlap.

### 3.1 Native capability/control/status window

The top 4 KiB of the controller aperture is the first-party G6LC diagnostic personality. It is independent of the stock virtio ABI; Linux/OpenWrt correctness must never depend on it. The currently implemented window is:

```
offset      meaning
+0xf000     magic, 32'h4736_4e54 ("G6NT")
+0xf004     version/geometry: PHY mode, datapath width, port count, version 1
+0xf008     capabilities: virtio, legacy reservation, wide stream, cache invalidation,
            scrambled PCS, PMA16 gearbox, native statistics/control
+0xf00c     per-port link-up bitmask
+0xf010     reported speed in Mbit/s
+0xf014     MTU in upper halfword, virtqueue depth in lower halfword
+0xf018/1c  offered virtio device-feature bitmap low/high words
+0xf020/24  base MAC low/high bits and virtio slot stride
+0xf028     native control: bit 0 resets all wire statistics when written as one
+0xf100+p*0x20+0x00/04  port p TX/RX wire-frame counters
+0xf100+p*0x20+0x08/0c  port p TX wire-byte counter low/high
+0xf100+p*0x20+0x10/14  port p RX wire-byte counter low/high
+0xf100+p*0x20+0x18     port p status, currently link in bit 0
```

Writes outside `+0xf028` complete with an error. The statistics are non-invasive wrapping counters in the controller clock domain. TX bytes/frames count acceptance at the controller wire-stream seam; RX bytes/frames count acceptance into the receive MAC. Because these are wire-stream counters, their byte counts include preamble/SFD and FCS octets. The initial control surface intentionally covers statistics reset only; port enables, filters, interrupt moderation and offload controls must be added only with the corresponding real data-plane behavior rather than as inert register placeholders.

## 4. Interrupt map
'''
if needle not in s: raise SystemExit('doc needle missing after newline normalization')
s=s.replace(needle,insert,1)
p.write_bytes(s.replace('\n','\r\n').encode('utf-8'))
print('documented native register window')
