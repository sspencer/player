function run() {
  var m = Application("Music");
  if (!m.running()) return;
  function identity(p) {
    return JSON.stringify([p.persistentID || p.id, p.name, p.artist, p.album]);
  }
  var p = m.currentTrack.properties();
  ObjC.import("AppKit");
  var data = null,
    trusted = false;
  try {
    $.NSBundle.bundleWithPath(
      "/System/Library/PrivateFrameworks/MediaRemote.framework",
    ).load;
    var info = $.NSClassFromString("MRNowPlayingRequest").localNowPlayingItem
      .nowPlayingInfo;
    function get(k) {
      return ObjC.unwrap(info.objectForKey("kMRMediaRemoteNowPlayingInfo" + k));
    }
    var url = $.NSURL.URLWithString(get("ArtworkIdentifier"));
    if (
      get("Title") === p.name &&
      get("Artist") === p.artist &&
      url.scheme.js === "https" &&
      url.host.js.endsWith(".mzstatic.com")
    )
      data = $.NSURLConnection.sendSynchronousRequestReturningResponseError(
        $.NSURLRequest.requestWithURLCachePolicyTimeoutInterval(url, 0, 2),
        null,
        null,
      );
    trusted = !!(data && data.length);
  } catch (e) {}
  // A stream can expose the previous song’s image. Wait for Now Playing.
  if (!trusted) {
    if (p.class === "urlTrack") return;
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
  if (!data.length || identity(p) !== identity(m.currentTrack.properties()))
    return;
  var id = p.persistentID || p.id || "";
  // An empty album tells the server this image already matched the song.
  var album = trusted ? "" : JSON.stringify([p.album || p.name]);
  var header = id + "\n" + album + "\n";
  var out = $.NSFileHandle.fileHandleWithStandardOutput;
  out.writeData($(header).dataUsingEncoding($.NSUTF8StringEncoding));
  out.writeData(data);
}
