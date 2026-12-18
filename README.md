# ruangsql

> WARNING: This repo is AI slop and experimental, DO NOT USE IN PRODUCTION!!!!!!

Self-contained Zig package exposing the sqlite3 + libpq bindings. Extracted
from `ginwaaitoolbox/src/modules/databases/`.

Consumers add it via `zig fetch` and wire it with `b.dependency`:

```zig
// build.zig.zon
.dependencies = .{
    .ruangsql = .{
        .url = "https://github.com/ginwa123/ruangsql/archive/<sha>.tar.gz",
        .hash = "<zig-package-hash>",
    },
},
```

```zig
// build.zig
const ruangsql_dep = b.dependency("ruangsql", .{
    .target = target,
    .optimize = optimize,
    // Comma-separated backends: "sqlite" (default, no libpq) or
    // "sqlite,postgres" (also compiles the postgres backend, needs libpq).
    .db_used = "sqlite",
});
mod.addImport("databases", ruangsql_dep.module("databases"));
```

```zig
// source
const database = @import("databases").database; // preferred
const sqlite = @import("databases").sqlite;     // legacy, keep while migrating
const postgres = @import("databases").postgres; // only with -Ddb_used=...,postgres
```

## Layout

- `build.zig` / `build.zig.zon` — package entry (`.name = .databases`,
  Zig `0.16.0`). Probes the host for system sqlite3 / libpq / openssl and
  falls back to the vendored amalgamation.
- `src/root.zig` — public API root.
- `src/database.zig` — unified `Db` interface (compile-time backend choice) and
  the universal `createTempDb`.
- `src/sqlite/` — `Sqlite.zig` + tests.
- `src/postgres/` — `Postgres.zig`, `temp_db.zig` (temp-database primitives),
  `test_helpers.zig` + tests.
- `src/test_runner.zig` — aggregates the test suite (`postgres` tests only
  run when `-Ddb_used` includes `postgres`).
- `scripts/fetch-vendor-sqlite3.sh` — downloads the SQLite amalgamation
  into `vendor/sqlite3/` (gitignored). Needed on macOS / Windows and for
  cross-compiles; Linux native builds use system libsqlite3 instead.

## Temp database

One call, whichever backend `-Ddb_used` compiled in:

```zig
var temp = try database.createTempDb(allocator, .{});
defer temp.deinit();

try temp.db.exec(allocator, "CREATE TABLE t (x TEXT)", &.{});
```

`temp.db` is a `database.Db`, so every `exec` / `query` / `queryRow` call below that
line is identical under both backends. What the one call does per backend:

- **sqlite** — opens a private `:memory:` database (`temp.db_name == ":memory:"`).
  Pooling is skipped: an in-memory database belongs to the connection that opened it.
- **postgres** — `CREATE DATABASE ruangsql_pg_test_<tid>_<n>` on the instance in
  `POSTGRES_TEST_CONNINFO` (else the built-in local default), then a `PostgresBackend`
  on that database. `deinit()` drops it again with `DROP DATABASE ... WITH (FORCE)`,
  so a failed test leaves no stray database behind.

`createTempDb` owns the `std.Io` runtime it hands back, which is why `deinit()` takes
no arguments and why a `TempDb` is never stack-initialised by hand. Pass
`TempDbOptions{ .base_conninfo = ..., .config = ... }` to point the postgres half at a
different instance or to size its connection pool.

A suite that must self-skip when no PostgreSQL server is reachable asks first, instead
of failing:

```zig
if (!database.tempDbAvailable()) return; // always true on sqlite
```

## Mock database

For testing a data layer without a real database: `databases.mock.MockDb` has the same
`exec` / `query` / `queryRow` shape (and the same `Error` set) as a real backend, records
every call with its SQL and bound arguments, and answers from canned expectations.

```zig
const mock = @import("databases").mock;

var db = mock.MockDb.init(testing.allocator);
defer db.deinit();

try db.expectArgs("SELECT name FROM people WHERE id = ?", &.{"1"}, .{ .row = &.{"ada"} });

const name = try fetchName(&db, "1"); // your code, written against `anytype` or database.Db
try testing.expectEqualStrings("ada", name);

try db.verify(); // every expectation consumed, nothing ran unmatched
```

- `expect(sql, reply)` answers any call with that exact SQL; `expectArgs` also matches
  the bound arguments, and `expectTimes` gives an expectation a use budget.
- `reply` is one of `.ok`, `.rows` (a table of text cells), `.row`, `.no_row`,
  `.step_err` (the error surfaces from `Rows.next()`) or `.err` (the call itself fails).
- Unmatched SQL answers `Error.QueryFailed` and is counted by `unmatchedCount()`;
  set `db.strict = false` to get an empty result instead.
