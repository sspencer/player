const std = @import("std");
const mem = std.mem;
const decimal = @import("config.zig").decimal;
const Str = []const u8;

pub const Action = enum {
    info,
    now,
    events,
    artwork,
    play,
    pause,
    @"resume",
    toggle,
    next,
    previous,
    seek,
    shuffle,
    repeat,
    volume,
    @"volume/up",
    @"volume/down",
    @"volume/set",
    mute,

    pub fn volumeCommand(self: Action) bool {
        return self == .mute or mem.startsWith(u8, @tagName(self), "volume");
    }

    pub fn changesState(self: Action) bool {
        return switch (self) {
            .info, .now, .events, .artwork, .volume => false,
            else => true,
        };
    }
};

pub const endpoints = blk: {
    const fields = @typeInfo(Action).@"enum".field_names;
    var paths: [fields.len]Str = undefined;
    for (fields, 0..) |field, i| paths[i] = "/" ++ field;
    break :blk paths;
};

pub const Response = struct {
    status: std.http.Status = .ok,
    mime: Str = "text/plain",
    body: Str,

    pub fn fail(status: std.http.Status, body: Str) Response {
        return .{ .status = status, .body = body };
    }

    pub fn header(self: Response, buf: []u8) !Str {
        if (mem.eql(u8, self.mime, "text/event-stream")) return "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache, no-store\r\nX-Accel-Buffering: no\r\nConnection: close\r\n\r\n";
        return std.fmt.bufPrint(buf, "HTTP/1.1 {d} {s}\r\n{s}Content-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nConnection: close\r\n\r\n", .{
            @backingInt(self.status),                                                           self.status.phrase().?,
            if (self.status == .unauthorized) @as(Str, "WWW-Authenticate: Bearer\r\n") else "", self.mime,
            self.body.len,
        });
    }
};

extern "c" fn timingsafe_bcmp(a: [*]const u8, b: [*]const u8, len: usize) c_int;
fn matches(value: Str, token: Str) bool {
    if (value.len < 7 or !std.ascii.eqlIgnoreCase(value[0..7], "Bearer ")) return false;
    const key = mem.trimStart(u8, value[7..], " ");
    return key.len == token.len and timingsafe_bcmp(key.ptr, token.ptr, key.len) == 0;
}

fn amount(query: Str, absolute: bool) ?u32 {
    var parts = mem.splitScalar(u8, query, '&');
    var result: ?u32 = null;
    while (parts.next()) |part| {
        if (mem.eql(u8, part, "amount")) return null;
        if (!mem.startsWith(u8, part, "amount=")) continue;
        if (result != null or part.len > 10) return null;
        const n = decimal(part[7..]) orelse return null;
        if (n > 100 or (!absolute and n == 0)) return null;
        result = n;
    }
    return result orelse if (absolute) null else 5;
}

