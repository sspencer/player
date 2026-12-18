import Foundation

public func detectImageMIMEType(_ data: Data) -> String? {
    guard data.count >= 12 else { return nil }
    let b = Array(data.prefix(12))
    if b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF {
        return "image/jpeg"
    }
    if b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47 &&
       b[4] == 0x0D && b[5] == 0x0A && b[6] == 0x1A && b[7] == 0x0A {
        return "image/png"
    }
    if b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x38 {
        return "image/gif"
    }
    if b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 &&
       b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50 {
        return "image/webp"
    }
    return nil
}

public func fnv1a64(_ data: Data) -> UInt64 {
    var hash: UInt64 = 14_695_981_039_346_656_037
    for byte in data {
        hash ^= UInt64(byte)
        hash &*= 1_099_511_628_211
    }
    return hash
}

public func fnv1a64(_ string: String) -> UInt64 {
    fnv1a64(Data(string.utf8))
}

/// Music can keep returning the last cover after currentTrack changes to a new album.
public struct CoverTracker: Sendable {
    private var lastImage: UInt64 = 0
    private var lastAlbum: UInt64 = 0

    public init() {}

    public mutating func accept(image: UInt64, album: UInt64) -> Bool {
        if lastImage == image && lastAlbum != 0 {
            return lastAlbum == album
        }
        lastImage = image
        lastAlbum = album
        return true
    }
}

public struct ArtworkPayload: Sendable {
    public let trackID: String
    /// Nil for covers matched by Now Playing title+artist (trusted); non-nil for Music's own artwork.
    public let albumKey: String?
    public let data: Data

    public init(trackID: String, albumKey: String?, data: Data) {
        self.trackID = trackID
        self.albumKey = albumKey
        self.data = data
    }
}

public enum AppleArtworkFetcher {
    private static let maxArtworkBytes = 12 * 1024 * 1024

    public static func isAllowedArtworkURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              host.hasSuffix(".mzstatic.com")
        else {
            return false
        }
        return true
    }

    /// Downloads an Apple Music cover from mzstatic.com with a strict timeout.
    public static func download(from rawURL: String, timeout: TimeInterval = 2.0) -> Data? {
        guard let url = URL(string: rawURL), isAllowedArtworkURL(url) else {
            return nil
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let box = LockedBox<Data?>(nil)
        let semaphore = DispatchSemaphore(value: 0)
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout

        let task = session.dataTask(with: request) { data, _, _ in
            if let data, !data.isEmpty, data.count <= maxArtworkBytes {
                box.set(data)
            }
            semaphore.signal()
        }
        task.resume()

        if semaphore.wait(timeout: .now() + timeout + 0.25) == .timedOut {
            task.cancel()
            return nil
        }
        return box.get()
    }
}

final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Value) {
        lock.lock()
        defer { lock.unlock() }
        value = newValue
    }
}
