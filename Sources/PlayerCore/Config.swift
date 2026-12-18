import Darwin
import Foundation

public let playerVersion = "1.0.0"
public let defaultPort: UInt16 = 8888
public let defaultVolumeStep = 5
public let configRelativePath = "/.config/player/config.ini"
public let maxTokenBytes = 1024

public struct ServerConfig: Sendable, Equatable {
    public var port: UInt16
    public var bindAddress: String
    public var token: String?

    public init(port: UInt16 = defaultPort, bindAddress: String = "0.0.0.0", token: String? = nil) {
        self.port = port
        self.bindAddress = bindAddress
        self.token = token
    }
}

public enum ConfigResolution: Sendable, Equatable {
    case resolved(ServerConfig)
    case printVersion(String)
    case printHelp(String)
}

public struct ConfigError: Error, CustomStringConvertible, Equatable, Sendable {
    public let message: String
    public let showUsage: Bool

    public init(_ message: String, showUsage: Bool = false) {
        self.message = message
        self.showUsage = showUsage
    }

    public var description: String { message }
}

public func parsePort(_ string: String) -> UInt16? {
    guard let first = string.unicodeScalars.first,
          first >= "0", first <= "9",
          string.unicodeScalars.allSatisfy({ $0 >= "0" && $0 <= "9" }),
          let value = Int(string),
          (1...65535).contains(value)
    else {
        return nil
    }
    return UInt16(value)
}

public func isValidIPv4(_ string: String) -> Bool {
    guard !string.isEmpty, !string.utf8.contains(0) else { return false }
    var addr = in_addr()
    return string.withCString { inet_pton(AF_INET, $0, &addr) == 1 }
}

public func isValidToken(_ token: String) -> Bool {
    let bytes = Array(token.utf8)
    guard !bytes.isEmpty, bytes.count <= maxTokenBytes else { return false }

    var idx = 0
    while idx < bytes.count {
        let b = bytes[idx]
        let isBase =
            (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z")) ||
            (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z")) ||
            (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9")) ||
            b == UInt8(ascii: "-") || b == UInt8(ascii: ".") ||
            b == UInt8(ascii: "_") || b == UInt8(ascii: "~") ||
            b == UInt8(ascii: "+") || b == UInt8(ascii: "/")
        if !isBase { break }
        idx += 1
    }
    guard idx > 0 else { return false }
    while idx < bytes.count {
        if bytes[idx] != UInt8(ascii: "=") { return false }
        idx += 1
    }
    return true
}

public func formatUsage(program: String) -> String {
    """
    Usage: \(program) [-p PORT | --port PORT | --port=PORT | PORT] [-t TOKEN | --token TOKEN | --token=TOKEN]
             [-b IP | --bind IP | --bind=IP]
             [--help | --version]
    Bind precedence: CLI > PLAYER_BIND > config bind > 0.0.0.0
    Config file: ~\(configRelativePath)
    Port precedence: CLI > PLAYER_PORT > config port > \(defaultPort)
    Token precedence: CLI > PLAYER_TOKEN > config token > authentication off
    When configured, every request requires Authorization: Bearer <token>.
    """
}

private func trimASCIIWhitespace(_ s: Substring) -> Substring {
    var start = s.startIndex
    var end = s.endIndex
    while start < end, isASCIIWhitespace(s[start]) {
        start = s.index(after: start)
    }
    while end > start, isASCIIWhitespace(s[s.index(before: end)]) {
        end = s.index(before: end)
    }
    return s[start..<end]
}

private func isASCIIWhitespace(_ ch: Character) -> Bool {
    guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
    return scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" || scalar == "\u{0B}" || scalar == "\u{0C}"
}

private func readConfigFile(
    at path: String,
    config: inout ServerConfig,
    needPort: Bool,
    needToken: Bool,
    needBind: Bool
) throws {
    guard !path.isEmpty, (needPort || needToken || needBind) else { return }

    let data: Data
    do {
        data = try Data(contentsOf: URL(fileURLWithPath: path))
    } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
        return
    } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
        return
    } catch {
        throw ConfigError("\(path): \(error.localizedDescription)")
    }

    if data.contains(0) {
        throw ConfigError("error: invalid config file \(path)")
    }

    guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
        throw ConfigError("error: invalid config file \(path)")
    }

    var needPort = needPort
    var needToken = needToken
    var needBind = needBind

    for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
        guard needPort || needToken || needBind else { break }

        let line = trimASCIIWhitespace(rawLine)
        guard let first = line.first, first != "#", first != ";", first != "[" else { continue }

        let sepIndex = line.firstIndex(where: { $0 == " " || $0 == "\t" || $0 == "=" || $0 == ":" }) ?? line.endIndex
        let rawKey = line[..<sepIndex]
        let lowerKey = rawKey.lowercased()
        let isTokenKey = lowerKey == "token"
        let isBindKey = lowerKey == "bind"

        var afterKey = sepIndex
        while afterKey < line.endIndex, line[afterKey] == " " || line[afterKey] == "\t" {
            afterKey = line.index(after: afterKey)
        }

        let hasEquals = afterKey < line.endIndex && line[afterKey] == "="
        if ((needToken && isTokenKey) || (needBind && isBindKey)) && !hasEquals {
            throw ConfigError("error: expected \(isTokenKey ? "token" : "bind") = VALUE in \(path)")
        }
        guard hasEquals else { continue }

        let key = trimASCIIWhitespace(rawKey).lowercased()
        var valSlice = line[line.index(after: afterKey)...]

        if let commentIdx = valSlice.firstIndex(where: { $0 == "#" || $0 == ";" }) {
            // Never silently shorten a token containing an invalid character.
            let allowStrip = !isTokenKey || commentIdx == valSlice.startIndex || isASCIIWhitespace(valSlice[valSlice.index(before: commentIdx)])
            if allowStrip {
                valSlice = valSlice[..<commentIdx]
            }
        }
        let value = String(trimASCIIWhitespace(valSlice))

        if needPort && key == "port" {
            guard let port = parsePort(value) else {
                throw ConfigError("error: invalid port in \(path)")
            }
            config.port = port
            needPort = false
        } else if needToken && isTokenKey {
            guard isValidToken(value) else {
                throw ConfigError("error: invalid token in \(path)")
            }
            config.token = value
            needToken = false
        } else if needBind && isBindKey {
            guard isValidIPv4(value) else {
                throw ConfigError("error: invalid IPv4 bind address in \(path)")
            }
            config.bindAddress = value
            needBind = false
        }
    }
}

