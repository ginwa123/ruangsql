//! Tests for `mock.zig`: recording, canned answers, argument matching and expectation verification.

const std = @import("std");
const testing = std.testing;
const mock = @import("mock.zig");
const MockDb = mock.MockDb;
const Error = mock.Error;

/// A data layer written against `anytype`, the way a consumer's repository would be: the mock must fit it unchanged.
fn firstNameOf(db: anytype, allocator: std.mem.Allocator, id: []const u8) !?[]u8 {
    var row = db.queryRow(allocator, "SELECT name FROM people WHERE id = ?", &.{id}) catch |err| switch (err) {
        Error.RowNotFound => return null,
        else => return err,
    };
    defer row.deinit(allocator);
    if (row.values.len == 0) return null;
    return try allocator.dupe(u8, row.values[0]);
}

test "MockDb records every call with its SQL, arguments and op" {
    var db = MockDb.init(testing.allocator);
    defer db.deinit();

    try db.expect("CREATE TABLE t (x TEXT)", .ok);
    try db.expect("INSERT INTO t VALUES (?)", .ok);

    try db.exec(testing.allocator, "CREATE TABLE t (x TEXT)", &.{});
    try db.exec(testing.allocator, "INSERT INTO t VALUES (?)", &.{"hello"});

    try testing.expectEqual(@as(usize, 2), db.callCount());
    try testing.expectEqual(mock.Op.exec, db.calls.items[0].op);
    try testing.expectEqualStrings("CREATE TABLE t (x TEXT)", db.calls.items[0].sql);
    try testing.expectEqual(@as(usize, 0), db.calls.items[0].args.len);
    try testing.expectEqualStrings("hello", db.calls.items[1].args[0]);
    try testing.expect(db.hasCall("INSERT INTO t VALUES (?)"));
    try testing.expect(!db.hasCall("DELETE FROM t"));
    try testing.expectEqualStrings("INSERT INTO t VALUES (?)", db.lastCall().?.sql);
}

test "MockDb.query serves canned rows in order" {
    var db = MockDb.init(testing.allocator);
    defer db.deinit();

    const table = [_][]const []const u8{
        &.{ "1", "ada" },
        &.{ "2", "bob" },
    };
    try db.expect("SELECT id, name FROM people", .{ .rows = &table });

    var rows = try db.query(testing.allocator, "SELECT id, name FROM people", &.{});
    defer rows.deinit();

    const first = (try rows.next()) orelse return error.ExpectedRow;
    defer first.deinit(testing.allocator);
    try testing.expectEqualStrings("1", first.values[0]);
    try testing.expectEqualStrings("ada", first.values[1]);

    const second = (try rows.next()) orelse return error.ExpectedRow;
    defer second.deinit(testing.allocator);
    try testing.expectEqualStrings("bob", second.values[1]);

    try testing.expect((try rows.next()) == null);
    try testing.expect(rows.getLastErrorMessage() == null);
}

test "MockDb.queryRow returns the canned row and the caller owns its bytes" {
    var db = MockDb.init(testing.allocator);
    defer db.deinit();

    try db.expect("SELECT name FROM people WHERE id = ?", .{ .row = &.{ "ada"} });

    var row = try db.queryRow(testing.allocator, "SELECT name FROM people WHERE id = ?", &.{"1"});
    defer row.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), row.values.len);
    try testing.expectEqualStrings("ada", row.values[0]);
}

test "MockDb.queryRow answers RowNotFound for an empty reply" {
    var db = MockDb.init(testing.allocator);
    defer db.deinit();

    const sql = "SELECT name FROM people WHERE id = ?";
    try db.expectTimes(sql, null, .no_row, 2);
    try testing.expectError(Error.RowNotFound, db.queryRow(testing.allocator, sql, &.{"9"}));
    // The anytype helper maps RowNotFound to null, exactly as it would on a real backend.
    try testing.expect((try firstNameOf(&db, testing.allocator, "9")) == null);
    try db.verify();
}

test "MockDb errors on unmatched SQL and counts it" {
    var db = MockDb.init(testing.allocator);
    defer db.deinit();

    try testing.expectError(Error.QueryFailed, db.query(testing.allocator, "SELECT 1", &.{}));
    try testing.expectError(Error.QueryFailed, db.exec(testing.allocator, "DELETE FROM t", &.{}));
    try testing.expectEqual(@as(usize, 2), db.unmatchedCount());
    try testing.expectError(Error.QueryFailed, db.verify());
}

