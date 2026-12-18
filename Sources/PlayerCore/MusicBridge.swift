import Foundation

public protocol MusicBackend: Sendable {
    func runAction(_ action: RouteAction, amount: Int) -> String?
    func fetchArtwork() -> ArtworkPayload?
}

public final class MacOSMusicBackend: MusicBackend, Sendable {
    private static let maxInfoBytes = 256 * 1024

    public init() {}

    public func runAction(_ action: RouteAction, amount: Int) -> String? {
        let language = action.isVolumeAction ? "AppleScript" : "JavaScript"
        let script = action.isVolumeAction ? Self.volumeScript : Self.musicJXAScript
        return runOSAScript(language: language, script: script, arguments: [action.rawValue, String(amount)])
    }

    public func fetchArtwork() -> ArtworkPayload? {
        guard let initial = currentTrackMetadata() else { return nil }

        // Apple Music streams have no scriptable artwork; Now Playing (queried via Apple-signed
        // /usr/bin/osascript so mediaremoted permits access) supplies the mzstatic cover URL.
        var coverData: Data?
        var trusted = false
        if let np = initial.nowPlaying,
           np.title == initial.name,
           np.artist == initial.artist,
           let downloaded = AppleArtworkFetcher.download(from: np.artworkURL, timeout: 2.0) {
            coverData = downloaded
            trusted = true
        }

        // A stream's own artwork can be the previous song's; let the page retry until Now Playing catches up.
        if !trusted {
            if initial.trackClass == "urlTrack" {
                return nil
            }
            coverData = fetchLibraryArtworkViaAppleScript()
        }

        guard let coverData, !coverData.isEmpty else { return nil }

        // Verify track did not change mid-fetch.
        guard let after = currentTrackMetadata(), after.identity == initial.identity else {
            return nil
        }

        // Album only: the artist varies per track on compilations and features.
        // Nil for Now Playing covers: the title+artist match already proves they are current.
        let albumKey = trusted ? nil : (initial.album.isEmpty ? initial.name : initial.album)
        return ArtworkPayload(trackID: initial.id, albumKey: albumKey, data: coverData)
    }

    private struct NowPlayingMetadata: Decodable {
        let title: String
        let artist: String
        let artworkURL: String
    }

    private struct TrackMetadata: Decodable {
        let id: String
        let name: String
        let artist: String
        let album: String
        let trackClass: String
        let nowPlaying: NowPlayingMetadata?

        var identity: [String] { [id, name, artist, album] }
    }

    private func currentTrackMetadata() -> TrackMetadata? {
        guard let raw = runOSAScript(language: "JavaScript", script: Self.trackMetadataScript, arguments: []),
              let data = raw.data(using: .utf8),
              let meta = try? JSONDecoder().decode(TrackMetadata.self, from: data)
        else {
            return nil
        }
        return meta
    }

    private func fetchLibraryArtworkViaAppleScript() -> Data? {
        let source = #"tell application "Music" to return raw data of artwork 1 of current track"#
        guard let script = NSAppleScript(source: source) else { return nil }
        var errorDict: NSDictionary?
        let descriptor = script.executeAndReturnError(&errorDict)
        guard errorDict == nil else { return nil }
        let data = descriptor.data
        return data.isEmpty ? nil : data
    }

