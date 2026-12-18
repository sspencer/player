import Darwin
import Foundation
import PlayerCore
import Testing

private final class FakeMusicBackend: MusicBackend, @unchecked Sendable {
    private let lock = NSLock()
    var nextJSON: String?
    var lastAction: RouteAction?
    var lastAmount: Int = 0
    var nextArtwork: ArtworkPayload?

    func runAction(_ action: RouteAction, amount: Int) -> String? {
        lock.withLock {
            lastAction = action
            lastAmount = amount
            return nextJSON
        }
    }

    func fetchArtwork() -> ArtworkPayload? {
        lock.withLock { nextArtwork }
    }

    func reset() {
        lock.withLock {
            lastAction = nil
            lastAmount = 0
        }
    }
}

private func sendRequest(
    _ rawRequest: String,
    token: String? = nil,
    backend: FakeMusicBackend = FakeMusicBackend(),
    router existingRouter: PlayerRouter? = nil
) -> String {
    let router = existingRouter ?? PlayerRouter(
        info: ServerRuntimeInfo(
            config: ServerConfig(port: 8888, bindAddress: "0.0.0.0", token: token),
            startTime: Date(timeIntervalSince1970: 1_700_000_000),
            hostname: "test-mac",
            pid: 4242
        ),
        backend: backend
    )
    let parsed = parseHTTPRequest(Data(rawRequest.utf8), token: router.info.config.token)
    switch router.route(parsed) {
    case .response(let resp, _, _, _):
        return String(decoding: resp.serialized(), as: UTF8.self)
    case .subscribeSSE:
        return "SSE"
    case .closed:
        return ""
    }
}

@Suite("Configuration & CLI")
struct ConfigTests {
    @Test("Port parsing")
    func portParsing() {
        #expect(parsePort("8080") == 8080)
        #expect(parsePort("1") == 1)
        #expect(parsePort("65535") == 65535)
        #expect(parsePort("0") == nil)
        #expect(parsePort("65536") == nil)
        #expect(parsePort("-1") == nil)
        #expect(parsePort("80a") == nil)
        #expect(parsePort("") == nil)
        #expect(parsePort(" 80") == nil)
        #expect(parsePort("+80") == nil)
    }

    @Test("Token validation")
    func tokenValidation() {
        #expect(!isValidToken(""))
        #expect(!isValidToken("two words"))
        #expect(!isValidToken("token\n"))
        #expect(!isValidToken("a=b"))
        #expect(isValidToken("a-Z._~+/9=="))
        #expect(isValidToken(String(repeating: "a", count: maxTokenBytes)))
        #expect(!isValidToken(String(repeating: "a", count: maxTokenBytes + 1)))
    }

    @Test("Precedence across CLI, env, and config file")
    func settingsPrecedence() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("player_swift_test_\(UUID().uuidString).ini")
        defer { try? FileManager.default.removeItem(at: tmp) }

        try """
        # comment
        [server]
          port = 9123 ; inline
          Token = File-Key== # inline
        bind = 127.0.0.1
        """.write(to: tmp, atomically: true, encoding: .utf8)

        let emptyEnv: [String: String] = [:]

