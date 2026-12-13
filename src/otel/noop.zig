//! The no-op tracing implementation used when `-Dotel` is off.

pub const Span = struct {
    pub fn setAttribute(self: Span, key: []const u8, value: []const u8) void {
        _ = self;
        _ = key;
        _ = value;
    }

    pub fn recordError(self: Span, message: []const u8) void {
        _ = self;
        _ = message;
    }

    pub fn end(self: *Span) void {
        _ = self;
    }
};

pub fn init(service_name: []const u8, endpoint: []const u8) void {
    _ = service_name;
    _ = endpoint;
}

pub fn shutdown() void {}

pub fn startSpan(name: []const u8, kind: c_int) Span {
    _ = name;
    _ = kind;
    return .{};
}
