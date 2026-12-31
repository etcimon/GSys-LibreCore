// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

import { readFile, stat } from 'node:fs/promises'

const base = process.env.DOCS_BASE_PATH ?? '/GSys-LibreCore'
const pages = new Map()
const failures = new Set()
let count = 0

for await (const path of new Bun.Glob('**/*.mdx').scan('pages')) {
  const stem = path.replaceAll('\\', '/').slice(0, -4).replace(/(^|\/)index$/, '')
  const html = await readFile(`dist/${stem || 'index'}.html`, 'utf8')
  pages.set(`${base}/${stem}`, html)
}

if (!pages.has(`${base}/`)) throw new Error('Missing handbook home page')
for (const [path, html] of pages) {
  for (const [, href] of html.matchAll(/<a\b[^>]*?\bhref="([^"]*)"/g)) {
    const url = new URL(href, `https://docs.invalid${path}`)
    if (url.origin !== 'https://docs.invalid') continue
    count++
    if (url.pathname.startsWith(`${base}/`) && url.pathname.endsWith('.png') && !url.hash) {
      const asset = `dist${url.pathname.slice(base.length)}`
      if (!(await stat(asset).catch(() => null))?.isFile()) failures.add(`${path} -> ${href}`)
      continue
    }
    const target = pages.get(url.pathname === base ? `${base}/` : url.pathname)
    const id = decodeURIComponent(url.hash.slice(1))
    if (!target || (id && !target.includes(`id="${id}"`))) {
      failures.add(`${path} -> ${href}`)
    }
  }
}

console.log(`${pages.size} pages, ${count} internal links, ${failures.size} broken targets`)
if (failures.size) {
  console.error([...failures].join('\n'))
  process.exitCode = 1
}