        // Defaults without config file
        #expect(try resolveSettings(arguments: ["player"], environment: emptyEnv, configPath: nil) ==
                .resolved(ServerConfig(port: defaultPort, bindAddress: "0.0.0.0", token: nil)))

        // Config file values
        #expect(try resolveSettings(arguments: ["player"], environment: emptyEnv, configPath: tmp.path) ==
                .resolved(ServerConfig(port: 9123, bindAddress: "127.0.0.1", token: "File-Key==")))

        // Env overrides config file
        #expect(try resolveSettings(
            arguments: ["player"],
            environment: ["PLAYER_BIND": "192.0.2.7"],
            configPath: tmp.path
        ) == .resolved(ServerConfig(port: 9123, bindAddress: "192.0.2.7", token: "File-Key==")))

        // CLI overrides env
        #expect(try resolveSettings(
            arguments: ["player", "--bind=127.0.0.1"],
            environment: ["PLAYER_BIND": "192.0.2.7"],
            configPath: tmp.path
        ) == .resolved(ServerConfig(port: 9123, bindAddress: "127.0.0.1", token: "File-Key==")))

        // Invalid bind address
        #expect(throws: ConfigError.self) {
            try resolveSettings(arguments: ["player", "-b", "300.0.0.1"], environment: emptyEnv, configPath: tmp.path)
        }

        // Positional port keeps file token
        #expect(try resolveSettings(arguments: ["player", "9500"], environment: emptyEnv, configPath: tmp.path) ==
                .resolved(ServerConfig(port: 9500, bindAddress: "127.0.0.1", token: "File-Key==")))

        // Env token + env port
        let envBoth = ["PLAYER_TOKEN": "EnvKey", "PLAYER_PORT": "9200"]
        #expect(try resolveSettings(arguments: ["player"], environment: envBoth, configPath: tmp.path) ==
                .resolved(ServerConfig(port: 9200, bindAddress: "127.0.0.1", token: "EnvKey")))

        // Short, long, and equals CLI flags
        #expect(try resolveSettings(arguments: ["player", "-t", "ShortKey", "-p", "9300"], environment: envBoth, configPath: tmp.path) ==
                .resolved(ServerConfig(port: 9300, bindAddress: "127.0.0.1", token: "ShortKey")))
        #expect(try resolveSettings(arguments: ["player", "--token", "LongKey"], environment: envBoth, configPath: tmp.path) ==
                .resolved(ServerConfig(port: 9200, bindAddress: "127.0.0.1", token: "LongKey")))
        #expect(try resolveSettings(arguments: ["player", "--port=9400", "--token=-CliKey=="], environment: envBoth, configPath: tmp.path) ==
                .resolved(ServerConfig(port: 9400, bindAddress: "127.0.0.1", token: "-CliKey==")))

        // Missing or empty tokens rejected unless overridden by CLI
        #expect(throws: ConfigError.self) {
            try resolveSettings(arguments: ["player", "-t"], environment: emptyEnv, configPath: tmp.path)
        }
        #expect(throws: ConfigError.self) {
            try resolveSettings(arguments: ["player", "--token="], environment: emptyEnv, configPath: tmp.path)
        }
        #expect(throws: ConfigError.self) {
            try resolveSettings(arguments: ["player"], environment: ["PLAYER_TOKEN": ""], configPath: tmp.path)
        }
        #expect(try resolveSettings(arguments: ["player", "--token", "LongKey"], environment: ["PLAYER_TOKEN": ""], configPath: tmp.path) ==
                .resolved(ServerConfig(port: 9123, bindAddress: "127.0.0.1", token: "LongKey")))

        // Max length token in config file
        let maxToken = String(repeating: "0", count: maxTokenBytes - 1) + "1"
        try "token = \(maxToken)\nport = 9000\n".write(to: tmp, atomically: true, encoding: .utf8)
        #expect(try resolveSettings(arguments: ["player"], environment: emptyEnv, configPath: tmp.path) ==
                .resolved(ServerConfig(port: 9000, bindAddress: "0.0.0.0", token: maxToken)))

        // Malformed token lines in config file fail unless CLI overrides token
        let oversized = "= " + String(repeating: "0", count: maxTokenBytes) + "1"
        for bad in ["", "=", ": bad", "= two words", "= abc#def", oversized] {
            try "token \(bad)\nport = 9000\n".write(to: tmp, atomically: true, encoding: .utf8)
            #expect(throws: ConfigError.self) {
                try resolveSettings(arguments: ["player"], environment: emptyEnv, configPath: tmp.path)
            }
            #expect(try resolveSettings(arguments: ["player", "--token", "LongKey"], environment: emptyEnv, configPath: tmp.path) ==
                    .resolved(ServerConfig(port: 9000, bindAddress: "0.0.0.0", token: "LongKey")))
        }

        // Missing config file falls back cleanly to defaults
        try FileManager.default.removeItem(at: tmp)
        #expect(try resolveSettings(arguments: ["player"], environment: emptyEnv, configPath: tmp.path) ==
                .resolved(ServerConfig(port: defaultPort, bindAddress: "0.0.0.0", token: nil)))
    }
}

