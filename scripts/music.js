// Read only the following item. Music may expose just the current song,
// especially for radio. Never skip ahead to discover what comes next.
function nextUp(m, song, playback) {
  if (!song || !song.name || playback.state === "stopped") return null;
  function entry(name, artist, source) {
    return name ? {name:name, artist:artist || null, source:source} : null;
  }
  if (playback.repeat === "one") return entry(song.name, song.artist, "repeat");
  // The worker imports AppKit once at startup.
  try {
    $.NSBundle.bundleWithPath("/System/Library/PrivateFrameworks/MediaRemote.framework").load;
    var items = $.NSClassFromString("MRNowPlayingRequest").localPlaybackQueue.contentItems;
    if (items.count >= 2) {
      function field(index, key) {
        var info = items.objectAtIndex(index).nowPlayingInfo;
        return ObjC.unwrap(info.objectForKey("kMRMediaRemoteNowPlayingInfo" + key));
      }
      if (field(0, "Title") === song.name && field(0, "Artist") === song.artist &&
          field(0, "Album") === song.album && field(1, "Title"))
        return entry(field(1, "Title"), field(1, "Artist"), "queue");
    }
  } catch (e) {}

  // Music's track index is one-based. Check the identity at that position
  // before using playlist order, which can differ from a manually edited queue.
  if (playback.shuffle !== false || !song.persistentID || !(song.index > 0)) return null;
  try {
    var tracks = m.currentPlaylist.tracks;
    if (tracks[song.index-1].persistentID() !== song.persistentID) return null;
    var index = song.index, count = tracks.length;
    if (index === count && playback.repeat === "all") index = 0;
    if (index >= count) return null;
    var next = tracks[index].properties();
    if (next.enabled !== false) return entry(next.name, next.artist, "playlist");
  } catch (e) {}
  return null;
}

