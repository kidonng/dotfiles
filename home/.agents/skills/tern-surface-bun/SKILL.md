---
name: tern-surface-bun
description: >-
  Builds and verifies single-file Bun TSX tools that draw native Tern UI through
  the Tern Surface Protocol (@stencil-hq/tern), using Bun auto-install and testing
  with tern shot or a real Tern pane. Use when asked to render a dashboard, table,
  picker, or TUI with Tern, port plain CLI output to Tern, use @stencil-hq/tern
  without installing dependencies, or debug Tern TSP frames and verification.
---

# Tern Surface Protocol with Bun single-file apps

## When to use

- A CLI/dashboard should render natively in Tern instead of ANSI text.
- The deliverable is one Bun script with no project manifest.
- Tern rendering needs end-to-end visual and protocol verification.

Read first:

- Tern Surface Protocol: https://docs.stencil.so/tern/protocol/index.html
- Designing Views: https://docs.stencil.so/tern/guides/design.html
- Element vocabulary: https://docs.stencil.so/tern/elements/index.html
- SDKs: https://docs.stencil.so/tern/protocol/sdks.html

## Dependencies: use Bun auto-install

Do **not** create `package.json`, `node_modules`, or run `bun install` for a single
script. Import `@stencil-hq/tern` directly; Bun auto-installs it into its global
cache on first execution (https://bun.com/docs/runtime/auto-install).

```tsx
#!/usr/bin/env bun
// @jsxImportSource @stencil-hq/tern
import { connect, plain, print, span } from "@stencil-hq/tern";
```

- Use a `.tsx` file and the `// @jsxImportSource @stencil-hq/tern` pragma at the
  top (after the shebang). No `tsconfig.json` is needed.
- Lowercase JSX tags are Tern kinds (`<col>`, `<card>`, `<table>`, `<stats>`,
  `<button>`, ...); `<span s="muted">` builds styled spans inside text kinds.
- `bun build` does **not** auto-install dependencies. Syntax-check with
  `bun build file.tsx --external @stencil-hq/tern --external @stencil-hq/tern/jsx-runtime`,
  and use `bun file.tsx` for real execution.

## Application structure

Recommended single-file layout:

1. Data/API layer and typed report model.
2. View builders returning JSX nodes (pure functions of state).
3. Transport mode selection:
   - `--json`: machine-readable output; keep timestamps ISO UTC.
   - one-shot in Tern/non-Tern: `await print(view, { font: "sans" })` —
     opens a static `flow` surface with `listen: false`; outside Tern the SDK
     writes `plain(view)`.
   - live mode: `const session = await connect({ app: "..." })`;
     if null fallback to `plain(view)` on a timer; else open a screen surface:
     `session.open({ mode: "screen", title: "...", font: "sans", closable: true })`.
4. Handle keys: `r` refresh, `up`/`down` or `j`/`k` selection, `q`/`escape`/Ctrl-C quit.
5. On quit: set a `closed` flag, clear intervals, `await session.close()`. Guard
   `draw()` with the closed flag so an in-flight fetch cannot render into a closed surface.

Follow the Tern design guide:

- Page layout: head row (`row justify="between"`) + flat `stats` strip + full-width
  selectable `table` beside the selected row's detail `card` + key legend in the dock.
- Use native kinds (`table`, `stats`, `card`, `kv`, `badge`, `button`, `skeleton`,
  `spinner`) rather than custom `el`/CSS.
- Use semantic `tone`s and span tokens only; no hex colors.
- Provide loading (`skeleton`), empty (`table empty`), error (error `card` with
  Retry), and success states.
- Tables have one `grow` column. Column `priority` decides what hides in narrow
  panes: keep the most identifying text inside the `grow` cell (for example a
  name combined with a short secondary label) so narrow panes remain useful.
- Keep machine values (IDs, times, numbers) in `mono`/tabular columns.
- Render local times for humans (`new Date(iso).toTimeString().slice(0, 8)` or
  `Intl.DateTimeFormat`), but keep JSON output in ISO 8601 UTC.

## Verify offscreen with `tern shot` (preferred)

`tern shot` runs a scenario file against a headless Tern window and writes a PNG
plus layout JSON for every `shot` command. It needs no real monitor/window
screenshot, so use it first for layout and visual checks.

Create a scenario (for example `/tmp/app-shot.txt`):

```text
size 1512 949
ready
run "cd /path/to/dir && env TERN_TSP_RECORD=/tmp/app-tsp.jsonl bun app.tsx --watch --interval 60"
plugins expect "App title"
plugins expect "text that only appears after data loads"
wait 500
shot app-dashboard
```

Run it:

```sh
rm -f /tmp/app-tsp.jsonl
rm -rf /tmp/app-shots
tern shot /tmp/app-shot.txt --out /tmp/app-shots --theme light
# -> /tmp/app-shots/app-shot/app-dashboard.png
#    /tmp/app-shots/app-shot/app-dashboard.layout.json
```

Then read the PNG with an image reader (or inspect its layout JSON) to verify
the real rendered page. Without `--theme light`, `tern shot` runs both light and
dark (scenario names get `-dark`) and takes about twice as long.

`tern shot` pitfalls and reliable waits:

- `run "<command>"` starts the command in the focused shell and returns after
  ~1.2 s if it keeps running. It does not wait for async HTTP/data work.
- `plugins expect "<text>"` waits for text in the focused terminal's main/dock
  or native lens view, including Tern Surface Protocol surfaces from standalone
  programs; use it to wait for the app title and for data that arrives after a
  fetch. `wait MS` advances headless virtual time, not real network work.
- `tern shot` scenarios run non-interactively and may lack the caller's
  keychain/credential environment (for example `gh auth token` can fail while
  the same script works in a live pane). Provide a non-interactive flag/fixture
  in the scenario so the app can fetch public data, and never put secrets in the
  scenario file. If PATH lacks the bun executable, call it by absolute path.
- `expect-node "<selector>"` targets mounted DOM elements and is useful for
  `sf-*` selectors, but `plugins expect "text"` is the direct way to wait on a
  TSP surface's content.
- `TERN_TSP_RECORD` inside the `run` command records every TSP message as JSONL;
  use it to catch protocol `ev:"error"`, missing acks, and frame sequence changes
  after input. Example checks:

```sh
jq -c 'select(.dir=="in" and .body.ev?=="error")' /tmp/app-tsp.jsonl
jq -r 'select(.dir=="out" and .verb=="f") | "s=\(.body.s) ops=\(.body.ops|length)"' /tmp/app-tsp.jsonl
```

## Verify interactively in a real Tern pane

Use a real block when testing key handling, live panes, or actual terminal layout:

```sh
rm -f /tmp/app-tsp.jsonl
tern split @focused right --json --cwd "$PWD" --keep-open -- \
  env TERN_TSP_RECORD=/tmp/app-tsp.jsonl bun app.tsx --watch --interval 60
# -> {"block": <id>, ...}

tern capture <block> --surfaces   # partial text; may omit stats/table/card bodies
tern send <block> keys down
tern send <block> keys r
tern send <block> keys q
tern close <block>
```

Use `tern shot` for reliable visual proof; use a live pane + `tern send` for
keyboard/state transitions. Full-window screenshots via the `computer` helper
are a last resort when live-pane layout or real-window behavior cannot be
covered by `tern shot`.

## Protocol framing gotcha

Documentation renders APC as `ESC _ tsp;...` (visual spacing). On the wire the
bytes are `\x1b_tsp;q;{...}\x1b\\` (ESC, underscore, `tsp;` with **no space**).
If building a fake PTY harness, reply to the hello query with
`\x1b_tsp;r;{"r":"hello",...}\x1b\\`, ack frames with
`\x1b_tsp;e;{"ev":"ack","sf":"...","s":N}\x1b\\`, and send DA1 `\x1b[?62;52;c`.
