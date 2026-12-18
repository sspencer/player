const std = @import("std");
const c = std.c;
const config = @import("config.zig");
const http = @import("http.zig");
const music = @import("music.zig");
const Str = []const u8;
const Allocator = std.mem.Allocator;

fn timestamp(seconds: i64) [20]u8 {
    const epoch = std.time.epoch.EpochSeconds{ .secs = @intCast(seconds) };
    const year = epoch.getEpochDay().calculateYearDay();
    const date = year.calculateMonthDay();
    const time = epoch.getDaySeconds();
    var buf: [20]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{ year.year, date.month.numeric(), date.day_index + 1, time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute() }) catch unreachable;
    return buf;
}

fn millis(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

fn sendAll(fd: c_int, data: Str) !void {
    var rest = data;
    while (rest.len != 0) {
        const count = c.send(fd, rest.ptr, rest.len, 0);
        if (count <= 0) return error.Disconnected;
        rest = rest[@intCast(count)..];
    }
}

const Streams = struct {
    sockets: [16]c_int = undefined,
    count: usize = 0,
    due: i64 = 0,

    fn subscribe(self: *Streams, fd: c_int) void {
        self.sockets[self.count] = fd;
        self.count += 1;
        self.due = 0;
    }

    fn publish(self: *Streams, frame: Str) void {
        var i = self.count;
        while (i > 0) {
            i -= 1;
            const fd = self.sockets[i];
            // Never block all listeners waiting for a slow browser.
            if (c.send(fd, frame.ptr, frame.len, c.MSG.DONTWAIT) != frame.len) {
                _ = c.close(fd);
                self.count -= 1;
                self.sockets[i] = self.sockets[self.count];
            }
        }
    }
};

const Server = struct {
    settings: config.Settings,
    started: i64,
    streams: Streams = .{},
    covers: music.Covers = .{},

    fn info(self: *Server, arena: Allocator, now: i64) !Str {
        var host: [256]u8 = @splat(0);
        const name: Str = if (c.gethostname(&host, host.len - 1) == 0) std.mem.sliceTo(&host, 0) else "unknown";
        return std.json.Stringify.valueAlloc(arena, .{
            .version = @as(Str, config.version),
            .port = self.settings.address.port,
            .bind = self.settings.bind,
            .pid = c.getpid(),
            .hostname = name,
            .uptime_seconds = @max(0, now - self.started),
            .started_at = @as(Str, &timestamp(self.started)),
            .endpoints = http.endpoints,
        }, .{});
    }

    fn respond(self: *Server, arena: Allocator, req: http.Request, backend: anytype, now: i64) !http.Response {
        if (req.action == .events) {
            if (self.streams.count == self.streams.sockets.len) return .fail(.service_unavailable, "stream unavailable\n");
            return .{ .mime = "text/event-stream", .body = ": connected\n\n" };
        }
        const raw = backend.run(arena, req.action, req.value) catch "";
        if (req.action == .artwork) return self.covers.response(raw, req.query);
        if (req.action.changesState()) self.streams.due = 0;
        return music.json(arena, req.action, raw, if (req.action == .info) try self.info(arena, now) else "");
    }

    fn update(self: *Server, backend: music.Backend) !void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const raw = backend.run(a, .events, 0) catch "";
        self.streams.publish(try music.event(a, raw));
        self.streams.due = millis(backend.io) + 2000;
    }
};