function run(argv) {
  var action = argv && argv.length > 0 ? argv[0] : "info";
  function clean(v, d) {
    if (d > 4 || v === null || v === undefined) return null;
    var t = typeof v;
    if (t === "boolean" || t === "number" || t === "string") return v;
    if (v instanceof Date) return v.toISOString();
    if (v instanceof Path) return String(v);
    if (Array.isArray(v))
      return v.map(function (x) {
        return clean(x, d + 1);
      });
    if (t === "function" || ObjectSpecifier.hasInstance(v)) {
      try {
        return clean(v.name(), d + 1);
      } catch (e) {
        return null;
      }
    }
    if (t === "object") {
      var o = {};
      var ks = Object.keys(v);
      for (var i = 0; i < ks.length; i++) {
        var k = ks[i];
        try {
          o[k] = clean(v[k], d + 1);
        } catch (e) {}
      }
      return o;
    }
    return null;
  }
  function trackId(m) {
    try {
      return m.currentTrack.persistentID();
    } catch (e) {}
    try {
      return m.currentTrack.id();
    } catch (e) {}
    return null;
  }
  var m = Application("Music");
  var running = false;
  try {
    running = m.running();
  } catch (e) {}
  // Music can only continue in order from a playlist, so the remote fills
  // this one playlist with the album and reuses it every time.
  var albumQueue = "Player Album";
  function isPlaylist(p) {
    return p.class === "userPlaylist" && p.specialKind === "none" && p.visible !== false &&
      !(p.name === albumQueue && !p.smart);
  }
  if (action === "catalog/song" || action === "catalog/album" || action === "catalog/artist") {
    var kind = action.slice(8), id = Number(argv[1]);
    var url = $.NSURL.URLWithString("music://music.apple.com/" + kind + "/" + id);
    if (!$.NSWorkspace.sharedWorkspace.openURL(url))
      return JSON.stringify({error:"Couldn't open in Music", code:"catalog_failed"});
    return JSON.stringify({id:id, kind:kind});
  }
  if (action === "library" || action === "track/play" || action === "album/play") {
    if (!running) m.launch();
    var library = m.libraryPlaylists[0].tracks;
    if (action === "album/play") {
      // Report Music's error so the remote can show why the album didn't start.
      try {
        var first = library.byId(Number(argv[1])), anchor;
        try { anchor = first.properties(); } catch (e) {}
        if (!anchor || !anchor.name) return JSON.stringify({error:"Song no longer available", code:"song_unavailable"});
        if (!anchor.album) return JSON.stringify({error:"Song has no album", code:"album_unavailable"});
        // Match the search index: the same album title and album artist.
        var owner = anchor.albumArtist || anchor.artist;
        var found = library.whose({album: anchor.album});
        var ids = found.id(), artists = found.artist(), albumArtists = found.albumArtist(),
          discs = found.discNumber(), numbers = found.trackNumber();
        var order = ids.map(function(id, i) {
          return {id:id, owner:albumArtists[i] || artists[i], disc:discs[i] || 1, number:numbers[i] || 0};
        }).filter(function(t) { return t.owner === owner; }).sort(function(a, b) {
          return a.disc - b.disc || a.number - b.number;
        });
        var start = order.findIndex(function(t) { return t.id === anchor.id; });
        if (start < 0) return JSON.stringify({error:"Song no longer available", code:"song_unavailable"});
        // Music rejects `smart` inside whose(), so check it per playlist.
        var queues = m.userPlaylists.whose({name: albumQueue})().filter(function(p) { return !p.smart(); });
        var queue = queues.length ? queues[0] : m.make({new: "userPlaylist", withProperties: {name: albumQueue}});
        try { m.delete(queue.tracks); } catch (e) {}
        // Music keeps a playlist's order only when it plays the playlist
        // itself, not one of its tracks, so the queue starts at the chosen song.
        var rest = order.slice(start);
        rest.forEach(function(t) { m.duplicate(library.byId(t.id), {to: queue}); });
        if (queue.tracks.length !== rest.length) throw Error("Album queue incomplete");
        // Shuffle would ignore the album order the listener asked for.
        m.shuffleEnabled = false;
        m.play(queue);
        return JSON.stringify({id:anchor.id, name:anchor.name, album:anchor.album, tracks:order.length});
      } catch (e) {
        return JSON.stringify({error:"Couldn't play the album: " + e.message, code:"album_failed"});
      }
    }
    if (action === "library") {
      // Read columns in bulk instead of sending Apple events for every track.
      var ids = library.id(), names = library.name(), artists = library.artist(),
        albums = library.album(), albumArtists = library.albumArtist(),
        durations = library.duration(), discs = library.discNumber(), numbers = library.trackNumber();
      var check = library.id();
      if ([names,artists,albums,albumArtists,durations,discs,numbers,check].some(function(c) {
        return c.length !== ids.length;
      }) || ids.some(function(id,i) { return check[i] !== id; }))
        throw Error("Library changed during search");
      var lists = [];
      try {
        lists = m.userPlaylists.properties().filter(isPlaylist).map(function(p) {
          return {id:p.id, name:p.name, smart:!!p.smart, duration:p.duration};
        });
      } catch (e) {}
      return JSON.stringify({tracks:ids.map(function(id,i) {
        return {id:id, name:names[i] || "", artist:artists[i] || "", album:albums[i] || "",
          albumArtist:albumArtists[i] || artists[i] || "", duration:durations[i],
          disc:discs[i], number:numbers[i]};
      }), playlists:lists});
    }
    var item = library.byId(Number(argv[1])), title;
    try { title = item.name(); } catch (e) {}
    if (!title) return JSON.stringify({error:"Song no longer available", code:"song_unavailable"});
    m.play(item);
    return JSON.stringify({id:Number(argv[1]), name:title});
  }
  if (action === "playlists" || action === "playlist/play") {
    if (!running) m.launch();
    if (action === "playlists") {
      // One bulk read, without fetching any tracks or artwork.
      var lists = m.userPlaylists.properties().filter(isPlaylist).map(function(p) {
        return {id:p.id, name:p.name, smart:!!p.smart, duration:p.duration};
      });
      return JSON.stringify({playlists:lists});
    }
    var selected = m.userPlaylists.byId(Number(argv[1]));
    var details;
    try { details = selected.properties(); } catch (e) {}
    if (!details || !isPlaylist(details) || details.id !== Number(argv[1]))
      return JSON.stringify({error:"Playlist no longer available", code:"playlist_unavailable"});
    if (!selected.tracks.length) return JSON.stringify({error:"Playlist is empty", code:"playlist_empty"});
    m.play(selected);
    return JSON.stringify({id:details.id, name:details.name});
  }
  // Music stores lyrics with local and purchased songs. Streams usually have none.
  if (action === "lyrics") {
    var words = {name: null, artist: null, album: null, lyrics: null};
    if (!running) return JSON.stringify(words);
    try {
      var about = m.currentTrack.properties();
      words.name = about.name || null;
      words.artist = about.artist || null;
      words.album = about.album || null;
      var text = about.lyrics;
      if (typeof text === "string" && text.trim()) words.lyrics = text.replace(/\r\n?/g, "\n").trim();
    } catch (e) {}
    return JSON.stringify(words);
  }
  // Fetch the listing only when the listener turns the sleeve over.
  if (action === "album") {
    var listing = {album: "", tracks: [], source: ""};
    if (!running) return JSON.stringify(listing);
    var song;
    try { song = m.currentTrack.properties(); } catch (e) { return JSON.stringify(listing); }
    listing.album = song.album || "";
    listing.current = song.name;
    listing.artist = song.artist;
    if (!listing.album) return JSON.stringify(listing);

    // Keep local metadata on this Mac. Match compilations by album artist.
    if (song.class !== "urlTrack") {
      try {
        var matches = m.libraryPlaylists[0].tracks.whose({album: listing.album});
        var names = matches.name(), artists = matches.artist(), albumArtists = matches.albumArtist(),
          compilations = matches.compilation(), numbers = matches.trackNumber(),
          discs = matches.discNumber(), durations = matches.duration();
        var artist = song.albumArtist || song.artist;
        for (var j = 0; j < names.length; j++) {
          if ((albumArtists[j] || artists[j]) !== artist && !(song.compilation && compilations[j])) continue;
          listing.tracks.push({name:names[j], number:numbers[j], disc:discs[j], duration:durations[j]});
        }
        listing.source = "Library";
      } catch (e) {}
    }
    if (song.class === "urlTrack" || listing.tracks.length < (song.trackCount || 0)) {
      try {
        $.NSBundle.bundleWithPath("/System/Library/PrivateFrameworks/MediaRemote.framework").load;
        var info = $.NSClassFromString("MRNowPlayingRequest").localNowPlayingItem.nowPlayingInfo;
        function get(key) {
          return ObjC.unwrap(info.objectForKey("kMRMediaRemoteNowPlayingInfo" + key));
        }
        var id = get("AlbumiTunesStoreAdamIdentifier");
        if (get("Title") === song.name && get("Artist") === song.artist &&
            get("Album") === song.album && /^[1-9][0-9]*$/.test(String(id))) {
          var url = $.NSURL.URLWithString("https://itunes.apple.com/lookup?id=" + id + "&entity=song");
          var req = $.NSURLRequest.requestWithURLCachePolicyTimeoutInterval(url, 0, 4);
          var bytes = $.NSURLConnection.sendSynchronousRequestReturningResponseError(req, null, null);
          var result = JSON.parse(ObjC.unwrap($.NSString.alloc.initWithDataEncoding(bytes, $.NSUTF8StringEncoding)));
          var tracks = result.results.filter(function (r) {
            return r.kind === "song" && r.collectionId === id && r.trackName;
          }).map(function (r) {
            return {name:r.trackName, number:r.trackNumber, disc:r.discNumber, duration:r.trackTimeMillis / 1000};
          });
          if (tracks.length > listing.tracks.length) {
            listing.tracks = tracks;
            listing.source = "Apple Music";
          }
        }
      } catch (e) {}
    }
    listing.tracks.sort(function(a,b) { return a.disc-b.disc || a.number-b.number; });
    return JSON.stringify(listing);
  }
  // Every property read on its own costs an Apple Event, about 17 ms each.
  // `player` holds all of Music's application properties from one event.
  function snapshot(player, track, song) {
    var data = { state: player.playerState,
      position: track ? clean(player.playerPosition, 0) : null, track: track };
    if (action === "events") {
      data.id = (song && (song.persistentID || song.id)) || null;
      data.shuffle = player.shuffleEnabled;
      data.repeat = player.songRepeat;
      // Music has its own gain and mute, independent of the Mac output.
      data.musicVolume = player.soundVolume;
      data.musicMuted = player.mute;
      data.nextUp = nextUp(m, song, data);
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
  if (action === "seek") {
    if (!running) throw Error("Music is closed");
    m.playerPosition = Number(argv[1]);
  }
  if (action === "play") {
    m.play();
    running = true;
  }
  if (action === "pause" && running) m.pause();
  if (action === "resume" && running && m.playerState() === "paused") m.play();
  if (action === "toggle") {
    m.playpause();
    running = true;
  }
  if (action === "shuffle") {
    m.shuffleEnabled = !m.shuffleEnabled();
    return JSON.stringify({ shuffle: m.shuffleEnabled() });
  }
  if (action === "repeat") {
    var mode = m.songRepeat();
    m.songRepeat = mode === "off" ? "all" : mode === "all" ? "one" : "off";
    return JSON.stringify({ repeat: m.songRepeat() });
  }
  if (action === "next" || action === "previous") {
    var prevId = running ? trackId(m) : null;
    if (action === "next") m.nextTrack();
    else m.previousTrack();
    running = true;
    for (var i = 0; i < 15; i++) {
      var curId = trackId(m);
      if (curId !== null && curId !== prevId) break;
      var st = null;
      try {
        st = m.playerState();
      } catch (e) {}
      if (curId === null && st === "stopped") break;
      delay(0.1);
    }
  }
  if (!running)
    return action === "info"
      ? JSON.stringify({ music: { running: false }, track: null })
      : snapshot({ playerState: "stopped", shuffleEnabled: false, songRepeat: "off" }, null, null);
  var track = null;
  try {
    var tp = m.currentTrack.properties();
    if (tp && Object.keys(tp).length > 0) {
      if (action !== "info") {
        track = {
          name: clean(tp.name, 0),
          artist: clean(tp.artist, 0),
          album: clean(tp.album, 0),
          number: tp.trackNumber > 0 ? tp.trackNumber : null,
          duration: clean(tp.duration, 0),
        };
      } else {
        track = clean(tp, 0);
      }
    }
  } catch (e) {}
  if (action !== "info") return snapshot(m.properties(), track, tp);
  var music = { running: true };
  try {
    var ap = clean(m.properties(), 0);
    if (ap && typeof ap === "object") {
      var ks = Object.keys(ap);
      for (var i = 0; i < ks.length; i++) music[ks[i]] = ap[ks[i]];
    }
  } catch (e) {
    music.error = String(e);
  }
  return JSON.stringify({ music: music, track: track });
}
