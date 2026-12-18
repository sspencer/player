import Foundation

// The same list drives routing and /info discovery.
public enum RouteAction: String, CaseIterable, Sendable {
    case info
    case now
    case events
    case artwork
    case play
    case pause
    case resume
    case toggle
    case next
    case previous
    case seek
    case shuffle
    case repeatMode = "repeat"
    case volume
    case volumeUp = "volume/up"
    case volumeDown = "volume/down"
    case volumeSet = "volume/set"
    case mute

    public var isVolumeAction: Bool {
        switch self {
        case .volume, .volumeUp, .volumeDown, .volumeSet, .mute:
            return true
        default:
            return false
        }
    }

    public var triggersStatePush: Bool {
        switch self {
        case .info, .now, .volume, .events, .artwork:
            return false
        default:
            return true
        }
    }

    public static func lookup(path: String) -> RouteAction? {
        guard path.hasPrefix("/") else { return nil }
        return RouteAction(rawValue: String(path.dropFirst()))
    }
}

public struct HTTPRequest: Sendable, Equatable {
    public let method: String
    public let rawTarget: String
    public let path: String
    public let query: String?
    public let version: String
}

public enum RequestParseResult: Sendable, Equatable {
    case empty
    case ok(HTTPRequest)
    case error(Int)
}

public struct HTTPResponse: Sendable {
    public let statusCode: Int
    public let reason: String
    public let contentType: String
    public let body: Data

    public init(statusCode: Int, reason: String, contentType: String, body: Data) {
        self.statusCode = statusCode
        self.reason = reason
        self.contentType = contentType
        self.body = body
    }

    public static func text(_ statusCode: Int, _ reason: String, _ message: String) -> HTTPResponse {
        HTTPResponse(statusCode: statusCode, reason: reason, contentType: "text/plain", body: Data(message.utf8))
    }

    public static func json(_ statusCode: Int, _ reason: String, _ payload: String) -> HTTPResponse {
        HTTPResponse(statusCode: statusCode, reason: reason, contentType: "application/json", body: Data(payload.utf8))
    }

    public func serialized() -> Data {
        let authHeader = statusCode == 401 ? "WWW-Authenticate: Bearer\r\n" : ""
        let header =
            "HTTP/1.1 \(statusCode) \(reason)\r\n" +
            authHeader +
            "Content-Type: \(contentType)\r\n" +
            "Content-Length: \(body.count)\r\n" +
            "Cache-Control: no-store\r\n" +
            "X-Content-Type-Options: nosniff\r\n" +
            "X-Frame-Options: DENY\r\n" +
            "Connection: close\r\n" +
            "\r\n"
        var out = Data(capacity: header.utf8.count + body.count)
        out.append(contentsOf: header.utf8)
        out.append(body)
        return out
    }
}

public func matchesBearer(headerValue: Substring, expectedToken: String) -> Bool {
    let trimmed = headerValue.drop(while: { $0 == " " || $0 == "\t" })
    guard trimmed.count >= 7,
          trimmed.prefix(7).lowercased() == "bearer "
    else {
        return false
    }
    let afterScheme = trimmed.dropFirst(7).drop(while: { $0 == " " })
    let tokenEnd = afterScheme.firstIndex(where: { $0 == " " || $0 == "\t" }) ?? afterScheme.endIndex
    let candidate = afterScheme[..<tokenEnd]
    let tail = afterScheme[tokenEnd...]
    guard tail.allSatisfy({ $0 == " " || $0 == "\t" }) else { return false }

    let candidateBytes = Array(candidate.utf8)
    let expectedBytes = Array(expectedToken.utf8)
    guard candidateBytes.count == expectedBytes.count else { return false }

    // Compare every byte regardless of where a mismatch occurs.
    var diff: UInt8 = 0
    for i in 0..<expectedBytes.count {
        diff |= candidateBytes[i] ^ expectedBytes[i]
    }
    return diff == 0
}

public func isAllowedFetchSite(_ headerValue: Substring) -> Bool {
    let trimmed = headerValue.drop(while: { $0 == " " || $0 == "\t" })
    let tokenEnd = trimmed.firstIndex(where: { $0 == " " || $0 == "\t" }) ?? trimmed.endIndex
    let value = trimmed[..<tokenEnd]
    let tail = trimmed[tokenEnd...]
    guard tail.allSatisfy({ $0 == " " || $0 == "\t" }) else { return false }
    let lower = value.lowercased()
    return lower == "same-origin" || lower == "none"
}

/// Incrementally parses an HTTP/1.1 request head (stopping at the blank line).
public struct HTTPRequestParser: Sendable {
    private var buffer = Data()
    private var lineStart = 0
    private var parsedRequestLine = false
    private var requestLine = ""
    private var authorized = false
    private var publicRoot = false
    private var crossSite = false
    private let token: String?
    private let maxBytes: Int