@Suite("Auth, CSRF & HTTP Parsing")
struct AuthAndHTTPTests {
    @Test("Bearer auth and CSRF checks")
    func authAndCSRF() {
        let backend = FakeMusicBackend()
        let denied = [
            "GET /play HTTP/1.1\r\n\r\n",
            "POST /next HTTP/1.1\r\nAuthorization: Bearer secret\r\n\r\n",
            "GET /info HTTP/1.1\r\nAuthorization: Basic Secret\r\n\r\n",
            "POST /volume/up?token=Secret HTTP/1.1\r\n\r\n",
            "GET /volume/down HTTP/1.1\r\nAuthorization: Bearer Secret2\r\n\r\n",
            "GET /play HTTP/1.1\r\nX-Authorization: Bearer Secret\r\n\r\n",
            "GET /play HTTP/1.1\r\nAuthorization: Bearer Secret\r\nAuthorization: Bearer Secret\r\n\r\n",
            "POST /play HTTP/1.1\r\n\r\nAuthorization: Bearer Secret\r\n",
        ]
        for req in denied {
            backend.reset()
            let resp = sendRequest(req, token: "Secret", backend: backend)
            #expect(resp.contains("401 Unauthorized"))
            #expect(resp.contains("WWW-Authenticate: Bearer\r\n"))
            #expect(!resp.contains("Secret"))
            #expect(backend.lastAction == nil)
        }

        // Missing trailing blank line -> 400
        backend.reset()
        let incomplete = sendRequest("GET /play HTTP/1.1\r\nAuthorization: Bearer Secret\r\n", token: "Secret", backend: backend)
        #expect(incomplete.contains("400 Bad Request"))
        #expect(backend.lastAction == nil)

        // Case-insensitive header name and bearer scheme, trailing space
        backend.nextJSON = "{\"state\":\"playing\",\"position\":0,\"track\":null}\n"
        let okPlay = sendRequest(
            "POST /play HTTP/1.1\r\nHost: localhost\r\nauthorization:\tbearer Secret \r\n\r\n",
            token: "Secret",
            backend: backend
        )
        #expect(okPlay.contains("200 OK"))
        #expect(backend.lastAction == .play)

        // /info never leaks token
        backend.nextJSON = "{\"music\":{\"running\":false},\"track\":null}"
        let okInfo = sendRequest("GET /info HTTP/1.1\r\nAuthorization: Bearer Secret\r\n\r\n", token: "Secret", backend: backend)
        #expect(okInfo.contains("200 OK"))
        #expect(backend.lastAction == .info)
        #expect(!okInfo.contains("Secret"))

        // Cross-site CSRF & control chars & overlong path
        backend.reset()
        #expect(sendRequest("POST /play HTTP/1.1\r\nSec-Fetch-Site: cross-site\r\n\r\n", backend: backend).contains("403 Forbidden"))
        #expect(backend.lastAction == nil)
        #expect(sendRequest("GET /volume/set?amount=100 HTTP/1.1\r\nSec-Fetch-Site: same-site\r\n\r\n", backend: backend).contains("403 Forbidden"))
        #expect(backend.lastAction == nil)
        #expect(sendRequest("GET /\u{1B}[31mplay HTTP/1.1\r\n\r\n", backend: backend).contains("400 Bad Request"))
        #expect(backend.lastAction == nil)
        let longReq = "GET /" + String(repeating: "0", count: 260) + " HTTP/1.1\r\n\r\n"
        #expect(sendRequest(longReq, backend: backend).contains("400 Bad Request"))
        #expect(backend.lastAction == nil)

        // Allowed Sec-Fetch-Site values
        backend.nextJSON = "{\"state\":\"playing\",\"position\":0,\"track\":null}\n"
        #expect(sendRequest("POST /play HTTP/1.1\r\nSec-Fetch-Site: same-origin\r\n\r\n", backend: backend).contains("200 OK"))
        #expect(sendRequest("GET /now HTTP/1.1\r\nSec-Fetch-Site: none\r\n\r\n", backend: backend).contains("200 OK"))

        // Public shell remains reachable on cross-site GET /
        let shell = sendRequest("GET / HTTP/1.1\r\nSec-Fetch-Site: cross-site\r\n\r\n", token: "Secret", backend: backend)
        #expect(shell.contains("200 OK"))
        #expect(shell.contains("text/html"))
        #expect(shell.contains("<!doctype html>"))
        #expect(shell.contains("</html>"))
        #expect(!shell.contains("Secret"))
    }
}