pub const Request = struct {
    method: Str = "-",
    path: Str = "-",
    query: ?Str = null,
    action: Action = undefined,
    value: u32 = 0,

    // A complete head ends at the first blank line. Never inspect the body for credentials.
    pub fn parse(self: *Request, head: Str, token: ?Str) ?Response {
        const bad = Response.fail(.bad_request, "bad request\n");
        const denied = Response.fail(.unauthorized, "unauthorized\n");
        var lines = mem.splitScalar(u8, head, '\n');
        var authorized = false;
        var forbidden = false;
        var first: ?Str = null;
        while (lines.next()) |raw| {
            if (lines.index == null) return bad;
            const line = if (mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
            if (mem.findAny(u8, line, "\r\x00") != null) return bad;
            if (first == null) {
                for (line) |ch| if (ch < 32 or ch >= 127) return bad;
                first = line;
                continue;
            }
            if (line.len == 0) break;
            if (line[0] == ' ' or line[0] == '\t') return bad;
            const colon = mem.findScalar(u8, line, ':') orelse return bad;
            const name = line[0..colon];
            if (name.len == 0 or mem.findAny(u8, name, " \t") != null) return bad;
            const val = mem.trim(u8, line[colon + 1 ..], " \t");
            if (token != null and std.ascii.eqlIgnoreCase(name, "Authorization")) {
                if (authorized or !matches(val, token.?)) return denied;
                authorized = true;
            }
            if (std.ascii.eqlIgnoreCase(name, "Sec-Fetch-Site") and !std.ascii.eqlIgnoreCase(val, "same-origin") and !std.ascii.eqlIgnoreCase(val, "none")) forbidden = true;
        } else return bad;
        const line = first orelse return bad;
        if (!mem.startsWith(u8, line, "GET / HTTP/")) {
            if (forbidden) return Response.fail(.forbidden, "forbidden\n");
            if (token != null and !authorized) return denied;
        }
        var words = mem.splitScalar(u8, line, ' ');
        const method = words.next() orelse return bad;
        const target = words.next() orelse return bad;
        const protocol = words.next() orelse return bad;
        if (words.next() != null or target.len > 255 or !mem.startsWith(u8, protocol, "HTTP/1.")) return bad;
        const get = mem.eql(u8, method, "GET");
        self.method = method;
        const end = mem.findScalar(u8, target, '?') orelse target.len;
        self.path = target[0..end];
        if (end < target.len) self.query = target[end + 1 ..];
        if (!get and !mem.eql(u8, method, "POST")) return Response.fail(.method_not_allowed, "method not allowed\n");
        if (get and mem.eql(u8, self.path, "/")) return .{ .mime = "text/html; charset=utf-8", .body = @embedFile("index.html") };
        const missing = Response.fail(.not_found, "not found\n");
        if (!mem.startsWith(u8, self.path, "/")) return missing;
        self.action = std.meta.stringToEnum(Action, self.path[1..]) orelse return missing;
        const query = self.query orelse "";
        switch (self.action) {
            .@"volume/set", .@"volume/up", .@"volume/down" => self.value = amount(query, self.action == .@"volume/set") orelse return Response.fail(.bad_request, "invalid volume amount\n"),
            .seek => {
                const invalid = Response.fail(.bad_request, "invalid position\n");
                if (!mem.startsWith(u8, query, "position=") or query.len > 17) return invalid;
                self.value = decimal(query[9..]) orelse return invalid;
            },
            else => {},
        }
        return null;
    }
};

test "only the static page is public and credentials must occur once in headers" {
    const auth = "Authorization: Bearer Secret\r\n";
    const start = "POST /play HTTP/1.1\r\n";
    for ([_]Str{ "", "Authorization: Bearer secret\r\n", auth ++ auth, "\r\n" ++ auth, "X-" ++ auth, "Authorization: Basic Secret\r\n" }) |extra| {
        var req: Request = .{};
        var buf: [256]u8 = undefined;
        const resp = req.parse(try std.fmt.bufPrint(&buf, start ++ "{s}\r\n", .{extra}), "Secret").?;
        try std.testing.expectEqual(.unauthorized, resp.status);
        try std.testing.expect(mem.find(u8, try resp.header(&buf), "WWW-Authenticate: Bearer") != null);
    }
    var req: Request = .{};
    try std.testing.expect(req.parse(start ++ "authorization:\tbearer Secret \r\n\r\n", "Secret") == null);
    try std.testing.expectEqual(.ok, req.parse("GET / HTTP/1.1\r\n\r\n", "Secret").?.status);
    try std.testing.expectEqual(.unauthorized, req.parse("GET /?a HTTP/1.1\r\n\r\n", "Secret").?.status);
    try std.testing.expectEqual(.bad_request, req.parse(start ++ auth, "Secret").?.status);
}

test "reject cross-site commands, malformed requests and invalid values" {
    for ([_]Str{ "cross-site", "same-site" }) |site| {
        var req: Request = .{};
        var buf: [128]u8 = undefined;
        try std.testing.expectEqual(.forbidden, req.parse(try std.fmt.bufPrint(&buf, "GET /now HTTP/1.1\r\nSec-Fetch-Site: {s}\r\n\r\n", .{site}), null).?.status);
    }
    for ([_]Str{ "/\x1bplay", "/seek", "/seek?position=-1", "/seek?position=123456789", "/volume/set", "/volume/down?amount=0", "/volume/up?amount=101", "/volume/up?amount=1&amount=2", "/volume/set?amount=" }) |target| {
        var req: Request = .{};
        var buf: [128]u8 = undefined;
        try std.testing.expectEqual(.bad_request, req.parse(try std.fmt.bufPrint(&buf, "GET {s} HTTP/1.1\r\n\r\n", .{target}), null).?.status);
    }
    try std.testing.expectEqual(5, amount("", false).?);
    try std.testing.expectEqual(0, amount("amount=0", true).?);
    try std.testing.expectEqual(100, amount("a=b&amount=100", false).?);
}
