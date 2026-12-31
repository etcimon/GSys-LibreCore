// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

import type { DocsThemeConfig } from 'nextra-theme-docs'

const config: DocsThemeConfig = {
  logo: (
    <span style={{ display: 'flex', alignItems: 'center', gap: '0.5rem' }}>
      <svg width="34" height="32" viewBox="0 0 34 32" aria-hidden="true">
        <path d="M1 21h7V7h9v18h9V11h7" stroke="#099787" strokeWidth="4" fill="none" />
      </svg>
      <span style={{ fontWeight: 650, letterSpacing: '-0.01em' }}>
        GSys LibreCore
      </span>
    </span>
  ),
  color: {
    hue: 173,
    saturation: 88,
  },
  project: {
    link: 'https://github.com/etcimon/GSys-LibreCore',
  },
  chat: {
    link: 'https://github.com/etcimon/GSys-LibreCore/discussions',
  },
  docsRepositoryBase: 'https://github.com/etcimon/GSys-LibreCore/tree/master/docs/website',
  footer: {
    content: <span>Documentation © {new Date().getFullYear()} Etienne Cimon · MIT. Hardware and third-party licenses vary.</span>,
  },
  sidebar: {
    defaultMenuCollapseLevel: 1,
    toggleButton: true,
  },
  toc: {
    backToTop: true,
    title: 'On this page',
  },
  navigation: {
    prev: true,
    next: true,
  },
  darkMode: true,
  nextThemes: {
    defaultTheme: 'light',
  },
  search: {
    placeholder: 'Search the handbook',
  },
}

export default config