@Suite("Artwork & Cover Deduplication")
struct ArtworkTests {
    @Test("Image MIME type sniffing")
    func imageTypes() {
        #expect(detectImageMIMEType(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4])) == "image/png")
        #expect(detectImageMIMEType(Data([0xFF, 0xD8, 0xFF, 0xE0, 0, 0, 0, 0, 0, 0, 0, 0])) == "image/jpeg")
        #expect(detectImageMIMEType(Data("GIF89a123456".utf8)) == "image/gif")
        #expect(detectImageMIMEType(Data("RIFF1234WEBP".utf8)) == "image/webp")
        #expect(detectImageMIMEType(Data("<html></html>".utf8)) == nil)
        #expect(detectImageMIMEType(Data([0xFF, 0xD8, 0xFF])) == nil)
    }

    @Test("Stale cover rejection state machine")
    func staleCoverTracker() {
        var tracker = CoverTracker()
        func check(_ image: UInt64, _ album: UInt64) -> Bool {
            tracker.accept(image: image, album: album)
        }
        #expect(check(100, 1))
        #expect(check(100, 1))   // Another track on the same album
        #expect(!check(100, 2))  // Previous album's bytes
        #expect(!check(100, 2))  // Still stale on retry
        #expect(check(200, 2))   // Late artwork arrives
        #expect(check(200, 2))
        #expect(!check(200, 3))  // Skipped album saw only stale bytes
        #expect(check(300, 4))   // Next album's fresh cover accepted immediately
    }

    @Test("Trusted Now Playing covers skip stale-cover rejection")
    func trustedArtworkSkipsDedup() {
        let backend = FakeMusicBackend()
        let router = PlayerRouter(
            info: ServerRuntimeInfo(config: ServerConfig()),
            backend: backend
        )
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4, 5, 6, 7, 8])

        // Standard album then deluxe album sharing identical cover bytes, both trusted (albumKey == nil)
        backend.nextArtwork = ArtworkPayload(trackID: "T1", albumKey: nil, data: jpeg)
        #expect(sendRequest("GET /artwork?id=T1 HTTP/1.1\r\n\r\n", router: router).contains("200 OK"))

        backend.nextArtwork = ArtworkPayload(trackID: "T2", albumKey: nil, data: jpeg)
        #expect(sendRequest("GET /artwork?id=T2 HTTP/1.1\r\n\r\n", router: router).contains("200 OK"))

        // Mismatched id returns 404
        #expect(sendRequest("GET /artwork?id=WRONG HTTP/1.1\r\n\r\n", router: router).contains("404 Not Found"))
    }
}

