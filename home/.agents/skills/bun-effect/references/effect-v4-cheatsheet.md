# Effect v4 + Bun Patterns & Cheatsheet

Concrete snippets verified on `effect@^4.2.2`, `@effect/platform-bun@^4.2.2`, `@effect/sql-sqlite-bun@^4.2.2`, and Bun 1.5+.

## 1. Service + Layer + Typed Error

```ts
import { Context, Effect, Layer, Schema } from "effect";

export class MyError extends Schema.TaggedError<MyError>()("MyError", {
  message: Schema.String,
  cause: Schema.optional(Schema.Defect()),
}) {}

export class Greeter extends Context.Service<
  Greeter,
  {
    greet(name: string): Effect.Effect<string, MyError>;
  }
>()("my-app/Greeter") {
  static readonly layer = Layer.effect(
    Greeter,
    Effect.gen(function* () {
      const greet = Effect.fn("Greeter.greet")(
        function* (name: string): Effect.fn.Return<string, MyError> {
          if (name.trim().length === 0) {
            return yield* new MyError({ message: "name must not be empty" });
          }
          return `Hello, ${name}`;
        },
        // Pass combinators as extra arguments to Effect.fn, not .pipe
        Effect.annotateLogs({ service: "Greeter" }),
      );

      return Greeter.of({ greet });
    }),
  );
}
```

## 2. Config Service (`Config` + `Path`)

```ts
import { Config, Context, Effect, Layer, Option, Path, Redacted } from "effect";

export class AppConfig extends Context.Service<
  AppConfig,
  {
    readonly apiKey: Redacted.Redacted<string>;
    readonly dataDir: string;
    readonly profile: Option.Option<string>;
  }
>()("my-app/AppConfig") {
  static readonly layer = Layer.effect(
    AppConfig,
    Effect.gen(function* () {
      const path = yield* Path.Path;
      const apiKey = yield* Config.Redacted("API_KEY");
      const dataDirRaw = yield* Config.String("DATA_DIR").pipe(
        Config.withDefault("./data"),
      );
      const profile = yield* Config.option(Config.String("APP_PROFILE"));
      return AppConfig.of({
        apiKey,
        dataDir: path.resolve(dataDirRaw),
        profile,
      });
    }),
  );
}
```

## 3. Error Inspection & Timeouts (v4)

```ts
import { Duration, Effect, Result } from "effect";

const res = yield* someEffect.pipe(
  Effect.timeoutOrElse({
    duration: Duration.seconds(10),
    orElse: () => Effect.fail(new MyError({ message: "timed out" })),
  }),
  Effect.result,
);

if (Result.isFailure(res)) {
  yield* Effect.logWarning(res.failure.message);
  return;
}
const value = res.success;
```

## 4. Callback Bridging (WebSocket / EventEmitter -> Queue + Deferred)

```ts
import { Cause, Deferred, Effect, Queue, Stream } from "effect";

const queue = yield* Queue.bounded<string, Cause.Done>(128);
const opened = yield* Deferred.make<void, MyError>();

const ws = yield* Effect.acquireRelease(
  Effect.sync(() => {
    const socket = new WebSocket(url);
    socket.addEventListener("open", () => {
      Deferred.doneUnsafe(opened, Effect.void);
    });
    socket.addEventListener("message", (ev) => {
      if (typeof ev.data === "string") {
        Queue.offerUnsafe(queue, ev.data);
      }
    });
    socket.addEventListener("close", () => {
      Deferred.doneUnsafe(opened, Effect.fail(new MyError({ message: "closed" })));
    });
    return socket;
  }),
  (socket) =>
    Effect.sync(() => {
      if (socket.readyState === WebSocket.OPEN) socket.close(1000, "shutdown");
    }),
);

// End stream cleanly on exit
yield* Effect.ensuring(runLoop, Queue.end(queue));
const stream = Stream.fromQueue(queue);
```

## 5. Forking Dynamic Actors Inside a Service

Capture the layer's `Scope` at construction time so methods don't leak `Scope` into their requirements:

```ts
static readonly layer = Layer.effect(
  WorkerManager,
  Effect.gen(function* () {
    const managerScope = yield* Effect.scope;

    const spawnActor = (loop: Effect.Effect<void>) =>
      Effect.forkIn(loop, managerScope);

    // ...
  }),
);
```

## 6. SQLite Layer + In-Memory Testing (`@effect/sql-sqlite-bun`)

```ts
import { SqliteClient } from "@effect/sql-sqlite-bun";
import { Effect, FileSystem, Layer, Path } from "effect";

export const makeSqliteLayer = (filename: string) =>
  Layer.unwrap(
    Effect.gen(function* () {
      if (filename !== ":memory:") {
        const fs = yield* FileSystem.FileSystem;
        const path = yield* Path.Path;
        yield* fs.makeDirectory(path.dirname(filename), { recursive: true });
      }
      return SqliteClient.layer({ filename });
    }),
  );
```

In `bun test`:

```ts
import { BunServices } from "@effect/platform-bun";
import { expect, test } from "bun:test";
import { Effect, Layer } from "effect";

const TestStoreLive = MyStore.layer.pipe(
  Layer.provide(makeSqliteLayer(":memory:")),
  Layer.provide(BunServices.layer),
);

test("persists records", async () => {
  await Effect.runPromise(
    Effect.gen(function* () {
      const store = yield* MyStore;
      // ...
    }).pipe(Effect.provide(TestStoreLive)),
  );
});
```

## 7. Entrypoint Layer Wiring (`src/main.ts`)

```ts
import { BunRuntime, BunServices } from "@effect/platform-bun";
import { Effect, Layer } from "effect";
import { FetchHttpClient } from "effect/http";

const ConfigLive = AppConfig.layer.pipe(Layer.provide(BunServices.layer));
const BaseLive = Layer.mergeAll(ConfigLive, BunServices.layer, FetchHttpClient.layer);

const AppLive = Layer.mergeAll(
  BaseLive,
  MyService.layer.pipe(Layer.provide(BaseLive)),
);

program.pipe(Effect.provide(AppLive), BunRuntime.runMain);
```
