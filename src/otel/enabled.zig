//! The OpenTelemetry C++ implementation, compiled only with `-Dotel`.
const std = @import("std");

extern fn ruangsql_otel_init(service_name: [*:0]const u8, endpoint: [*:0]const u8) c_int;
extern fn ruangsql_otel_shutdown() void;
extern fn ruangsql_otel_start_span(name: [*:0]const u8, kind: c_int) ?*anyopaque;
extern fn ruangsql_otel_set_str(span: ?*anyopaque, key: [*:0]const u8, value: [*:0]const u8) void;
extern fn ruangsql_otel_record_error(span: ?*anyopaque, message: [*:0]const u8) void;
extern fn ruangsql_otel_end_span(span: ?*anyopaque) void;

pub const Span = struct {
    handle: ?*anyopaque = null,

    pub fn setAttribute(self: Span, key: []const u8, value: []const u8) void {
        if (self.handle == null) return;
        var key_buf: [128]u8 = undefined;
        var value_buf: [512]u8 = undefined;
        const k = std.fmt.bufPrintZ(&key_buf, "{s}", .{key}) catch return;
        const v = std.fmt.bufPrintZ(&value_buf, "{s}", .{value}) catch return;
        ruangsql_otel_set_str(self.handle, k.ptr, v.ptr);
    }

    pub fn recordError(self: Span, message: []const u8) void {
        if (self.handle == null) return;
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrintZ(&buf, "{s}", .{message}) catch return;
        ruangsql_otel_record_error(self.handle, msg.ptr);
    }

    pub fn end(self: *Span) void {
        ruangsql_otel_end_span(self.handle);
        self.handle = null;
    }
};

pub fn init(service_name: []const u8, endpoint: []const u8) void {
    var name_buf: [128]u8 = undefined;
    var endpoint_buf: [512]u8 = undefined;
    const name = std.fmt.bufPrintZ(&name_buf, "{s}", .{service_name}) catch return;
    const ep = std.fmt.bufPrintZ(&endpoint_buf, "{s}", .{endpoint}) catch return;
    _ = ruangsql_otel_init(name.ptr, ep.ptr);
}

pub fn shutdown() void {
    ruangsql_otel_shutdown();
}

pub fn startSpan(name: []const u8, kind: c_int) Span {
    var buf: [128]u8 = undefined;
    const n = std.fmt.bufPrintZ(&buf, "{s}", .{name}) catch return .{};
    return .{ .handle = ruangsql_otel_start_span(n.ptr, kind) };
}