@Suite("Routing, Volume, Seek & SSE")
struct RoutingAndSSETests {
    @Test("Playback, info, seek, and volume endpoints")
    func endpoints() {
        let backend = FakeMusicBackend()

        let actions: [(RouteAction, String)] = [
            (.now, "{\"state\":\"paused\",\"position\":12.5,\"track\":{\"name\":\"Song\"}}\n"),
            (.now, "{\"state\":\"stopped\",\"position\":null,\"track\":null}\n"),
            (.previous, "{\"state\":\"playing\",\"position\":0,\"track\":{\"name\":\"Earlier\"}}\n"),
            (.pause, "{\"state\":\"paused\",\"position\":19,\"track\":{\"name\":\"Song\"}}\n"),
            (.resume, "{\"state\":\"playing\",\"position\":19,\"track\":{\"name\":\"Song\"}}\n"),
            (.toggle, "{\"state\":\"paused\",\"position\":12,\"track\":{\"name\":\"Song\"}}\n"),
            (.shuffle, "{\"shuffle\":true}\n"),
            (.repeatMode, "{\"repeat\":\"one\"}\n"),
            (.volume, "{\"volume\":42,\"muted\":false}\n"),
            (.mute, "{\"volume\":42,\"muted\":true}\n"),
            (.play, "{\"state\":\"playing\",\"position\":5,\"track\":{\"name\":\"Song\"}}\n"),
        ]

        for (action, json) in actions {
            backend.nextJSON = json
            backend.reset()
            let denied = sendRequest("POST /\(action.rawValue) HTTP/1.1\r\n\r\n", token: "Secret", backend: backend)
            #expect(denied.contains("401 Unauthorized"))
            #expect(backend.lastAction == nil)

            let ok = sendRequest("POST /\(action.rawValue) HTTP/1.1\r\n\r\n", backend: backend)
            #expect(ok.contains("200 OK"))
            #expect(ok.contains("Content-Type: application/json"))
            #expect(backend.lastAction == action)
            #expect(ok.hasSuffix("\r\n\r\n\(json)"))
        }

        // /next with query, GET, and error
        backend.nextJSON = "{\"state\":\"playing\",\"position\":0,\"track\":{\"name\":\"Next Song\"}}\n"
        let nextResp = sendRequest("POST /next?foo=1 HTTP/1.1\r\n\r\n", backend: backend)
        #expect(nextResp.contains("200 OK") && backend.lastAction == .next)

        backend.nextJSON = nil
        let errNext = sendRequest("POST /next HTTP/1.1\r\n\r\n", backend: backend)
        #expect(errNext.contains("500 Internal Server Error") && errNext.contains("\"track\":null") && !errNext.contains("\"server\""))

        // 404 & 405
        #expect(sendRequest("GET /nope HTTP/1.1\r\n\r\n", backend: backend).contains("404 Not Found"))
        #expect(sendRequest("DELETE /play HTTP/1.1\r\n\r\n", backend: backend).contains("405 Method Not Allowed"))

        // /info running, stopped, and failure
        backend.nextJSON = "{\"music\":{\"running\":true,\"playerState\":\"playing\"},\"track\":{\"name\":\"Song\"}}\n"
        let infoOK = sendRequest("GET /info HTTP/1.1\r\n\r\n", backend: backend)
        #expect(infoOK.contains("200 OK"))
        #expect(infoOK.contains("\"hostname\":\"test-mac\""))
        #expect(infoOK.contains("\"version\":\"\(playerVersion)\""))
        #expect(infoOK.contains("\"playerState\":\"playing\""))
        for action in RouteAction.allCases {
            #expect(infoOK.contains("\"/\(action.rawValue)\""))
        }

        backend.nextJSON = nil
        let infoErr = sendRequest("GET /info HTTP/1.1\r\n\r\n", backend: backend)
        #expect(infoErr.contains("500 Internal Server Error"))
        #expect(infoErr.contains("\"error\":\"failed to query Music app\""))

        // Seek
        backend.nextJSON = "{\"state\":\"playing\",\"position\":42,\"track\":null}\n"
        let seekOK = sendRequest("POST /seek?position=42 HTTP/1.1\r\n\r\n", backend: backend)
        #expect(seekOK.contains("200 OK") && backend.lastAction == .seek && backend.lastAmount == 42)
        #expect(sendRequest("POST /seek?position=-1 HTTP/1.1\r\n\r\n", backend: backend).contains("400 Bad Request"))
        #expect(sendRequest("POST /seek HTTP/1.1\r\n\r\n", backend: backend).contains("400 Bad Request"))

        // Volume parsing & endpoints
        #expect(parseVolumeAmount(query: nil, absolute: false) == defaultVolumeStep)
        #expect(parseVolumeAmount(query: "", absolute: false) == defaultVolumeStep)
        #expect(parseVolumeAmount(query: "foo=1", absolute: false) == defaultVolumeStep)
        #expect(parseVolumeAmount(query: "amount=1", absolute: false) == 1)
        #expect(parseVolumeAmount(query: "amount=100", absolute: false) == 100)
        #expect(parseVolumeAmount(query: "foo=1&amount=25&bar=2", absolute: false) == 25)
        #expect(parseVolumeAmount(query: "amount=", absolute: false) == nil)
        #expect(parseVolumeAmount(query: "amount=0", absolute: false) == nil)
        #expect(parseVolumeAmount(query: "amount=101", absolute: false) == nil)
        #expect(parseVolumeAmount(query: "amount=-5", absolute: false) == nil)
        #expect(parseVolumeAmount(query: "amount=abc", absolute: false) == nil)

        for bad in ["", "?amount", "?amount=", "?amount=101", "?amount=-1", "?amount=1.2", "?amount=0&amount=50"] {
            backend.reset()
            let r = sendRequest("POST /volume/set\(bad) HTTP/1.1\r\n\r\n", backend: backend)
            #expect(r.contains("400 Bad Request") && backend.lastAction == nil)
        }

        for level in [0, 50, 100] {
            backend.nextJSON = "{\"volume\":\(level),\"muted\":false}\n"
            let r = sendRequest("POST /volume/set?amount=\(level) HTTP/1.1\r\n\r\n", backend: backend)
            #expect(r.contains("200 OK") && backend.lastAction == .volumeSet && backend.lastAmount == level)
        }

        backend.nextJSON = "{\"volume\":75,\"muted\":false}\n"
        #expect(sendRequest("GET /volume/up HTTP/1.1\r\n\r\n", backend: backend).contains("200 OK"))
        #expect(backend.lastAmount == defaultVolumeStep)
        #expect(sendRequest("GET /volume/up?amount=25 HTTP/1.1\r\n\r\n", backend: backend).contains("200 OK"))
        #expect(backend.lastAmount == 25)
        #expect(sendRequest("GET /volume/up?amount=0 HTTP/1.1\r\n\r\n", backend: backend).contains("400 Bad Request"))
        #expect(sendRequest("GET /volume/down?amount=101 HTTP/1.1\r\n\r\n", backend: backend).contains("400 Bad Request"))
    }

