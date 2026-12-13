# AGENTS.md — ruangsql

Rules for anyone (human or agent) changing this repository.

## The non-negotiables

1. **macOS works first.** This machine is macOS (Apple silicon). `zig build` and `zig build test`
   must pass **here** before a change is called done. Linux and Windows follow.
2. **The linter is zginlint** (`github.com/ginwa123/zglint`), pinned by URL + hash in
   `build.zig.zon`. `zig build zginlint:check` must report **zero findings** — there is no
   baseline, no pin file, and no suppression comment.
3. **A comment block is at most ONE line.** Write as many comments as you like — there is no
   limit on the number — but each block is a single line. A blank line or a line of code ends a
   block, so a trailing `// note` after code is always fine.
4. **No `.zig` file may exceed 3000 lines.** Split the module instead of growing the file. The
   largest today is `src/postgres/postgres_test.zig` at ~1829 lines.

## Verify before you report

```sh
zig build test                              # sqlite-only (default, no libpq needed)
zig build test -Ddb_used=sqlite,postgres    # also compiles + runs the postgres tests
zig build zginlint:check                    # the lint gate: 0 findings or fix it
zig build lines:check                       # no .zig file over 3000 lines
```

A change that fails any of those is not finished. Do not describe a build as working unless you
ran it on this host and saw it exit 0.

## The rules zginlint enforces

| rule | what it means |
|---|---|
| `zginlint/max-comment-lines` | a comment block is at most **1** line (`--max-comment-lines 1`) |
| `zginlint/no-catch-unreachable` | banned — it panics with no message in Debug/ReleaseSafe and is UB in ReleaseFast. Use `catch @panic("what failed")` or, better, `try` |

`///` doc comments and `//!` container docs are comments like any other: one line, no exemption.

The pinned zginlint predates `zginlint/no-std-log-warn`, so that rule does not run here yet. It
still applies in spirit: **a test build must never write to stderr**, because the Zig test runner
relays any stderr byte from a *passing* test as a failure block. `Sqlite.zig`'s pool-fallback
warning is guarded with `if (builtin.is_test) return;` for exactly that reason.

## Layout

```
src/root.zig            public API root
src/database.zig        the unified `Db` interface and `createTempDb`
src/sqlite/             Sqlite.zig + tests
src/postgres/           Postgres.zig, temp_db.zig, test_helpers.zig + tests
src/test_runner.zig     aggregates the suite
scripts/                fetch-vendor-sqlite3.sh
```

## Backends

`-Ddb_used` picks what is compiled: `"sqlite"` (default, links nothing but sqlite3) or
`"sqlite,postgres"` (also compiles the libpq backend, needs libpq). Both expose the same `Db`
API and the same `Error` set, so a caller can swap them.

Postgres tests need a live server; without one they self-skip via
`test_helpers.getOrStartTestInstance`. A suite that must self-skip asks first:

```zig
if (!database.tempDbAvailable()) return; // always true on sqlite
```

## SQLite on macOS

The system library is used when one is present; otherwise the vendored amalgamation under
`vendor/sqlite3/` (gitignored) is compiled in. On macOS and Windows the vendored copy is what
makes the build work at all:

```sh
scripts/fetch-vendor-sqlite3.sh
```

## Testing

- Tests live beside the code they test, in the same file.
- A test that writes to stderr fails the suite even when it passes. Guard any diagnostic with
  `if (builtin.is_test) return;`.
- `zig build test` must stay green on macOS before anything else is claimed.