const Pending = struct {
    expires: i64,
    peer: [4]u8,
    buf: [8192]u8 = undefined,
    used: usize = 0,

    // Leave partial headers in the poll set so idle connections don't stall SSE.
    fn receive(self: *Pending, fd: c_int, server: *Server, backend: music.Backend) !enum { more, done, stream } {
        const n = c.recv(fd, self.buf[self.used..].ptr, self.buf.len - self.used, 0);
        if (n < 0 or (n == 0 and self.used == 0)) return .done;
        const offset = self.used -| 3;
        self.used += @intCast(n);
        const fresh = self.buf[offset..self.used];
        if (n != 0 and self.used < self.buf.len and std.mem.find(u8, fresh, "\n\r\n") == null and std.mem.find(u8, fresh, "\n\n") == null) return .more;

        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const now = std.Io.Timestamp.now(backend.io, .real).toSeconds();
        var req: http.Request = .{};
        const resp = req.parse(self.buf[0..self.used], server.settings.token) orelse try server.respond(arena.allocator(), req, backend, now);
        const ip = self.peer;
        std.debug.print("{s} {d}.{d}.{d}.{d} {s} {s} {d}\n", .{ timestamp(now), ip[0], ip[1], ip[2], ip[3], req.method, req.path, @backingInt(resp.status) });
        var buf: [512]u8 = undefined;
        try sendAll(fd, try resp.header(&buf));
        try sendAll(fd, resp.body);
        if (std.mem.eql(u8, resp.mime, "text/event-stream")) {
            server.streams.subscribe(fd);
            return .stream;
        }
        return .done;
    }
};

fn configure(fd: c_int) !void {
    const yes: c_int = 1;
    const timeout = c.timeval{ .sec = 5, .usec = 0 };
    if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0 or
        c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &yes, @sizeOf(c_int)) != 0 or
        c.setsockopt(fd, c.SOL.SOCKET, c.SO.SNDTIMEO, &timeout, @sizeOf(c.timeval)) != 0) return error.SocketOptions;
}

fn serve(settings: config.Settings, backend: music.Backend) !void {
    const io = backend.io;
    const listener = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (listener < 0) return error.Socket;
    defer _ = c.close(listener);
    try configure(listener);
    const yes: c_int = 1;
    _ = c.setsockopt(listener, c.SOL.SOCKET, c.SO.REUSEADDR, &yes, @sizeOf(c_int));
    const addr = c.sockaddr.in{ .addr = @bitCast(settings.address.bytes), .port = std.mem.nativeToBig(u16, settings.address.port) };
    if (c.bind(listener, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) != 0) return error.BindFailed;
    if (c.listen(listener, 16) != 0) return error.ListenFailed;
    var server = Server{ .settings = settings, .started = std.Io.Timestamp.now(io, .real).toSeconds() };
    std.debug.print("Listening on {s}:{d} auth={s}\n", .{ settings.bind, settings.address.port, if (settings.token != null) @as(Str, "bearer") else "off" });

    var pending: [16]Pending = undefined;
    var polls: [pending.len + 1]c.pollfd = @splat(.{ .fd = -1, .events = c.POLL.IN, .revents = 0 });
    polls[0].fd = listener;
    const clients = polls[1..];
    while (true) {
        var now = millis(io);
        const streams = &server.streams;
        if (streams.count > 0 and now >= streams.due) {
            try server.update(backend);
            now = millis(io);
        }
        var deadline = if (streams.count > 0) streams.due else std.math.maxInt(i64);
        for (clients, &pending) |p, *slot| {
            if (p.fd >= 0) deadline = @min(deadline, slot.expires);
        }
        const wait: c_int = if (deadline == std.math.maxInt(i64)) -1 else @intCast(@max(0, deadline - now));
        if (c.poll(&polls, polls.len, wait) < 0) {
            if (c.errno(-1) == .INTR) continue;
            return error.PollFailed;
        }
        now = millis(io);
        for (clients, &pending) |*p, *slot| {
            if (p.fd < 0) continue;
            if (p.revents & c.POLL.IN != 0) {
                switch (slot.receive(p.fd, &server, backend) catch .done) {
                    .more => continue,
                    .stream => {
                        p.fd = -1;
                        continue;
                    },
                    .done => {},
                }
            } else if (p.revents == 0 and now < slot.expires) continue;
            _ = c.close(p.fd);
            p.fd = -1;
        }
        if (polls[0].revents & c.POLL.IN == 0) continue;
        var peer: c.sockaddr.in = undefined;
        var len: c.socklen_t = @sizeOf(c.sockaddr.in);
        const fd = c.accept(listener, @ptrCast(&peer), &len);
        if (fd < 0) continue;
        configure(fd) catch {
            _ = c.close(fd);
            continue;
        };
        for (clients, &pending) |*p, *slot| {
            if (p.fd >= 0) continue;
            p.fd = fd;
            slot.* = .{ .expires = millis(io) + 5000, .peer = @bitCast(peer.addr) };
            break;
        } else _ = c.close(fd);
    }
}