    public init(token: String?, maxBytes: Int = 8192) {
        self.token = token
        self.maxBytes = maxBytes
    }

    public mutating func feed(_ chunk: Data) -> RequestParseResult? {
        if chunk.isEmpty {
            return buffer.isEmpty ? .empty : .error(400)
        }
        if buffer.count + chunk.count > maxBytes {
            return .error(400)
        }
        let scanStart = buffer.count
        buffer.append(chunk)

        for idx in scanStart..<buffer.count {
            let byte = buffer[idx]
            if byte == 0 {
                return .error(400)
            }
            if byte != UInt8(ascii: "\n") {
                continue
            }

            var lineEnd = idx
            if lineEnd > lineStart && buffer[lineEnd - 1] == UInt8(ascii: "\r") {
                lineEnd -= 1
            }

            let lineBytes = buffer[lineStart..<lineEnd]
            if lineBytes.contains(UInt8(ascii: "\r")) {
                return .error(400)
            }

            guard let line = String(bytes: lineBytes, encoding: .isoLatin1) else {
                return .error(400)
            }

            if !parsedRequestLine {
                for b in lineBytes where b < 0x20 || b >= 0x7f {
                    return .error(400)
                }
                parsedRequestLine = true
                requestLine = line
                // Only the static browser shell is public. It contains no player data.
                publicRoot = line.hasPrefix("GET / HTTP/")
            } else if line.isEmpty {
                if !publicRoot && crossSite { return .error(403) }
                if token != nil && !publicRoot && !authorized { return .error(401) }
                return parseRequestLine(requestLine)
            } else if let token, line.count >= 14, line.prefix(14).lowercased() == "authorization:" {
                if authorized || !matchesBearer(headerValue: line.dropFirst(14), expectedToken: token) {
                    return .error(401)
                }
                authorized = true
            } else if line.count >= 15, line.prefix(15).lowercased() == "sec-fetch-site:" {
                if !isAllowedFetchSite(line.dropFirst(15)) {
                    crossSite = true
                }
            } else if line.hasPrefix(" ") || line.hasPrefix("\t") {
                return .error(400)
            }

            lineStart = idx + 1
        }

        if buffer.count == maxBytes {
            return .error(400)
        }
        return nil
    }

    private func parseRequestLine(_ line: String) -> RequestParseResult {
        let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count == 3 else { return .error(400) }
        let method = String(parts[0])
        let target = String(parts[1])
        let version = String(parts[2])
        guard method.utf8.count <= 15,
              target.utf8.count <= 255,
              version.utf8.count <= 15,
              version.hasPrefix("HTTP/1.")
        else {
            return .error(400)
        }

        let path: String
        let query: String?
        if let qIdx = target.firstIndex(of: "?") {
            path = String(target[..<qIdx])
            query = String(target[target.index(after: qIdx)...])
        } else {
            path = target
            query = nil
        }

        return .ok(HTTPRequest(method: method, rawTarget: target, path: path, query: query, version: version))
    }
}

public func parseHTTPRequest(_ data: Data, token: String?) -> RequestParseResult {
    var parser = HTTPRequestParser(token: token)
    if let result = parser.feed(data) {
        return result
    }
    return parser.feed(Data()) ?? .error(400)
}

public func parseVolumeAmount(query: String?, absolute: Bool) -> Int? {
    var found = false
    var result = defaultVolumeStep
    guard let query, !query.isEmpty else {
        return absolute ? nil : defaultVolumeStep
    }

    for part in query.split(separator: "&", omittingEmptySubsequences: false) {
        if part == "amount" { return nil }
        if part.hasPrefix("amount=") {
            let val = part.dropFirst("amount=".count)
            if found || val.isEmpty || val.count > 3 { return nil }
            guard val.unicodeScalars.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let n = Int(val)
            else {
                return nil
            }
            if n > 100 || (!absolute && n == 0) { return nil }
            result = n
            found = true
        }
    }
    return (found || !absolute) ? result : nil
}

public func parseSeekPosition(query: String?) -> Int? {
    guard let query, query.hasPrefix("position=") else { return nil }
    let val = query.dropFirst("position=".count)
    guard !val.isEmpty, val.count <= 8,
          val.unicodeScalars.allSatisfy({ $0 >= "0" && $0 <= "9" }),
          let seconds = Int(val)
    else {
        return nil
    }
    return seconds
}

public func jsonEscape(_ value: String) -> String {
    var out = ""
    out.reserveCapacity(value.count)
    for byte in value.utf8 {
        if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "\\") {
            out.append("\\")
            out.append(Character(UnicodeScalar(byte)))
        } else if byte >= 0x20 {
            out.append(Character(UnicodeScalar(byte)))
        }
    }
    return out
}
