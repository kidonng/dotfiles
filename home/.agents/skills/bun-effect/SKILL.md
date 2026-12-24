---
name: bun-effect
description: >-
  Guides scaffolding, developing, refactoring, and verifying TypeScript projects
  built on Bun and Effect v4 (effect@^4, @effect/platform-bun, @effect/sql-sqlite-bun).
  Use when creating a new Bun + Effect service/CLI, writing Effect v4 services and
  Layers, migrating away from node:* imports or Effect v3 idioms, configuring Bun
  native check/lint/fmt/test scripts, or debugging Effect v4 / Bun runtime gotchas.
---

# Bun + Effect v4 Development Guide

Use this skill when building or maintaining TypeScript applications on **Bun** and **Effect v4**.

## 1. Authoritative Docs First

When `node_modules/effect` is present in the workspace, treat these local files as the authoritative Effect v4 API reference before relying on prior knowledge or Effect v3 patterns:

- `node_modules/effect/AGENTS.md`
- `node_modules/effect/ai-docs/`

## 2. Project Scaffolding & Bun Tooling

### Dependencies

Install latest compatible versions unless pinned by the project:

- Core: `effect`, `@effect/platform-bun`
- SQLite (optional): `@effect/sql-sqlite-bun`
- Types: `@types/bun` (devDependency)
- Do not add `dotenv`, `eslint`, `prettier`, or `tsx` unless requested — Bun loads `.env` automatically and ships native typecheck, lint, format, and test runners.

### `package.json` Scripts

```json
{
  "type": "module",
  "scripts": {
    "start": "bun run src/main.ts",
    "dev": "bun --watch run src/main.ts",
    "typecheck": "bun check",
    "lint": "bun lint --no-script",
    "format": "bun fmt",
    "test": "bun test"
  }
}
```

- **Gotcha**: Always pass `--no-script` in `"lint": "bun lint --no-script"`. Plain `"lint": "bun lint"` calls itself recursively.

### `tsconfig.json` Baseline

Enable strict safety flags with Bun bundler resolution:

- `"strict": true`, `"noUncheckedIndexedAccess": true`, `"noFallthroughCasesInSwitch": true`, `"noImplicitOverride": true`
- `"module": "Preserve"`, `"moduleResolution": "bundler"`, `"allowImportingTsExtensions": true`, `"verbatimModuleSyntax": true`, `"noEmit": true`, `"types": ["bun"]`

## 3. Effect v4 Core Rules

Follow these conventions consistently (concrete code examples in [effect-v4-cheatsheet.md](./references/effect-v4-cheatsheet.md)):

1. **Services**: Define with `Context.Service<Self, Shape>()("<pkg>/<path>/<Name>")` + `static readonly layer = Layer.effect(...)` returning `Self.of({ ... })`. Avoid Effect v3 `Context.Tag` / `Effect.Service`.
2. **Effect Functions**:
   - Use `Effect.gen` inline; use `Effect.fn("Service.method")` for traced methods and `Effect.fnUntraced` for hot paths.
   - Pass combinators as extra arguments to `Effect.fn(...)`, **not** `.pipe(...)`.
   - Always `return yield* new MyError(...)` so TypeScript narrows unreachable code.
3. **Zero `node:*` Imports**: Replace Node built-ins with Effect native services (supplied by `BunServices.layer`) or Bun globals:
   - `node:fs` / `node:path` -> `FileSystem.FileSystem`, `Path.Path`
   - `node:os` / raw `process.env` -> `Config` (`Config.String`, `Config.Int`, `Config.Boolean`, `Config.Redacted`, `Config.option`)
   - `node:child_process` -> `ChildProcess` + `ChildProcessSpawner` (`effect/process`)
   - `fetch` / HTTP -> `HttpClient` / `HttpClientRequest` (`effect/http`) + `FetchHttpClient.layer`
   - `Date` / `Date.now` -> `DateTime` (`DateTime.now`, `DateTime.toEpochMillis`)
   - Manual type guards -> `Predicate` (`Predicate.isObject`, `Predicate.isString`, `Predicate.isNumber`)
   - Hashing -> `Bun.CryptoHasher` (or Web Crypto)
4. **Schemas & Errors**:
   - Define domain models and boundary inputs with `Schema.Struct` / `Schema.Class` and decode via `Schema.decodeUnknownEffect`.
   - Define typed errors with `Schema.TaggedError<E>()("E", { ... })` and handle with `Effect.catchTag` / `Effect.catchTags` / `Effect.catch`.
5. **High-Frequency Effect v4 API Differences (avoid v3 names)**:
   - Use `Effect.result` + `Result.isSuccess` / `Result.isFailure` (`res.success` / `res.failure`), **not** `Effect.either`.
   - Use `Effect.timeoutOrElse({ duration, orElse })`, **not** `onTimeout`.
   - Use `PubSub.take(subscription)` on `PubSub.subscribe` results, **not** `Queue.take`.
   - Use `Scope.close(scope, Exit.succeed(undefined))`, **not** `Exit.void`.
   - Use `Queue.bounded<T, Cause.Done>(n)` + `Queue.end(q)` to close `Stream.fromQueue(q)`.
   - Bridge callback APIs (e.g. `WebSocket`) with `Queue.offerUnsafe` and `Deferred.doneUnsafe(d, Effect.void | Effect.fail(err))`.
   - Inside a service layer that spawns dynamic background fibers later in method calls, capture `const serviceScope = yield* Effect.scope` during layer creation and fork with `Effect.forkIn(loop, serviceScope)` instead of `Effect.forkScoped`.

## 4. Bun Runtime & Testing Gotchas

- **`NODE_ENV=test` leaks to child processes**: `bun test` sets `NODE_ENV=test`. When integration tests spawn external CLIs that alter config/profile loading under `NODE_ENV=test`, filter `"NODE_ENV"` out of the child process env (`extendEnv: false`).
- **Scoped temp directories in tests**: Provide `BunServices.layer` and use `yield* fs.makeTempDirectoryScoped({ prefix: "test-" })` inside `Effect.scoped` so temp dirs are always cleaned up.
- **In-memory SQLite tests**: Expose a factory `makeSqliteLayer(filename: string)` and pass `":memory:"` in tests to exercise real SQL queries and migrations without touching disk.
- **`Bun.Image` in tests**: `new Bun.Image(pixels, { raw: ... })` is not in `bun-types`; pass a valid encoded buffer (e.g. a minimal 24-bit BMP or PNG) when testing image resizing.
- **Subprocess secret isolation**: Always spawn untrusted/agent child processes with `extendEnv: false` and an explicit env denylist (`OMP_ENV_DENY` / secret keys stripped).

## 5. Verification Checklist

Run the full check chain before completing a task or committing:

```bash
bun run format && bun run lint && bun run typecheck && bun test
```

Confirm:
1. `bun fmt` leaves no unformatted files.
2. `bun lint --no-script` reports 0 errors and 0 warnings.
3. `bun check` reports 0 type errors.
4. `bun test` passes all unit and integration tests.
