function run() {
  var m = Application("Music");
  if (!m.running()) return;
  function identity(p) {
    return JSON.stringify([p.persistentID || p.id, p.name, p.artist, p.album]);
  }
  var p = m.currentTrack.properties();
  var data = null,
    trusted = false,
    matchedLocalArt = false,
    ids = [];
  try {
    $.NSBundle.bundleWithPath(
      "/System/Library/PrivateFrameworks/MediaRemote.framework",
    ).load;
    var info = $.NSClassFromString("MRNowPlayingRequest").localNowPlayingItem
      .nowPlayingInfo;
    function get(k) {
      return ObjC.unwrap(info.objectForKey("kMRMediaRemoteNowPlayingInfo" + k));
    }
    var identifier = get("ArtworkIdentifier");
    // Any of these can be missing from Apple's catalog, so offer all of them.
    if (get("Title") === p.name && get("Artist") === p.artist)
      ids = ["iTunesStoreIdentifier", "iTunesStoreSubscriptionAdamIdentifier", "AlbumiTunesStoreAdamIdentifier"]
        .map(get).filter(function (id) { return /^[1-9][0-9]*$/.test(String(id)); });
    if (get("Title") === p.name && get("Artist") === p.artist && identifier) {
      var url = $.NSURL.URLWithString(identifier);
      if (url.scheme.js === "https" && url.host.js.endsWith(".mzstatic.com")) {
        data = $.NSURLConnection.sendSynchronousRequestReturningResponseError(
          $.NSURLRequest.requestWithURLCachePolicyTimeoutInterval(url, 0, 2),
          null,
          null,
        );
        trusted = !!(data && Number(data.length));
      } else if (!ObjC.unwrap(url.scheme) && get("Album") === p.album) {
        // Now Playing can report an opaque ID for artwork held by Music.
        // Keep the album line so the server checks the raw image for reuse.
        matchedLocalArt = true;
      }
    }
  } catch (e) {}
  // A stream can expose the previous song’s image. Wait for Now Playing.
  if (!trusted) {
    if (p.class === "urlTrack" && !matchedLocalArt) return;
    try {
      var src =
        'tell application "Music" to return raw data of artwork 1 of current track';
      data = $.NSAppleScript.alloc
        .initWithSource(src)
        .executeAndReturnError(null).data;
    } catch (e) {
      return;
    }
  }
  if (!data || !Number(data.length) || identity(p) !== identity(m.currentTrack.properties()))
    return;
  var id = p.persistentID || p.id || "";
  // An empty album tells the server this image already matched the song.
  var album = trusted ? "" : JSON.stringify([p.album || p.name]);
  var search = JSON.stringify([p.albumArtist || p.artist || "", p.album || p.name, ids.join()]);
  var header = id + "\n" + album + "\n" + search + "\n";
  var reply = $.NSMutableData.dataWithData($(header).dataUsingEncoding($.NSUTF8StringEncoding));
  reply.appendData(data);
  return reply;
}
