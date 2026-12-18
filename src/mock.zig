//! In-memory mock database for tests: records every exec/query/queryRow call with its arguments and answers from canned expectations.

const std = @import("std");
const sqlite_mod = @import("sqlite/Sqlite.zig");

/// Same error set as the real backends, so a caller's error handling compiles unchanged against the mock.
pub const Error = sqlite_mod.Error;

/// Which backend method produced a recorded `Call`.
pub const Op = enum { exec, query, queryRow };

/// What a matching expectation answers with; `exec` only honours `err`, every other variant is success.
pub const Reply = union(enum) {
    ok,
    rows: []const []const []const u8,
    row: []const []const u8,
    no_row,
    step_err: Error,
    err: Error,
};

/// A result row that owns its column bytes, exactly like the real backends' `Row`.
pub const Row = struct {
    values: [][]u8,

    pub fn deinit(self: Row, allocator: std.mem.Allocator) void {
        for (self.values) |value| allocator.free(value);
        allocator.free(self.values);
    }
};

/// A result set over rows materialised when the query ran; each `next` hands one row to the caller.
pub const Rows = struct {
    allocator: std.mem.Allocator,
    rows: []Row,
    index: usize = 0,
    pending_err: ?Error = null,
    last_error_msg: ?[]u8 = null,

    pub fn next(self: *Rows) Error!?Row {
        if (self.pending_err) |err| {
            self.pending_err = null;
            if (self.last_error_msg == null) self.last_error_msg = self.allocator.dupe(u8, @errorName(err)) catch null;
            return err;
        }
        if (self.index >= self.rows.len) return null;
        defer self.index += 1;
        return self.rows[self.index];
    }

    /// The message behind the last `next` error, or null; owned by Rows and valid until `deinit`.
    pub fn getLastErrorMessage(self: *Rows) ?[]const u8 {
        return self.last_error_msg;
    }

    pub fn deinit(self: *Rows) void {
        if (self.last_error_msg) |msg| self.allocator.free(msg);
        self.last_error_msg = null;
        for (self.rows[self.index..]) |row| row.deinit(self.allocator);
        self.allocator.free(self.rows);
        self.rows = &.{};
        self.index = 0;
    }
};

/// One recorded call: owned copies of the SQL text and its bound arguments, valid until the MockDb resets.
pub const Call = struct {
    op: Op,
    sql: []u8,
    args: [][]u8,

    pub fn deinit(self: Call, allocator: std.mem.Allocator) void {
        allocator.free(self.sql);
        freeArgs(allocator, self.args);
    }
};

/// One canned answer: SQL text (matched exactly), an optional argument matcher, the reply, and a use budget.
pub const Expectation = struct {
    sql: []u8,
    args: ?[][]u8 = null,
    reply: Reply,
    times: usize = 1,
    seen: usize = 0,

    fn deinit(self: *Expectation, allocator: std.mem.Allocator) void {
        allocator.free(self.sql);
        if (self.args) |args| freeArgs(allocator, args);
    }

    fn matches(self: *const Expectation, sql: []const u8, argv: []const []const u8) bool {
        if (!std.mem.eql(u8, self.sql, sql)) return false;
        const want = self.args orelse return true;
        if (want.len != argv.len) return false;
        for (want, argv) |expected, actual| {
            if (!std.mem.eql(u8, expected, actual)) return false;
        }
        return true;
    }
};