    @Test("SSE subscription and broadcast over socketpair")
    func sseStream() throws {
        let backend = FakeMusicBackend()
        let router = PlayerRouter(
            info: ServerRuntimeInfo(config: ServerConfig(port: 0, bindAddress: "127.0.0.1", token: "Secret")),
            backend: backend
        )
        let server = try HTTPServer(router: router, logRequests: false)
        defer { server.hub.closeAll() }

        var sv: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv) == 0)
        defer { close(sv[0]) }

        let req = "GET /events HTTP/1.1\r\nAuthorization: Bearer Secret\r\n\r\n"
        writeAll(fd: sv[0], data: Data(req.utf8))
        server.handleClient(fd: sv[1], clientIP: "127.0.0.1")
        close(sv[1])

        #expect(server.hub.count == 1)

        var buf = [UInt8](repeating: 0, count: 1024)
        let n1 = Darwin.read(sv[0], &buf, buf.count)
        #expect(n1 > 0)
        let headers = String(decoding: buf[0..<n1], as: UTF8.self)
        #expect(headers.contains("text/event-stream"))

        backend.nextJSON = "{\"state\":\"playing\"}\n"
        server.hub.broadcast(router.buildSSEFrame())
        #expect(backend.lastAction == .events)

        let n2 = Darwin.read(sv[0], &buf, buf.count)
        #expect(n2 > 0)
        let frame = String(decoding: buf[0..<n2], as: UTF8.self)
        #expect(frame == "data: {\"state\":\"playing\"}\n\n")
    }
}
