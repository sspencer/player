import Darwin
import Foundation

public struct ServerRuntimeInfo: Sendable {
    public let config: ServerConfig
    public let startTime: Date
    public let hostname: String
    public let pid: Int32

    public init(
        config: ServerConfig,
        startTime: Date = Date(),
        hostname: String = ProcessInfo.processInfo.hostName,
        pid: Int32 = getpid()
    ) {
        self.config = config
        self.startTime = startTime
        self.hostname = hostname
        self.pid = pid
    }
}

public enum RouteOutcome: Sendable {
    case response(HTTPResponse, logMethod: String, logPath: String, triggerPush: Bool)
    case subscribeSSE(logMethod: String, logPath: String)
    case closed
}

public enum EmbeddedAssets {
    public static func loadIndexHTML() -> Data {
        guard let url = Bundle.module.url(forResource: "index", withExtension: "html"),
              let data = try? Data(contentsOf: url)
        else {
            fatalError("Missing bundled index.html resource")
        }
        return data
    }
}

public final class PlayerRouter: @unchecked Sendable {
    public let info: ServerRuntimeInfo
    private let backend: MusicBackend
    private let indexHTML: Data
    private let lock = NSLock()
    private var coverTracker = CoverTracker()

    public init(
        info: ServerRuntimeInfo,
        backend: MusicBackend,
        indexHTML: Data = EmbeddedAssets.loadIndexHTML()
    ) {
        self.info = info
        self.backend = backend
        self.indexHTML = indexHTML
    }

    public func route(_ parseResult: RequestParseResult) -> RouteOutcome {
        switch parseResult {
        case .empty:
            return .closed
        case .error(401):
            return .response(.text(401, "Unauthorized", "unauthorized\n"), logMethod: "-", logPath: "-", triggerPush: false)
        case .error(403):
            return .response(.text(403, "Forbidden", "forbidden\n"), logMethod: "-", logPath: "-", triggerPush: false)
        case .error:
            return .response(.text(400, "Bad Request", "bad request\n"), logMethod: "-", logPath: "-", triggerPush: false)
        case .ok(let req):
            return routeValidRequest(req)
        }
    }