pub fn main(init: std.process.Init) !void {
    const settings = config.load(init) catch |err| switch (err) {
        error.Help => return std.Io.File.stdout().writeStreamingAll(init.io, config.usage),
        error.Version => return std.Io.File.stdout().writeStreamingAll(init.io, "player " ++ config.version ++ "\n"),
        else => {
            std.debug.print("error: {s}\n{s}", .{ @errorName(err), config.usage });
            std.process.exit(1);
        },
    };
    try serve(settings, .{ .io = init.io, .env = init.environ_map });
}

test "all API routes dispatch to the expected script action" {
    const Fake = struct {
        action: ?http.Action = null,
        value: u32 = 0,
        fn run(self: *@This(), _: Allocator, action: http.Action, value: u32) !Str {
            self.action = action;
            self.value = value;
            return if (action == .artwork) "1\n\nGIF89a000000" else "{\"track\":null}";
        }
    };
    var server = Server{ .settings = .{ .address = .loopback(8888), .bind = "127.0.0.1", .token = "secret" }, .started = 0 };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (http.endpoints, 0..) |path, i| {
        var fake: Fake = .{};
        var req: http.Request = .{};
        const action: http.Action = @fromBackingInt(@intCast(i));
        const query: Str = switch (action) {
            .seek => "?position=42",
            .@"volume/set" => "?amount=42",
            else => "",
        };
        const head = try std.fmt.allocPrint(a, "POST {s}{s} HTTP/1.1\r\nAuthorization: Bearer secret\r\nSec-Fetch-Site: same-origin\r\n\r\n", .{ path, query });
        try std.testing.expect(req.parse(head, server.settings.token) == null);
        const resp = try server.respond(a, req, &fake, 123);
        try std.testing.expectEqual(.ok, resp.status);
        if (action == .events) {
            try std.testing.expectEqualStrings("text/event-stream", resp.mime);
            try std.testing.expect(fake.action == null);
            continue;
        }
        try std.testing.expectEqual(action, fake.action.?);
        if (query.len != 0) try std.testing.expectEqual(42, fake.value);
        if (action == .info) {
            _ = try std.json.parseFromSliceLeaky(std.json.Value, a, resp.body, .{});
            try std.testing.expect(std.mem.find(u8, resp.body, "1970-01-01T00:00:00Z") != null);
            try std.testing.expect(std.mem.find(u8, resp.body, "secret") == null);
        }
    }
}

test "a fragmented authenticated SSE request receives frames and disconnects cleanly" {
    var pair: [2]c_int = undefined;
    try std.testing.expect(c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair) == 0);
    try configure(pair[1]);
    var server = Server{ .settings = .{ .address = .loopback(8888), .bind = "127.0.0.1", .token = "secret" }, .started = 0 };
    var slot = Pending{ .peer = .{ 127, 0, 0, 1 }, .expires = 0 };
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const backend = music.Backend{ .io = std.testing.io, .env = &env };
    try sendAll(pair[0], "GET /events HTTP/1.1\r\nAuthorization: Bearer secret\r\n\r");
    try std.testing.expectEqual(.more, try slot.receive(pair[1], &server, backend));
    try sendAll(pair[0], "\n");
    try std.testing.expectEqual(.stream, try slot.receive(pair[1], &server, backend));
    const frame = "data: {}\n\n";
    server.streams.publish(frame);
    var buf: [512]u8 = undefined;
    const n = c.recv(pair[0], &buf, buf.len, c.MSG.DONTWAIT);
    try std.testing.expect(n > 0);
    const received = buf[0..@intCast(n)];
    try std.testing.expect(std.mem.find(u8, received, "text/event-stream") != null);
    try std.testing.expect(std.mem.endsWith(u8, received, frame));
    _ = c.close(pair[0]);
    server.streams.publish(frame);
    try std.testing.expectEqual(0, server.streams.count);
}
