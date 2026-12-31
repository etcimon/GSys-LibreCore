// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

import { useRouter } from 'next/router'
import { useState } from 'react'

export function Frame({ skyline = false }: { skyline?: boolean }) {
  const { basePath } = useRouter()
  const src = `${basePath}/${skyline ? 'vulkan-skyline' : 'g6lc_game_1080p_hidpi'}.png`
  return (
    <figure style={{ marginTop: '1.25rem' }}>
      <a href={src}>
        <img src={src} width={skyline ? 640 : 1920} height={skyline ? 240 : 1080}
          style={{ borderRadius: 12, height: 'auto', width: '100%' }}
          alt={skyline ? 'The original terrace at left and nine jade towers behind it at right.'
            : 'A knight crosses a bridge toward a castle with blue towers and floating crystals.'} />
      </a>
      <figcaption style={{ fontSize: '0.875rem', marginTop: 8 }}>
        {skyline ? 'Stock scene (left) and default skyline (right). Both rendered at 320 x 240 with Mesa llvmpipe, Vulkan 1.4.318, SSAA 1.'
          : 'Game scene, 1920 x 1080. Open the image at full resolution. This reference frame is separate from the smaller tutorial scene.'}
      </figcaption>
    </figure>
  )
}

export default function Skyline() {
  const [count, setCount] = useState(9)
  const [peak, setPeak] = useState(4)
  const towers = Array.from({ length: count }, (_, i) => ({
    x: (i / (count - 1) - 0.5) * 10,
    h: 1 + (peak - 1) * (1 + Math.cos(i * 2.4)) / 2,
  }))
  const f = (v: number) => `${v.toFixed(3)}f`
  const source = `{
    const float jade[3] = {0.08f, 0.63f, 0.57f};
    objs[nobj].first = nv;
    m4_ident(objs[nobj].model);
    nobj++;
${towers.map(({ x, h }) => `    emit_box_solid(${f(x)}, ${f(h / 2)}, -6.0f, 0.7f, ${f(h)}, 0.7f, jade);`).join('\n')}
    obj_end();
}`
  return (
    <section aria-label="Skyline generator" style={{ marginTop: 20 }}>
      <svg viewBox="0 0 600 250" role="img" aria-label={`Oblique preview of ${count} towers up to ${peak} units tall`}
        style={{ width: '100%', borderRadius: 12, background: 'linear-gradient(#0a2130, #124653)' }}>
        <path d="M0 210L600 174V250H0Z" fill="#071e2c" />
        {towers.map(({ x, h }, i) => {
          const height = h * 32
          return <g key={i} transform={`translate(${280 + x * 48} ${213 - x * 3})`}>
            <path d={`M0 0l33.6 -2v-${height}l-33.6 2Z`} fill="#16ad9a" />
            <path d={`M33.6 -2l11 -8v-${height}l-11 8Z`} fill="#087269" />
            <path d={`M0 -${height}l33.6 -2 11 -8 -33.6 2Z`} fill="#94f8d7" />
          </g>
        })}
        <text x="20" y="28" fill="#c6f6ef" fontFamily="monospace" fontSize="13">GEOMETRY PREVIEW / SVG</text>
      </svg>
      <div style={{ display: 'flex', flexWrap: 'wrap', gap: 20, marginBlock: 16 }}>
        <label>Towers: {count}<input type="range" min="3" max="13" value={count}
          style={{ display: 'block', accentColor: '#008578' }} onChange={e => setCount(e.target.valueAsNumber)} /></label>
        <label>Peak height: {peak}<input type="range" min="2" max="5" value={peak}
          style={{ display: 'block', accentColor: '#008578' }} onChange={e => setPeak(e.target.valueAsNumber)} /></label>
      </div>
      <output>{count * 10} triangles / {count * 30} vertices / 1 extra draw</output>
      <pre style={{ overflowX: 'auto', padding: 16, marginTop: 12, background: '#071e2c', color: '#bdffea', borderRadius: 10, fontSize: 13 }}>{source}</pre>
      <a download="skyline.inc" href={`data:text/plain;charset=utf-8,${encodeURIComponent(source + '\n')}`}
        style={{ display: 'inline-block', marginTop: 12, padding: '8px 16px', background: '#00695d', color: 'white', borderRadius: 8 }}>Download skyline.inc</a>
    </section>
  )
}