test "MockDb.expectArgs only answers when the bound arguments match" {
    var db = MockDb.init(testing.allocator);
    defer db.deinit();

    const sql = "UPDATE t SET x = ? WHERE id = ?";
    try db.expectArgs(sql, &.{ "new", "7" }, .ok);

    // A wrong argument list (or count) does not consume the expectation: it stays pending for verify.
    try testing.expectError(Error.QueryFailed, db.exec(testing.allocator, sql, &.{ "new", "8" }));
    try testing.expectError(Error.QueryFailed, db.exec(testing.allocator, sql, &.{"new"}));
    try testing.expectError(Error.QueryFailed, db.verify());

    try db.exec(testing.allocator, sql, &.{ "new", "7" });
    // The two mismatches are still recorded in `unmatched`, so verify keeps failing until a reset.
    try testing.expectEqual(@as(usize, 2), db.unmatchedCount());
    try testing.expectError(Error.QueryFailed, db.verify());
}

test "MockDb.verify reports an unconsumed expectation until the call arrives" {
    var db = MockDb.init(testing.allocator);
    defer db.deinit();

    try db.expect("PRAGMA foreign_keys = ON", .ok);
    try testing.expectError(Error.QueryFailed, db.verify());

    try db.exec(testing.allocator, "PRAGMA foreign_keys = ON", &.{});
    try db.verify();
}

test "MockDb expectation budget is consumed per matching call" {
    var db = MockDb.init(testing.allocator);
    defer db.deinit();

    try db.expectTimes("INSERT INTO log VALUES (?)", null, .ok, 2);
    try db.exec(testing.allocator, "INSERT INTO log VALUES (?)", &.{"a"});
    try testing.expectError(Error.QueryFailed, db.verify());
    try db.exec(testing.allocator, "INSERT INTO log VALUES (?)", &.{"b"});
    try db.verify();

    // A call past the budget is a real extra call, so it fails and stays visible to verify.
    try testing.expectError(Error.QueryFailed, db.exec(testing.allocator, "INSERT INTO log VALUES (?)", &.{"c"}));
    try testing.expectError(Error.QueryFailed, db.verify());
}

test "MockDb.step_err surfaces through Rows.next and getLastErrorMessage" {
    var db = MockDb.init(testing.allocator);
    defer db.deinit();

    try db.expect("SELECT boom FROM t", .{ .step_err = Error.QueryFailed });
    var rows = try db.query(testing.allocator, "SELECT boom FROM t", &.{});
    defer rows.deinit();

    try testing.expectError(Error.QueryFailed, rows.next());
    try testing.expect(rows.getLastErrorMessage() != null);
    try testing.expectEqualStrings("QueryFailed", rows.getLastErrorMessage().?);
}

test "MockDb.expectError makes the call itself fail" {
    var db = MockDb.init(testing.allocator);
    defer db.deinit();

    try db.expectError("INSERT INTO t VALUES (?)", Error.DiskFull);
    try testing.expectError(Error.DiskFull, db.exec(testing.allocator, "INSERT INTO t VALUES (?)", &.{"x"}));
}

test "MockDb non-strict mode answers an empty result instead of an error" {
    var db = MockDb.init(testing.allocator);
    db.strict = false;
    defer db.deinit();

    try db.exec(testing.allocator, "CREATE TABLE t (x TEXT)", &.{});
    var rows = try db.query(testing.allocator, "SELECT x FROM t", &.{});
    defer rows.deinit();
    try testing.expect((try rows.next()) == null);
    try testing.expectError(Error.RowNotFound, db.queryRow(testing.allocator, "SELECT x FROM t", &.{}));
    try db.verify();
}

test "MockDb transaction forwards statements and refuses a closed handle" {
    var db = MockDb.init(testing.allocator);
    defer db.deinit();

    try db.expect("INSERT INTO t VALUES (?)", .ok);
    var tx = try db.begin();
    try testing.expectEqual(@as(u32, 1), tx.depth);
    try tx.exec(testing.allocator, "INSERT INTO t VALUES (?)", &.{"x"});
    try tx.commit();
    try testing.expectError(Error.TransactionClosed, tx.exec(testing.allocator, "INSERT INTO t VALUES (?)", &.{"y"}));
    try tx.commitOrRollback();
    try db.verify();
}

test "MockDb.reset clears calls and expectations but keeps the mock usable" {
    var db = MockDb.init(testing.allocator);
    defer db.deinit();

    try db.expect("SELECT 1", .ok);
    try db.exec(testing.allocator, "SELECT 1", &.{});
    db.reset();
    try testing.expectEqual(@as(usize, 0), db.callCount());
    try testing.expectEqual(@as(usize, 0), db.expectations.items.len);

    try db.expect("SELECT 2", .ok);
    try db.exec(testing.allocator, "SELECT 2", &.{});
    try db.verify();
}

test "a data layer written against anytype runs on MockDb unchanged" {
    var db = MockDb.init(testing.allocator);
    defer db.deinit();

    try db.expectArgs("SELECT name FROM people WHERE id = ?", &.{"1"}, .{ .row = &.{"ada"} });

    const name = (try firstNameOf(&db, testing.allocator, "1")) orelse return error.ExpectedRow;
    defer testing.allocator.free(name);
    try testing.expectEqualStrings("ada", name);
}