    public func buildSSEFrame() -> Data {
        var payload = #"{"error":"Music unavailable"}"#
        if let raw = backend.runAction(.events, amount: 0) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{"), !trimmed.contains("\r"), !trimmed.contains("\n") {
                payload = trimmed
            }
        }
        return Data("data: \(payload)\n\n".utf8)
    }

    private func routeValidRequest(_ req: HTTPRequest) -> RouteOutcome {
        guard req.method == "GET" || req.method == "POST" else {
            return .response(.text(405, "Method Not Allowed", "method not allowed\n"),
                             logMethod: req.method, logPath: req.rawTarget, triggerPush: false)
        }

        if req.path == "/" && req.method == "GET" {
            let resp = HTTPResponse(statusCode: 200, reason: "OK", contentType: "text/html; charset=utf-8", body: indexHTML)
            return .response(resp, logMethod: req.method, logPath: req.path, triggerPush: false)
        }

        guard let action = RouteAction.lookup(path: req.path) else {
            return .response(.text(404, "Not Found", "not found\n"),
                             logMethod: req.method, logPath: req.path, triggerPush: false)
        }

        var amount = 0
        if action == .volumeUp || action == .volumeDown || action == .volumeSet {
            guard let parsed = parseVolumeAmount(query: req.query, absolute: action == .volumeSet) else {
                return .response(.text(400, "Bad Request", "invalid volume amount\n"),
                                 logMethod: req.method, logPath: req.path, triggerPush: false)
            }
            amount = parsed
        }

        if action == .seek {
            guard let seconds = parseSeekPosition(query: req.query) else {
                return .response(.text(400, "Bad Request", "invalid position\n"),
                                 logMethod: req.method, logPath: req.path, triggerPush: false)
            }
            amount = seconds
        }

        if action == .events {
            return .subscribeSSE(logMethod: req.method, logPath: req.path)
        }

        if action == .artwork {
            let resp = handleArtwork(query: req.query)
            return .response(resp, logMethod: req.method, logPath: req.path, triggerPush: false)
        }

        let resp = handleJSONAction(action, amount: amount)
        return .response(resp, logMethod: req.method, logPath: req.path, triggerPush: action.triggersStatePush)
    }

    private func handleArtwork(query: String?) -> HTTPResponse {
        guard let payload = backend.fetchArtwork() else {
            return .text(404, "Not Found", "no artwork\n")
        }

        if let query {
            guard query.hasPrefix("id="), query.dropFirst(3) == payload.trackID else {
                return .text(404, "Not Found", "no artwork\n")
            }
        }

        guard let mime = detectImageMIMEType(payload.data) else {
            return .text(404, "Not Found", "no artwork\n")
        }

        if let albumKey = payload.albumKey {
            let imageHash = fnv1a64(payload.data)
            let albumHash = fnv1a64(albumKey)
            let accepted = lock.withLock {
                coverTracker.accept(image: imageHash, album: albumHash)
            }
            guard accepted else {
                return .text(404, "Not Found", "no artwork\n")
            }
        }

        return HTTPResponse(statusCode: 200, reason: "OK", contentType: mime, body: payload.data)
    }

    private func handleJSONAction(_ action: RouteAction, amount: Int) -> HTTPResponse {
        let prefix = action == .info ? formatInfoPrefix() : "{"
        var statusCode = 200
        var reason = "OK"
        var tail: String
        if action.isVolumeAction {
            tail = "\"error\":\"volume command failed\"}\n"
        } else if action == .info {
            tail = "\"music\":{\"running\":false,\"error\":\"failed to query Music app\"},\"track\":null}\n"
        } else {
            tail = "\"error\":\"Music command failed\",\"track\":null}\n"
        }

        if let raw = backend.runAction(action, amount: amount) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count >= 2 && trimmed.hasPrefix("{") && trimmed.hasSuffix("}") {
                tail = String(trimmed.dropFirst())
            } else {
                statusCode = 500
                reason = "Internal Server Error"
            }
        } else {
            statusCode = 500
            reason = "Internal Server Error"
        }

        var body = prefix + tail
        if !body.hasSuffix("\n") {
            body.append("\n")
        }
        return .json(statusCode, reason, body)
    }

    private func formatInfoPrefix() -> String {
        let now = Date()
        let uptime = max(0, Int64(now.timeIntervalSince(info.startTime)))
        let startedAt = Self.iso8601UTC(info.startTime)
        let endpoints = RouteAction.allCases.map { "\"/\($0.rawValue)\"" }.joined(separator: ",")
        return "{\"server\":{\"version\":\"\(playerVersion)\",\"port\":\(info.config.port)," +
            "\"bind\":\"\(info.config.bindAddress)\",\"pid\":\(info.pid)," +
            "\"hostname\":\"\(jsonEscape(info.hostname))\"," +
            "\"uptime_seconds\":\(uptime),\"started_at\":\"\(startedAt)\"," +
            "\"endpoints\":[\(endpoints)]},"
    }

    public static func iso8601UTC(_ date: Date) -> String {
        var t = time_t(date.timeIntervalSince1970)
        var gmt = tm()
        gmtime_r(&t, &gmt)
        var buf = [CChar](repeating: 0, count: 32)
        strftime(&buf, buf.count, "%Y-%m-%dT%H:%M:%SZ", &gmt)
        return String(decoding: buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

/// Manages active SSE subscriber sockets and shared polling cadence.
public final class SSEHub {
    private static let maxStreams = 16
    private static let sseHeaders = Data(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache, no-store\r\nX-Accel-Buffering: no\r\nConnection: close\r\n\r\n: connected\n\n".utf8
    )

    private var streams: [Int32] = []
    public var nextUpdateMillis: Int64 = 0
    public var count: Int { streams.count }

    public init() {}

    public func subscribe(fd: Int32) -> Int {
        guard streams.count < Self.maxStreams else {
            writeAll(fd: fd, data: HTTPResponse.text(503, "Service Unavailable", "stream unavailable\n").serialized())
            return 503
        }
        let dupFD = dup(fd)
        guard dupFD >= 0,
              fcntl(dupFD, F_SETFD, FD_CLOEXEC) >= 0,
              fcntl(dupFD, F_SETFL, O_NONBLOCK) >= 0
        else {
            if dupFD >= 0 { close(dupFD) }
            writeAll(fd: fd, data: HTTPResponse.text(503, "Service Unavailable", "stream unavailable\n").serialized())
            return 503
        }

        let written = Self.sseHeaders.withUnsafeBytes { ptr in
            Darwin.write(dupFD, ptr.baseAddress, ptr.count)
        }
        guard written == Self.sseHeaders.count else {
            close(dupFD)
            return 503
        }

        streams.append(dupFD)
        nextUpdateMillis = 0
        return 200
    }

    public func broadcast(_ frame: Data) {
        var i = streams.count
        while i > 0 {
            i -= 1
            let fd = streams[i]
            let written = frame.withUnsafeBytes { ptr in
                Darwin.write(fd, ptr.baseAddress, ptr.count)
            }
            if written != frame.count {
                close(fd)
                streams.remove(at: i)
            }
        }
    }

    public func closeAll() {
        for fd in streams {
            close(fd)
        }
        streams.removeAll()
    }
}

public enum ServerError: Error, CustomStringConvertible {
    case syscallFailed(String, Int32)

    public var description: String {
        switch self {
        case .syscallFailed(let name, let err):
            return "\(name): \(String(cString: strerror(err)))"
        }
    }
}

public final class HTTPServer {
    private static let maxPending = 16
    public let router: PlayerRouter
    public let hub = SSEHub()
    private let listenFD: Int32
    public let boundPort: UInt16
    private let logRequests: Bool

    public init(router: PlayerRouter, logRequests: Bool = true) throws {
        self.router = router
        self.logRequests = logRequests

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ServerError.syscallFailed("socket", errno) }

        var opt: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &opt, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = router.info.config.port.bigEndian
        _ = router.info.config.bindAddress.withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }

        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0 else {
            let err = errno
            close(fd)
            throw ServerError.syscallFailed("bind", err)
        }

        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            close(fd)
            throw ServerError.syscallFailed("listen", err)
        }

        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        var actual = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                getsockname(fd, saPtr, &actualLen)
            }
        }
        self.listenFD = fd
        self.boundPort = UInt16(bigEndian: actual.sin_port)
    }

    public func run(shouldStop: () -> Bool) {
        defer {
            hub.closeAll()
            close(listenFD)
        }

        // Browsers may open speculative connections. Wait for their first byte
        // alongside the listener so an idle connection never stalls the stream.
        var pending: [(fd: Int32, expiresAt: Int64)] = []
        defer {
            for item in pending { close(item.fd) }
        }

        while !shouldStop() {
            var now = monotonicMillis()
            if hub.count > 0 && now >= hub.nextUpdateMillis {
                hub.broadcast(router.buildSSEFrame())
                now = monotonicMillis()
                hub.nextUpdateMillis = now + 2000
            }

            var timeout: Int32 = hub.count > 0 ? Int32(max(0, hub.nextUpdateMillis - now)) : -1
            for item in pending {
                let left = Int32(max(0, item.expiresAt - now))
                if timeout < 0 || left < timeout { timeout = left }
            }

            var pollFDs = [pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)]
            pollFDs.append(contentsOf: pending.map { pollfd(fd: $0.fd, events: Int16(POLLIN), revents: 0) })

            let rc = poll(&pollFDs, nfds_t(pollFDs.count), timeout)
            if rc < 0 {
                if errno == EINTR { continue }
                perror("poll")
                break
            }

            now = monotonicMillis()
            var i = pending.count
            while i > 0 {
                i -= 1
                let revents = pollFDs[i + 1].revents
                if revents == 0 && now < pending[i].expiresAt { continue }
                let clientFD = pending[i].fd
                if (revents & Int16(POLLIN)) != 0 {
                    handleClient(fd: clientFD, clientIP: peerIPAddress(fd: clientFD))
                }
                close(clientFD)
                pending.remove(at: i)
            }

            if (pollFDs[0].revents & Int16(POLLIN)) == 0 { continue }
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                perror("accept")
                break
            }
            if pending.count >= Self.maxPending {
                close(clientFD)
                continue
            }
            _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
            pending.append((fd: clientFD, expiresAt: monotonicMillis() + 5000))
        }
    }

    public func handleClient(fd: Int32, clientIP: String) {
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let parsed = readHTTPRequest(fd: fd, token: router.info.config.token)
        let outcome = router.route(parsed)

        switch outcome {
        case .closed:
            return
        case .subscribeSSE(let method, let path):
            let status = hub.subscribe(fd: fd)
            if logRequests { logRequest(clientIP: clientIP, method: method, path: path, status: status) }
        case .response(let response, let method, let path, let triggerPush):
            writeAll(fd: fd, data: response.serialized())
            if triggerPush { hub.nextUpdateMillis = 0 }
            if logRequests { logRequest(clientIP: clientIP, method: method, path: path, status: response.statusCode) }
        }
    }

    private func logRequest(clientIP: String, method: String, path: String, status: Int) {
        let ts = PlayerRouter.iso8601UTC(Date())
        print("\(ts) \(clientIP) \(method) \(path) \(status)")
        fflush(stdout)
    }
}