- `db.calls` lists every call in order (`op`, `sql`, `args`); `lastCall()` and
  `hasCall(sql)` are the quick checks.
- `begin()` / `savepoint()` return a `MockDb.Transaction` with the real
  `commit` / `rollback` / `commitOrRollback` contract.
- `reset()` drops recorded calls and expectations between test cases.

## PostgreSQL backend

Compiled only with `-Ddb_used=sqlite,postgres`. Same API and `Error` set as the SQLite
backend, so `database.Db` stays swappable.

- **Statements are prepared once per connection.** The first call with a given SQL text
  `PQprepare`s it and later calls `PQexecPrepared` it, so PostgreSQL parses and plans it
  once instead of on every call. Anything PostgreSQL refuses to prepare — a
  multi-statement string, a parameter type it cannot infer — falls back to
  `PQexecParams`, and the refusal is remembered per connection.
  `STMT_CACHE_SIZE` statements are cached per connection; `preparedStatements()`
  reports the count.
- **Statements run on a connection pool.** `Config.conns` (default 7) connections are
  pre-warmed at `init`; the pool grows to `Config.max_conns` (default 32, 0 =
  unlimited) and shrinks back to the warm floor after `Config.max_idle_time_ms` idle.
  A statement that finds every connection busy waits `Config.conn_wait_ms` and then
  runs on the primary connection, which `readFallbackCount()` counts.
  `Config.conns = 0` keeps every statement on one connection, like the SQLite backend
  with `read_conns = 0`.
- **Transactions stay on the primary connection**, held for the whole transaction, so a
  `db.exec()` issued while one is open runs on a pooled connection — outside it.

Set both backends' policies in one call:

```zig
try database.openConfigured(&db, io, .{ .postgres_conninfo = url }, .{
    .postgres = .{ .conns = 7, .max_conns = 32 },
});
```

`database.open` and `database.openWithConfig` are unchanged; the SQLite policy the
latter takes is still ignored on a postgres build.

## Testing

```sh
zig build test                                  # sqlite-only (default, no libpq needed)
zig build test -Ddb_used=sqlite,postgres        # also compiles + runs postgres tests
zig build test -Dforce-vendor=true              # force the vendored amalgamation path
```

Postgres tests need a live server; without one they self-skip (pass with
no assertions) via `test_helpers.getOrStartTestInstance`. CI provides a
postgres service on Ubuntu for real coverage.

## Lint

Every `.zig` file in the package is checked by **zginlint**
([github.com/ginwa123/zglint](https://github.com/ginwa123/zglint)), a
std-only linter pinned by URL + hash in `build.zig.zon`:

```sh
zig build zginlint        # install the CLI into zig-out/bin/zginlint
zig build zginlint:check  # the gate: src + bench + build.zig, zero findings
```

Two rules run, both at zero tolerance — there is no baseline, no per-file
ceiling and no suppression comment:

- `zginlint/max-comment-lines` — a **comment block** (a run of consecutive
  comment-only lines) may be at most **2 lines**. `///` doc comments and
  `//!` container docs count like any other comment; a blank line or a line
  carrying code ends the block, and a trailing comment after code is never
  counted.
- `zginlint/no-catch-unreachable` — the banned `catch` + `unreachable`
  pair, which panics without a message in Debug/ReleaseSafe and is
  undefined behaviour in ReleaseFast. Use `catch @panic("...")` instead.
  The scan is over raw bytes, so even a prose mention of the pair inside
  a scanned path counts as a finding.

CI runs the same gate as the `zginlint` job, so a comment block over the
ceiling fails the build instead of drifting back in.

## OpenTelemetry (optional)

`-Dotel=true` compiles the OpenTelemetry C++ shim and reports spans for
`exec`, `query` and `queryRow`. Without the flag nothing is compiled and the
whole seam is a no-op.

Consumers call the seam, they never write a C++ binding themselves:

```zig
const databases = @import("databases");
databases.otel.init("my-service", "http://tempo.monitoring.svc:4318/v1/traces");
defer databases.otel.shutdown();
```

The opentelemetry-cpp headers and libraries are supplied by the consumer:

```sh
zig build -Dotel=true \
  -Dotel-include=$OTEL/include -Dotel-lib=$OTEL/lib \
  -Dotel-libs=opentelemetry_exporter_otlp_http,opentelemetry_exporter_otlp_http_client,opentelemetry_otlp_recordable,opentelemetry_proto,opentelemetry_http_client_curl,curl
```

The shim exports OTLP/HTTP when the opentelemetry-cpp build ships the OTLP HTTP
exporter; with a core-only build, spans are created but not exported.
