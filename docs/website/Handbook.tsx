// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
import Link from 'next/link'

const journeys = [
  ['/hyp8/porting', 'Port a feature to <20 FO4', 'Author functional RTL in core/ or corev_apu/, screen with sv-timing, and port to out_rtl with agents.'],
  ['/hyp8/sv-intrinsics', 'Read the <20 FO4 SV manual', 'Explore staggered ALUs, age-matrix tournaments, SRAM launch reads and cut-minimized RTL intrinsics.'],
  ['/corev-apu/coherence-ewt', 'Coherence & eWT prefetching', 'Understand hub-owned invalidation, write-update, posted WR_ID writes and L1/L2/L3 stream prefetchers.'],
  ['/corev-apu/apu', 'Explore SoC peripherals', 'Inspect the Venus Vulkan APU, 10G Ethernet, xHCI USB, PCIe RC/EP, CAN 2.0B, DisplayPort, HDMI and Storamic.'],
  ['/guides/agent-workflow', 'Delegate to Devin & Carbon', 'Pair Devin + GPT-6.3 for integration and trace triage with Gemini 4 Carbon for algorithmic FO4 cuts.'],
  ['/software/gpt2', 'Measure GPT-2 decode (~60x)', 'Trace resident weight panels from Python and QEMU to 512-MAC Storamic RTL cycle counters.'],
]

export default function Handbook() {
  return <>
    <div className="scope">
      <span className="instrument">G6LC / ENGINEERING HANDBOOK · CORE/ + COREV_APU/ → &lt;20 FO4 OUT_RTL</span>
      <h1>GSys LibreCore</h1>
      <p>Author clean RISC-V CPU, coherent eWT cache, SI tensor and desktop/router peripheral RTL in core/ and corev_apu/ — then port through sv-timing to &lt;20 FO4.</p>
      <Link href="/getting-started">Get started <span aria-hidden="true">→</span></Link>
      <svg viewBox="0 0 560 94" role="img" aria-label="Example handshake: valid holds during a stall and transfers when ready rises.">
        <g fill="currentColor" fontSize="12">
          <text x="0" y="21">clk</text><text x="0" y="50">valid</text><text x="0" y="79">ready</text>
        </g>
        <path d="M65 22h35V7h40v15h40V7h40v15h40V7h40v15h40V7h40v15h40V7h40v15h40V7h40v15h20" />
        <path d="M65 51h80V36h310v15h105M65 80h235V65h108v15h152" />
        <path className="sample" d="M340 0v93" />
        <circle cx="340" cy="36" r="4" /><circle cx="340" cy="65" r="4" />
      </svg>
    </div>
    <div className="journeys">
      {journeys.map(([url, name, detail], i) => <Link href={url} key={url}>
        <span className="instrument">0{i+1} /</span>
        <strong>{name}</strong><span>{detail}</span>
      </Link>)}
    </div>
  </>
}