public func readHTTPRequest(fd: Int32, token: String?) -> RequestParseResult {
    var parser = HTTPRequestParser(token: token)
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = Darwin.read(fd, &buf, buf.count)
        if n < 0 {
            if errno == EINTR { continue }
            return .empty
        }
        let chunk = n > 0 ? Data(buf[0..<n]) : Data()
        if let result = parser.feed(chunk) {
            return result
        }
    }
}

public func writeAll(fd: Int32, data: Data) {
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var sent = 0
        while sent < raw.count {
            let w = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
            if w <= 0 {
                if w < 0 && errno == EINTR { continue }
                break
            }
            sent += w
        }
    }
}

private func peerIPAddress(fd: Int32) -> String {
    var peer = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let rc = withUnsafeMutablePointer(to: &peer) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
            getpeername(fd, saPtr, &len)
        }
    }
    guard rc == 0 else { return "-" }
    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    guard inet_ntop(AF_INET, &peer.sin_addr, &buf, socklen_t(buf.count)) != nil else { return "-" }
    return String(decoding: buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

private func monotonicMillis() -> Int64 {
    var ts = timespec()
    clock_gettime(CLOCK_MONOTONIC, &ts)
    return Int64(ts.tv_sec) * 1000 + Int64(ts.tv_nsec) / 1_000_000
}
