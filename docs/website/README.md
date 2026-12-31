# GSys LibreCore Docs Site

A Next.js + Nextra documentation site for **GSys LibreCore** (shorthand **LibreCore**,
code prefix **G6LC**) — a source-available RISC-V project derived from OpenHW CVA6.

This site is the **primary human-facing** documentation for monorepo layers
(worktree, build-platform, boards, PDK, **sv-timing**, agent workflows).
Sphinx manuals under `docs/01_…` remain OpenHW-lineage references. Edit-time
authority for agents stays in repo-root `AGENTS*.md` and package guides. See
`docs/README.md` for the three-plane map.

## Quick start

From the repo root:

```bash
./docs.sh dev     # Linux / macOS / WSL / Git-Bash
.\docs.ps1 dev    # Windows PowerShell
```

Or directly inside this directory:

```bash
bun install
bun run dev
```

## Build for static hosting

```bash
./docs.sh build
```

The static export lands in `docs/website/dist/`.
From `docs/website/`, run `bun run typecheck` and, after the export, `bun run check:links`.
The latter checks each MDX route and its rendered local links and anchors under
`DOCS_BASE_PATH`. It does not fetch external sites. `bun run start` serves the export.

## Deployment

`.github/workflows/deploy-docs.yml` builds this site on every push to `master`
that touches `docs/website/**` and publishes it with the GitHub Pages actions
(`configure-pages` → `upload-pages-artifact` → `deploy-pages`). The live site is
<https://etcimon.github.io/GSys-LibreCore/>, sourced from
<https://github.com/etcimon/GSys-LibreCore>.

Project Pages sites are served under `/<repository-name>/`, so `next.config.mjs`
defaults `basePath`/`assetPrefix` to `/GSys-LibreCore`. Set `DOCS_BASE_PATH`
(empty for a custom-domain site root, or `/<fork-name>` on a fork) to deploy
under a different root; the workflow derives it from the repository name and
`preview.mjs` honours the same variable.

## Site map (top-level)

| Section | Path | Focus |
|---|---|---|
| Handbook | `pages/index.mdx`, `Handbook.tsx` | Task-oriented entry points and timing diagram |
| Getting Started | `pages/getting-started.mdx` | Configuration + first host-only tests |
| Verification | `pages/verification/` | Remote Linux, tracedb, Verilated performance, MC8, boot and restore |
| Hyp8 & `<20 FO4` | `pages/hyp8/` | `core/`/`corev_apu/` → `sv-timing` → `out_rtl` agentic porting, `<20 FO4` SV manual, `HypCfg` & qualification |
| Software | `pages/software/` | BIOS, QEMU, tensor and GPT-2, Storamic, libraries and compilers |
| Architecture | `pages/architecture/` | Worktree, upgrade program, SKU matrix, specs/DTS, SI development |
| Core & Uncore Peripherals | `pages/core/`, `corev-apu/` | OoO, SMT, H, RVV, Coherence & eWT L1/L2/L3 prefetch, SI Island, Venus APU, DP/HDMI, Net, USB/PCIe/CAN, Storamic |
| Boards & PDK (`Incomplete`) | `pages/corev-mb/`, `technology/` | Board JSON/SKiDL and foundry PDK guard-macro workflows (marked `Incomplete` in sidebar & headers) |
| Build Platform | `pages/build-platform/` | Commands, probe/verify, timings, extending |
| sv-timing | `pages/sv-timing/` | Structural FO4 tutorial, analyzer internals and mapped STA |
| Guides | `pages/guides/` | Agent workflow, building docs |

## Add a page

1. Create a `.mdx` file under `pages/<section>/`.
2. Add YAML frontmatter with `title` and `description`.
3. Add the file name to the section's `_meta.ts` for sidebar order.
4. Use site-root links such as `[Test a candidate](/hyp8/qualification)`.
   Include the starting directory, prerequisites, success condition and what the example does not establish.

## License

The code in this directory is MIT (Etienne Cimon) per the repo-root
`.licensing-policy`. Markdown content does not carry a license header.
