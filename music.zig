const std = @import("std");
const http = @import("http.zig");
const mem = std.mem;
const Str = []const u8;
const hash = std.hash.Fnv1a_64.hash;
const Response = http.Response;

pub const Backend = struct {
    io: std.Io,
    env: *const std.process.Environ.Map,

    pub fn run(self: Backend, arena: mem.Allocator, action: http.Action, value: u32) !Str {
        const volume = action.volumeCommand();
        const script: Str = if (volume) @embedFile("scripts/volume.applescript") else if (action == .artwork) @embedFile("scripts/artwork.js") else @embedFile("scripts/music.js");
        var buf: [16]u8 = undefined;
        const result = try std.process.run(arena, self.io, .{
            .argv = &.{ "/usr/bin/osascript", "-l", if (volume) "AppleScript" else "JavaScript", "-e", script, "--", @tagName(action), try std.fmt.bufPrint(&buf, "{d}", .{value}) },
            .environ_map = self.env,
            .stdout_limit = .limited(if (action == .artwork) 12 * 1024 * 1024 else 256 * 1024),
            .stderr_limit = .limited(64 * 1024),
        });
        if (!result.term.success()) {
            std.log.err("osascript {s}: {s}", .{ @tagName(action), result.stderr });
            return error.ScriptFailed;
        }
        return result.stdout;
    }
};

fn imageType(data: Str) ?Str {
    if (data.len < 12) return null;
    if (mem.startsWith(u8, data, "\xff\xd8\xff")) return "image/jpeg";
    if (mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n")) return "image/png";
    if (mem.startsWith(u8, data, "GIF8")) return "image/gif";
    if (mem.startsWith(u8, data, "RIFF") and mem.eql(u8, data[8..12], "WEBP")) return "image/webp";
    return null;
}

pub const Covers = struct {
    last: ?struct { image: u64, album: u64 } = null,

    // artwork.js writes two metadata lines, then the unmodified image bytes.
    pub fn response(self: *Covers, output: Str, query: ?Str) Response {
        const missing = Response.fail(.not_found, "no artwork\n");
        var parts = mem.splitScalar(u8, output, '\n');
        const id = parts.next() orelse return missing;
        const album = parts.next() orelse return missing;
        if (query) |q| {
            if (!mem.startsWith(u8, q, "id=") or !mem.eql(u8, id, q[3..])) return missing;
        }
        const data = parts.rest();
        const mime = imageType(data) orelse return missing;
        // Now Playing already matched title and artist. Only library covers
        // need the stale-image check when changing albums.
        if (album.len != 0) {
            const image = hash(data);
            const key = hash(album);
            if (self.last) |prev| {
                if (prev.image == image and prev.album != key) return missing;
            }
            self.last = .{ .image = image, .album = key };
        }
        return .{ .body = data, .mime = mime };
    }
};

fn object(raw: Str) ?Str {
    const data = mem.trim(u8, raw, " \r\n\t");
    if (data.len < 2 or data[0] != '{' or data[data.len - 1] != '}' or mem.findAny(u8, data, "\r\n") != null) return null;
    return data;
}

pub fn event(arena: mem.Allocator, raw: Str) !Str {
    return std.fmt.allocPrint(arena, "data: {s}\n\n", .{object(raw) orelse "{\"error\":\"Music unavailable\"}"});
}

pub fn json(arena: mem.Allocator, action: http.Action, raw: Str, server: Str) !Response {
    const data = object(raw);
    const body = data orelse if (action == .info)
        @as(Str, "{\"music\":{\"running\":false,\"error\":\"failed to query Music app\"},\"track\":null}")
    else if (action.volumeCommand()) "{\"error\":\"volume command failed\"}" else "{\"error\":\"Music command failed\",\"track\":null}";
    return .{
        .status = if (data == null) .internal_server_error else .ok,
        .mime = "application/json",
        .body = if (action == .info) try std.fmt.allocPrint(arena, "{{\"server\":{s},{s}\n", .{ server, body[1..] }) else try std.fmt.allocPrint(arena, "{s}\n", .{body}),
    };
}

test "track mismatches and stale library artwork are rejected, matched stream covers are trusted" {
    var covers: Covers = .{};
    const jpeg = "\xff\xd8\xff0123456789\x00\n";
    try std.testing.expectEqual(.not_found, covers.response("1\na\n" ++ jpeg, "id=2").status);
    try std.testing.expectEqualStrings(jpeg, covers.response("1\na\n" ++ jpeg, "id=1").body);
    try std.testing.expectEqual(.ok, covers.response("2\na\n" ++ jpeg, null).status);
    try std.testing.expectEqual(.not_found, covers.response("3\nb\n" ++ jpeg, null).status);
    try std.testing.expectEqual(.ok, covers.response("3\n\n" ++ jpeg, null).status);
    try std.testing.expectEqual(.not_found, covers.response("3\nb\ninvalid", null).status);
    try std.testing.expectEqualStrings("image/webp", covers.response("3\nb\nRIFF0000WEBP", null).mime);
    try std.testing.expectEqualStrings("image/png", imageType("\x89PNG\r\n\x1a\n1234").?);
    try std.testing.expectEqualStrings("image/gif", imageType("GIF89a000000").?);
}

test "SSE frames and command failures" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("data: {}\n\n", try event(a, "{}\n"));
    try std.testing.expectEqualStrings("data: {\"error\":\"Music unavailable\"}\n\n", try event(a, "{}\n\n{}"));
    for ([_]http.Action{ .info, .mute, .play }) |action| {
        const res = try json(a, action, "", "{}");
        try std.testing.expectEqual(.internal_server_error, res.status);
        _ = try std.json.parseFromSliceLeaky(std.json.Value, a, res.body, .{});
    }
}
