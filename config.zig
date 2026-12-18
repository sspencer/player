const std = @import("std");
const mem = std.mem;
const Str = []const u8;

pub const version = "1.0.0";
pub const usage =
    \\Usage: player [-p PORT | --port PORT | PORT] [-b IP | --bind IP] [-t TOKEN | --token TOKEN]
    \\       player [--version | --help]
    \\Long options also accept --name=value. Use --token=VALUE for a leading dash.
    \\Options override PLAYER_PORT, PLAYER_BIND and PLAYER_TOKEN, then ~/.config/player/config.ini.
    \\Defaults to 0.0.0.0:8888 with authentication off.
    \\
;

pub const Settings = struct {
    address: std.Io.net.Ip4Address,
    bind: Str,
    token: ?Str,
};

pub fn decimal(value: Str) ?u32 {
    for (value) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(u32, value, 10) catch null;
}

// Keep slices into the original sources until the winning values are known.
const Options = struct {
    port: ?Str = null,
    bind: ?Str = null,
    token: ?Str = null,

    fn arguments(self: *Options, args: []const [:0]const u8) !void {
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (mem.eql(u8, arg, "--version")) return error.Version;
            if (mem.eql(u8, arg, "-h") or mem.eql(u8, arg, "--help")) return error.Help;
            inline for (.{ "port", "bind", "token" }) |key| {
                if (mem.startsWith(u8, arg, "--" ++ key ++ "=")) {
                    @field(self, key) = arg[key.len + 3 ..];
                    break;
                }
                if (mem.eql(u8, arg, "--" ++ key) or mem.eql(u8, arg, "-" ++ key[0..1])) {
                    i += 1;
                    if (i == args.len or mem.startsWith(u8, args[i], "-")) return error.MissingValue;
                    @field(self, key) = args[i];
                    break;
                }
            } else {
                if (self.port != null or mem.startsWith(u8, arg, "-")) return error.UnexpectedArgument;
                self.port = arg;
            }
        }
    }

    fn environment(self: *Options, env: *const std.process.Environ.Map) void {
        if (self.port == null) if (env.get("PLAYER_PORT")) |p| {
            if (p.len != 0) self.port = p;
        };
        if (self.token == null) self.token = env.get("PLAYER_TOKEN");
        if (self.bind == null) self.bind = env.get("PLAYER_BIND");
    }

    fn complete(self: Options) bool {
        return self.port != null and self.token != null and self.bind != null;
    }

    fn parseFile(self: *Options, contents: Str) !void {
        var lines = mem.splitScalar(u8, contents, '\n');
        while (lines.next()) |raw| {
            if (self.complete()) break;
            if (mem.findScalar(u8, raw, 0) != null) return error.InvalidConfig;
            const line = mem.trim(u8, raw, " \t\r");
            const end = mem.findAny(u8, line, " \t=:") orelse line.len;
            const rest = mem.trimStart(u8, line[end..], " \t");
            inline for (.{ "port", "bind", "token" }) |key| {
                if (@field(self, key) == null and std.ascii.eqlIgnoreCase(line[0..end], key)) {
                    if (!mem.startsWith(u8, rest, "=")) return error.InvalidConfig;
                    var value = rest[1..];
                    if (mem.findAny(u8, value, "#;")) |pos| {
                        // Never silently truncate a token with an invalid embedded character.
                        if (!mem.eql(u8, key, "token") or pos == 0 or std.ascii.isWhitespace(value[pos - 1])) value = value[0..pos];
                    }
                    @field(self, key) = mem.trim(u8, value, " \t\r");
                }
            }
        }
    }

    fn resolve(self: Options) !Settings {
        const port = decimal(self.port orelse "8888") orelse return error.InvalidPort;
        if (port == 0 or port > 65535) return error.InvalidPort;
        if (self.token) |t| {
            const base = mem.trimEnd(u8, t, "=");
            if (base.len == 0 or t.len > 1024) return error.InvalidToken;
            for (base) |ch| if (!std.ascii.isAlphanumeric(ch) and mem.findScalar(u8, "-._~+/", ch) == null) return error.InvalidToken;
        }
        const bind = self.bind orelse "0.0.0.0";
        const address = std.Io.net.Ip4Address.parse(bind, @intCast(port)) catch return error.InvalidBind;
        return .{ .bind = bind, .address = address, .token = self.token };
    }
};

pub fn load(init: std.process.Init) !Settings {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var opts: Options = .{};
    try opts.arguments(args[1..]);
    const env = init.environ_map;
    opts.environment(env);
    if (!opts.complete()) if (env.get("HOME")) |home| {
        if (home.len != 0) {
            const path = try std.fmt.allocPrint(arena, "{s}/.config/player/config.ini", .{home});
            const data = std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .unlimited) catch |err| switch (err) {
                error.FileNotFound => "",
                else => return err,
            };
            try opts.parseFile(data);
        }
    };
    var settings = try opts.resolve();
    // The child receives the sanitized map. Keep our own copy of its token.
    if (env.contains("PLAYER_TOKEN")) {
        settings.token = try arena.dupe(u8, settings.token.?);
        _ = env.swapRemove("PLAYER_TOKEN");
    }
    return settings;
}

test "options override environment, file and defaults per setting" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PLAYER_TOKEN", "EnvKey");
    try env.put("PLAYER_PORT", "9200");
    var opts: Options = .{};
    try opts.arguments(&.{ "-p", "9300" });
    opts.environment(&env);
    try opts.parseFile("[server]\nToken: bad\nport=abc\nbind = 127.0.0.1 # local");
    const s = try opts.resolve();
    try std.testing.expectEqual(9300, s.address.port);
    try std.testing.expectEqualStrings("EnvKey", s.token.?);
    try std.testing.expectEqualStrings("127.0.0.1", s.bind);
    opts = .{};
    try opts.arguments(&.{ "9500", "--token=-Key==", "--bind", "0.0.0.0" });
    try std.testing.expectEqualStrings("-Key==", (try opts.resolve()).token.?);
    opts = .{};
    try opts.parseFile(" Token = File-Key== ; comment\nport=9123");
    try std.testing.expectEqualStrings("File-Key==", (try opts.resolve()).token.?);
    try std.testing.expectEqual(9123, (try opts.resolve()).address.port);
    try std.testing.expectEqual(8888, (try (Options{}).resolve()).address.port);
}

test "invalid settings fail closed" {
    for ([_]Str{ "", "=", "a=b", "two words", "bad#key", &@as([1025]u8, @splat(97)) }) |t|
        try std.testing.expectError(error.InvalidToken, (Options{ .token = t }).resolve());
    for ([_]Str{ "0", "65536", "-1", "1_2", "+1", "" }) |p|
        try std.testing.expectError(error.InvalidPort, (Options{ .port = p }).resolve());
    try std.testing.expectError(error.InvalidBind, (Options{ .bind = "300.0.0.1" }).resolve());
    var opts: Options = .{};
    try std.testing.expectError(error.InvalidConfig, opts.parseFile("token: bad"));
    try std.testing.expectError(error.MissingValue, opts.arguments(&.{"-t"}));
}