/// A database double shaped like `database.Db`: a data layer written against `anytype` accepts it unchanged.
pub const MockDb = struct {
    allocator: std.mem.Allocator,
    /// Every call in order, with owned copies of its SQL and arguments.
    calls: std.ArrayListUnmanaged(Call) = .empty,
    /// Canned answers, matched first-unused-first.
    expectations: std.ArrayListUnmanaged(Expectation) = .empty,
    /// SQL texts no expectation matched, in arrival order.
    unmatched: std.ArrayListUnmanaged([]u8) = .empty,
    /// When true (the default) an unmatched SQL answers `Error.QueryFailed`; when false it answers an empty result.
    strict: bool = true,

    pub fn init(allocator: std.mem.Allocator) MockDb {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *MockDb) void {
        self.reset();
        self.calls.deinit(self.allocator);
        self.expectations.deinit(self.allocator);
        self.unmatched.deinit(self.allocator);
    }

    /// Drop every recorded call and expectation, keeping the buffers for reuse.
    pub fn reset(self: *MockDb) void {
        for (self.calls.items) |call| call.deinit(self.allocator);
        self.calls.clearRetainingCapacity();
        for (self.expectations.items) |*exp| exp.deinit(self.allocator);
        self.expectations.clearRetainingCapacity();
        for (self.unmatched.items) |sql| self.allocator.free(sql);
        self.unmatched.clearRetainingCapacity();
    }

    /// Queue one answer for `sql`, matched exactly and regardless of arguments.
    pub fn expect(self: *MockDb, sql: []const u8, reply: Reply) !void {
        return self.expectTimes(sql, null, reply, 1);
    }

    /// Queue one answer for `sql` that only matches when the bound arguments are exactly `args`.
    pub fn expectArgs(self: *MockDb, sql: []const u8, args: []const []const u8, reply: Reply) !void {
        return self.expectTimes(sql, args, reply, 1);
    }

    /// Queue one error answer for `sql`.
    pub fn expectError(self: *MockDb, sql: []const u8, err: Error) !void {
        return self.expectTimes(sql, null, .{ .err = err }, 1);
    }

    /// Queue `times` identical answers; each matching call consumes one.
    pub fn expectTimes(self: *MockDb, sql: []const u8, args: ?[]const []const u8, reply: Reply, times: usize) !void {
        const owned_sql = try self.allocator.dupe(u8, sql);
        errdefer self.allocator.free(owned_sql);
        const owned_args = if (args) |a| try dupeArgs(self.allocator, a) else null;
        errdefer {
            if (owned_args) |a| freeArgs(self.allocator, a);
        }
        try self.expectations.append(self.allocator, .{
            .sql = owned_sql,
            .args = owned_args,
            .reply = reply,
            .times = times,
        });
    }

    /// How many calls have been recorded.
    pub fn callCount(self: *const MockDb) usize {
        return self.calls.items.len;
    }

    /// The most recent call, or null; its slices live until the MockDb resets.
    pub fn lastCall(self: *const MockDb) ?Call {
        if (self.calls.items.len == 0) return null;
        return self.calls.items[self.calls.items.len - 1];
    }

    /// True when some recorded call ran exactly `sql`.
    pub fn hasCall(self: *const MockDb, sql: []const u8) bool {
        for (self.calls.items) |call| {
            if (std.mem.eql(u8, call.sql, sql)) return true;
        }
        return false;
    }

    /// How many SQL texts matched no expectation.
    pub fn unmatchedCount(self: *const MockDb) usize {
        return self.unmatched.items.len;
    }

    /// Succeeds when every expectation was consumed its full `times` and nothing ran unmatched.
    pub fn verify(self: *const MockDb) Error!void {
        if (self.unmatched.items.len > 0) return Error.QueryFailed;
        for (self.expectations.items) |exp| {
            if (exp.seen < exp.times) return Error.QueryFailed;
        }
    }

    pub fn exec(self: *MockDb, allocator: std.mem.Allocator, sql: []const u8, argv: []const []const u8) Error!void {
        _ = allocator;
        self.record(.exec, sql, argv) catch return Error.OutOfMemory;
        const exp = self.take(sql, argv) orelse {
            if (!self.strict) return;
            self.noteUnmatched(sql);
            return Error.QueryFailed;
        };
        switch (exp.reply) {
            .err => |err| return err,
            else => return,
        }
    }

    pub fn query(self: *MockDb, allocator: std.mem.Allocator, sql: []const u8, argv: []const []const u8) Error!Rows {
        self.record(.query, sql, argv) catch return Error.OutOfMemory;
        const exp = self.take(sql, argv) orelse {
            if (!self.strict) return .{ .allocator = allocator, .rows = &.{} };
            self.noteUnmatched(sql);
            return Error.QueryFailed;
        };
        switch (exp.reply) {
            .err => |err| return err,
            .step_err => |err| return .{ .allocator = allocator, .rows = &.{}, .pending_err = err },
            .rows => |table| return .{ .allocator = allocator, .rows = try materializeRows(allocator, table) },
            .row => |values| return .{ .allocator = allocator, .rows = try materializeOne(allocator, values) },
            .ok, .no_row => return .{ .allocator = allocator, .rows = &.{} },
        }
    }

    pub fn queryRow(self: *MockDb, allocator: std.mem.Allocator, sql: []const u8, argv: []const []const u8) Error!Row {
        self.record(.queryRow, sql, argv) catch return Error.OutOfMemory;
        const exp = self.take(sql, argv) orelse {
            if (!self.strict) return Error.RowNotFound;
            self.noteUnmatched(sql);
            return Error.QueryFailed;
        };
        switch (exp.reply) {
            .err => |err| return err,
            .step_err => |err| return err,
            .row => |values| return dupeRow(allocator, values),
            .rows => |table| {
                if (table.len == 0) return Error.RowNotFound;
                return dupeRow(allocator, table[0]);
            },
            .ok, .no_row => return Error.RowNotFound,
        }
    }

    /// A transaction handle with the real backends' shape: statements forward to the mock and a closed handle answers `TransactionClosed`.
    pub const Transaction = struct {
        db: *MockDb,
        depth: u32,
        completed: bool = false,

        pub fn exec(self: *Transaction, allocator: std.mem.Allocator, sql: []const u8, argv: []const []const u8) Error!void {
            if (self.completed) return Error.TransactionClosed;
            return self.db.exec(allocator, sql, argv);
        }

        pub fn query(self: *Transaction, allocator: std.mem.Allocator, sql: []const u8, argv: []const []const u8) Error!Rows {
            if (self.completed) return Error.TransactionClosed;
            return self.db.query(allocator, sql, argv);
        }

        pub fn queryRow(self: *Transaction, allocator: std.mem.Allocator, sql: []const u8, argv: []const []const u8) Error!Row {
            if (self.completed) return Error.TransactionClosed;
            return self.db.queryRow(allocator, sql, argv);
        }

        pub fn commit(self: *Transaction) Error!void {
            if (self.completed) return Error.TransactionClosed;
            self.completed = true;
        }

        /// Commit if still open; a no-op on an already finalized handle, like the real backends.
        pub fn commitOrRollback(self: *Transaction) Error!void {
            self.completed = true;
        }

        pub fn rollback(self: *Transaction) Error!void {
            if (self.completed) return Error.TransactionClosed;
            self.completed = true;
        }
    };

    /// Open a mock transaction at depth 1; statements inside it are recorded like any other call.
    pub fn begin(self: *MockDb) Error!Transaction {
        return .{ .db = self, .depth = 1 };
    }

    /// Open a nested mock transaction (a savepoint) at depth 2.
    pub fn savepoint(self: *MockDb) Error!Transaction {
        return .{ .db = self, .depth = 2 };
    }

    fn record(self: *MockDb, op: Op, sql: []const u8, argv: []const []const u8) !void {
        const owned_sql = try self.allocator.dupe(u8, sql);
        errdefer self.allocator.free(owned_sql);
        const owned_args = try dupeArgs(self.allocator, argv);
        errdefer freeArgs(self.allocator, owned_args);
        try self.calls.append(self.allocator, .{ .op = op, .sql = owned_sql, .args = owned_args });
    }

    fn take(self: *MockDb, sql: []const u8, argv: []const []const u8) ?*Expectation {
        for (self.expectations.items) |*exp| {
            if (exp.seen >= exp.times) continue;
            if (!exp.matches(sql, argv)) continue;
            exp.seen += 1;
            return exp;
        }
        return null;
    }

    fn noteUnmatched(self: *MockDb, sql: []const u8) void {
        const copy = self.allocator.dupe(u8, sql) catch return;
        self.unmatched.append(self.allocator, copy) catch self.allocator.free(copy);
    }
};

