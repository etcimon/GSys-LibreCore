// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
import Link from 'next/link'

const journeys = [
  ['/architecture/worktree', 'Find a subsystem', 'Trace a feature from its config package to its consumers and tests.'],
  ['/guides/agent-workflow', 'Plan an agent task', 'Give Devin a bounded change, a failing case and a stopping rule.'],
  ['/verification/remote', 'Bring up a builder', 'Provision Linux, run an isolated bench and collect its verdict.'],
  ['/verification/debugging', 'Investigate a failure', 'Turn a boot log into a timeline, then into a small regression.'],
  ['/sv-timing/reduction', 'Shorten a critical path', 'Reduce priority logic in Hyp8 without changing the winning lane.'],
  ['/software/gpt2', 'Measure GPT-2 decode', 'See which weight transfers disappear and what the cycle count means.'],
]

export default function Handbook() {
  return <>
    <div className="scope">
      <span className="instrument">G6LC / ENGINEERING HANDBOOK</span>
      <h1>GSys LibreCore</h1>
      <p>Build and test a configurable RISC-V system, from a single instruction to a multicore Linux machine.</p>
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
