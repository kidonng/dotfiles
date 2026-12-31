---
name: tern-surface-bun
description: >-
  Builds and verifies single-file Bun TSX tools that draw native Tern UI through
  the Tern Surface Protocol (@stencil-hq/tern), using Bun auto-install and testing
  against a real Tern pane. Use when asked to render a dashboard, table, monitor,
  or TUI with Tern, port plain CLI output to Tern, use @stencil-hq/tern without
  installing dependencies, or debug Tern TSP frames and verification.
---

# Tern Surface Protocol with Bun single-file apps

## When to use

- A CLI/dashboard should render natively in Tern instead of ANSI text.
- The deliverable is one Bun script with no project manifest.
- Tern rendering needs end-to-end verification in the real Tern runtime.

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
   - live mode (`--watch`): `const session = await connect({ app: "..." })`;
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
  panes: keep the most identifying text inside the `grow` cell (for example
  `owner/repo#number · event`) so narrow panes remain useful.
- Keep machine values (IDs, times, numbers) in `mono`/tabular columns.
- Render local times for humans (`new Date(iso).toTimeString().slice(0, 8)` or
  `Intl.DateTimeFormat`), but keep JSON output in ISO 8601 UTC.

## Verify in real Tern

Launch the script in a real Tern block (clean up afterwards):

```sh
rm -f /tmp/app-tsp.jsonl
tern split @focused right --json --cwd "$PWD" --keep-open -- \
  env TERN_TSP_RECORD=/tmp/app-tsp.jsonl bun app.tsx --watch --interval 60
# -> {"block": <id>, ...}

# Wait for the first fetch, then inspect:
tern capture <block> --surfaces
jq -c 'select(.dir=="in" and .body.ev?=="error")' /tmp/app-tsp.jsonl
jq -r 'select(.dir=="out" and .verb=="f") | "s=\(.body.s) ops=\(.body.ops|length)"' /tmp/app-tsp.jsonl

# Drive keys and verify state changes / close:
tern send <block> keys down
tern send <block> keys r
tern send <block> keys q
tern close <block>
```

Important verification details:

- `TERN_TSP_RECORD` records every TSP message as JSONL; use it to catch protocol
  `ev:"error"`, missing acks, and frame sequence changes after key input.
- `tern capture <block> --surfaces` text extraction may omit stats/table/card
  bodies. For visual proof use a Tern/macOS window screenshot (e.g. `computer`
  helper) or inspect the recorded frame tree; do not assume missing text means
  missing UI.
- On macOS, screenshots of the real Tern window confirm layout/responsiveness.
- Close test blocks with `tern close <block>`; delete temporary JSONL files.
- Without Tern (or in non-TTY), test `TERN_TSP=0 bun app.tsx` (plain fallback),
  `bun app.tsx --json`, and `--watch` fallback with a short timeout.

### Protocol framing gotcha

Documentation renders APC as `ESC _ tsp;...` (visual spacing). On the wire the
bytes are `\x1b_tsp;q;{...}\x1b\\` (ESC, underscore, `tsp;` with **no space**).
If building a fake PTY harness, reply to the hello query with
`\x1b_tsp;r;{"r":"hello",...}\x1b\\`, ack frames with
`\x1b_tsp;e;{"ev":"ack","sf":"...","s":N}\x1b\\`, and send DA1 `\x1b[?62;52;c`.

## Domain note: RobOMP submission budget monitoring

When reconstructing roboomp (https://github.com/stencil-hq/roboomp) quota from
public GitHub data:

- Admission happens before the 👀 reaction: rate-limited events are silently
  skipped, so a fresh bot 👀 timestamp is the observable admission signal.
- Defaults: 3 submissions / 3600s sliding window per login, 10 for
  `CONTRIBUTOR`, unlimited for `OWNER`/`MEMBER`/`COLLABORATOR` and `rate_limit_unlimited`.
  The budget is shared across all target repositories of the same roboomp deployment.
- Count candidates across issue opened/reopened, issue comments, review comments
  on bot PRs, and non-draft PR opened/reopened/ready_for_review. Different event
  types share the same 3-submission budget.
- GitHub reactions are idempotent per subject: reopening an issue that already
  has roboomp's 👀 produces no new reaction. Attribute each reaction timestamp to
  the latest candidate on that subject at or before it; do not independently
  match one reaction to every event on the issue. Replay the sliding window when
  a stale reopen occurred to infer admission.
- Blind spot: an event admitted into the queue but later dropped silently by a
  handler consumes budget with no 👀; public data cannot observe it.

## mise dotfiles false-positive secret scan

If `mise dot sync` reports a `token = ...` line as a secret in an old checkpoint:

- Editing the current file alone does not unblock old saved versions.
- Rename harmless local variables (e.g. `token` -> `ghToken`) to prevent new hits.
- Add the exact matched scalar to `[settings.history].allow_secret_values` in
  `~/.config/mise/config.toml`. The installed scanner treats a structured bare
  assignment scalar through end-of-line; it may require a trailing semicolon in
  the allowlisted value.
- Run `mise dot save` then `mise dot sync`; verify `mise dot status` has no
  publish error.