public func resolveSettings(
    arguments: [String],
    environment: [String: String] = ProcessInfo.processInfo.environment,
    configPath: String? = nil
) throws -> ConfigResolution {
    let program = arguments.first ?? "player"
    var portStr: String?
    var tokenStr: String?
    var bindStr: String?

    var i = 1
    while i < arguments.count {
        let arg = arguments[i]
        if arg == "--version" {
            return .printVersion("player \(playerVersion)")
        } else if arg == "-h" || arg == "--help" {
            return .printHelp(formatUsage(program: program))
        } else if arg == "-p" || arg == "--port" {
            guard i + 1 < arguments.count else {
                throw ConfigError("error: \(arg) requires a port number")
            }
            i += 1
            portStr = arguments[i]
        } else if arg.hasPrefix("--port=") {
            portStr = String(arg.dropFirst("--port=".count))
        } else if arg == "-t" || arg == "--token" {
            guard i + 1 < arguments.count, !arguments[i + 1].hasPrefix("-") else {
                throw ConfigError("error: \(arg) requires a token (use --token=VALUE for a leading dash)")
            }
            i += 1
            tokenStr = arguments[i]
        } else if arg.hasPrefix("--token=") {
            tokenStr = String(arg.dropFirst("--token=".count))
        } else if arg == "-b" || arg == "--bind" {
            guard i + 1 < arguments.count else {
                throw ConfigError("error: \(arg) requires an IPv4 address")
            }
            i += 1
            bindStr = arguments[i]
        } else if arg.hasPrefix("--bind=") {
            bindStr = String(arg.dropFirst("--bind=".count))
        } else if !arg.hasPrefix("-") && portStr == nil {
            portStr = arg
        } else {
            throw ConfigError("error: unexpected argument", showUsage: true)
        }
        i += 1
    }

    if portStr == nil, let envPort = environment["PLAYER_PORT"], !envPort.isEmpty {
        portStr = envPort
    }
    if tokenStr == nil, let envToken = environment["PLAYER_TOKEN"] {
        tokenStr = envToken
    }
    if bindStr == nil, let envBind = environment["PLAYER_BIND"] {
        bindStr = envBind
    }

    var config = ServerConfig()

    if let bindStr {
        guard isValidIPv4(bindStr) else {
            throw ConfigError("error: invalid IPv4 bind address")
        }
        config.bindAddress = bindStr
    }

    if let portStr {
        guard let port = parsePort(portStr) else {
            throw ConfigError("error: invalid port (expected 1-65535)")
        }
        config.port = port
    }

    if let tokenStr {
        guard isValidToken(tokenStr) else {
            throw ConfigError("error: invalid token (expected 1-\(maxTokenBytes) bearer token characters)")
        }
        config.token = tokenStr
    }

    if let configPath, !configPath.isEmpty {
        try readConfigFile(
            at: configPath,
            config: &config,
            needPort: portStr == nil,
            needToken: tokenStr == nil,
            needBind: bindStr == nil
        )
    }

    return .resolved(config)
}