    private func runOSAScript(language: String, script: String, arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-l", language, "-e", script, "--"] + arguments

        // Keep the shared secret out of any child process environment.
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "PLAYER_TOKEN")
        process.environment = env

        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }

        let handle = stdoutPipe.fileHandleForReading
        var output = Data()
        while true {
            let remaining = Self.maxInfoBytes - output.count
            if remaining <= 0 { break }
            let chunk = handle.readData(ofLength: min(4096, remaining))
            if chunk.isEmpty { break }
            output.append(chunk)
        }
        try? handle.close()
        process.waitUntilExit()

        guard process.terminationStatus == 0, output.count < Self.maxInfoBytes else {
            return nil
        }
        return String(data: output, encoding: .utf8)
    }

    private static let volumeScript = #"""
    on run argv
    set cmd to item 1 of argv
    set amount to (item 2 of argv) as integer
    if cmd is "volume/up" or cmd is "volume/down" then
        if cmd is "volume/down" then set amount to -amount
        set v to (output volume of (get volume settings)) + amount
        if v < 0 then set v to 0
        if v > 100 then set v to 100
        set volume output volume v
    else if cmd is "volume/set" then
        set volume output volume amount
    else if cmd is "mute" then
        if output muted of (get volume settings) then
            set volume without output muted
        else
            set volume with output muted
        end if
    end if
    set settingsRecord to get volume settings
    set levelValue to (output volume of settingsRecord) as integer
    set mutedValue to (output muted of settingsRecord) as boolean
    return "{\"volume\":" & (levelValue as text) & ",\"muted\":" & (mutedValue as text) & "}"
    end run
    """#

    private static let trackMetadataScript = #"""
    function run() {
        var m = Application('Music');
        if (!m.running()) return '';
        try {
            var p = m.currentTrack.properties();
            if (!p || !p.name) return '';
            var np = null;
            try {
                ObjC.import('Foundation');
                $.NSBundle.bundleWithPath('/System/Library/PrivateFrameworks/MediaRemote.framework').load;
                var info = $.NSClassFromString('MRNowPlayingRequest').localNowPlayingItem.nowPlayingInfo;
                function get(k) { return ObjC.unwrap(info.objectForKey('kMRMediaRemoteNowPlayingInfo' + k)); }
                var title = get('Title'), artist = get('Artist'), url = get('ArtworkIdentifier');
                if (title && artist && url) {
                    np = { title: String(title), artist: String(artist), artworkURL: String(url) };
                }
            } catch (e) {}
            return JSON.stringify({
                id: String(p.persistentID || p.id || ''),
                name: String(p.name || ''),
                artist: String(p.artist || ''),
                album: String(p.album || ''),
                trackClass: String(p.class || ''),
                nowPlaying: np
            });
        } catch (e) {
            return '';
        }
    }
    """#

    private static let musicJXAScript = #"""
    function run(argv) {
        var action = argv && argv.length > 0 ? argv[0] : 'info';
        function clean(v, d) {
            if (d > 4 || v === null || v === undefined) return null;
            var t = typeof v;
            if (t === 'boolean' || t === 'number' || t === 'string') return v;
            if (v instanceof Date) return v.toISOString();
            if (v instanceof Path) return String(v);
            if (Array.isArray(v)) return v.map(function(x) { return clean(x, d + 1); });
            if (t === 'function' || ObjectSpecifier.hasInstance(v)) {
                try { return clean(v.name(), d + 1); } catch (e) { return null; }
            }
            if (t === 'object') {
                var o = {};
                var ks = Object.keys(v);
                for (var i = 0; i < ks.length; i++) {
                    var k = ks[i];
                    try { o[k] = clean(v[k], d + 1); } catch (e) {}
                }
                return o;
            }
            return null;
        }
        function trackId(m) {
            try { return m.currentTrack.persistentID(); } catch (e) {}
            try { return m.currentTrack.id(); } catch (e) {}
            return null;
        }
        var m = Application('Music');
        var running = false;
        try { running = m.running(); } catch (e) {}

        function snapshot(state, position, track, id) {
            var data = { state: state, position: position, track: track };
            if (action === 'events') {
                data.id = id;
                try {
                    data.shuffle = running && m.shuffleEnabled();
                    data.repeat = running ? m.songRepeat() : 'off';
                } catch (e) {}
                try {
                    var app = Application.currentApplication();
                    app.includeStandardAdditions = true;
                    var v = app.getVolumeSettings();
                    data.volume = v.outputVolume;
                    data.muted = v.outputMuted;
                } catch (e) {}
            }
            return JSON.stringify(data);
        }

        if (action === 'seek') {
            if (!running) throw Error('Music is closed');
            m.playerPosition = Number(argv[1]);
        }
        if (action === 'play') { m.play(); running = true; }
        if (action === 'pause' && running) m.pause();
        if (action === 'resume' && running && m.playerState() === 'paused') m.play();
        if (action === 'toggle') { m.playpause(); running = true; }
        if (action === 'shuffle') {
            m.shuffleEnabled = !m.shuffleEnabled();
            return JSON.stringify({ shuffle: m.shuffleEnabled() });
        }
        if (action === 'repeat') {
            var mode = m.songRepeat();
            m.songRepeat = mode === 'off' ? 'all' : mode === 'all' ? 'one' : 'off';
            return JSON.stringify({ repeat: m.songRepeat() });
        }
        if (action === 'next' || action === 'previous') {
            var prevId = running ? trackId(m) : null;
            if (action === 'next') m.nextTrack(); else m.previousTrack();
            running = true;
            for (var i = 0; i < 15; i++) {
                var curId = trackId(m);
                if (curId !== null && curId !== prevId) break;
                var st = null;
                try { st = m.playerState(); } catch (e) {}
                if (curId === null && st === 'stopped') break;
                delay(0.1);
            }
        }
        if (!running) {
            return action === 'info'
                ? JSON.stringify({ music: { running: false }, track: null })
                : snapshot('stopped', null, null, null);
        }
        var track = null;
        var tp = null;
        try {
            tp = m.currentTrack.properties();
            if (tp && Object.keys(tp).length > 0) {
                if (action !== 'info') {
                    track = {
                        name: clean(tp.name, 0),
                        artist: clean(tp.artist, 0),
                        album: clean(tp.album, 0),
                        duration: clean(tp.duration, 0)
                    };
                } else {
                    track = clean(tp, 0);
                }
            }
        } catch (e) {}
        if (action !== 'info') {
            var state = m.playerState();
            var position = null;
            if (track) {
                try { position = clean(m.playerPosition(), 0); } catch (e) {}
            }
            return snapshot(state, position, track, tp && (tp.persistentID || tp.id) || null);
        }
        var music = { running: true };
        try {
            var ap = clean(m.properties(), 0);
            if (ap && typeof ap === 'object') {
                var ks = Object.keys(ap);
                for (var i = 0; i < ks.length; i++) music[ks[i]] = ap[ks[i]];
            }
        } catch (e) {
            music.error = String(e);
        }
        return JSON.stringify({ music: music, track: track });
    }
    """#
}
