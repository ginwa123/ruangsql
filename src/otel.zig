//! Tracing seam: a no-op unless the package is built with `-Dotel`.
const build_options = @import("build_options");

pub const enabled: bool = build_options.enable_otel;

const impl = if (enabled) @import("otel/enabled.zig") else @import("otel/noop.zig");

pub const SpanKind = enum(c_int) {
    internal = 0,
    server = 1,
    client = 2,
    producer = 3,
    consumer = 4,
};

pub const Span = impl.Span;

pub fn init(service_name: []const u8, endpoint: []const u8) void {
    impl.init(service_name, endpoint);
}

pub fn shutdown() void {
    impl.shutdown();
}

pub fn startSpan(name: []const u8, kind: SpanKind) Span {
    return impl.startSpan(name, @intFromEnum(kind));
}

test "the tracing seam is a no-op by default" {
    if (enabled) return;
    init("ruangsql-test", "http://127.0.0.1:4318/v1/traces");
    var span = startSpan("test", .client);
    span.setAttribute("db.system", "sqlite");
    span.recordError("boom");
    span.end();
    shutdown();
}