fn dupeArgs(allocator: std.mem.Allocator, argv: []const []const u8) ![][]u8 {
    const args = try allocator.alloc([]u8, argv.len);
    var built: usize = 0;
    errdefer {
        for (args[0..built]) |arg| allocator.free(arg);
        allocator.free(args);
    }
    for (argv, 0..) |arg, i| {
        args[i] = try allocator.dupe(u8, arg);
        built += 1;
    }
    return args;
}

fn freeArgs(allocator: std.mem.Allocator, args: [][]u8) void {
    for (args) |arg| allocator.free(arg);
    allocator.free(args);
}

fn dupeRow(allocator: std.mem.Allocator, values: []const []const u8) Error!Row {
    const out = allocator.alloc([]u8, values.len) catch return Error.OutOfMemory;
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |value| allocator.free(value);
        allocator.free(out);
    }
    for (values, 0..) |value, i| {
        out[i] = allocator.dupe(u8, value) catch return Error.OutOfMemory;
        built += 1;
    }
    return .{ .values = out };
}

fn materializeRows(allocator: std.mem.Allocator, table: []const []const []const u8) Error![]Row {
    const rows = allocator.alloc(Row, table.len) catch return Error.OutOfMemory;
    var built: usize = 0;
    errdefer {
        for (rows[0..built]) |row| row.deinit(allocator);
        allocator.free(rows);
    }
    for (table, 0..) |values, i| {
        rows[i] = try dupeRow(allocator, values);
        built += 1;
    }
    return rows;
}

fn materializeOne(allocator: std.mem.Allocator, values: []const []const u8) Error![]Row {
    const rows = allocator.alloc(Row, 1) catch return Error.OutOfMemory;
    errdefer allocator.free(rows);
    rows[0] = try dupeRow(allocator, values);
    return rows;
}
