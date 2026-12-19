// System output volume and mute. Standard Additions run in this process,
// so these commands never send Apple Events to Music.
function run(argv) {
  var app = Application.currentApplication();
  app.includeStandardAdditions = true;
  var action = argv[0], amount = Number(argv[1]);
  var settings = app.getVolumeSettings();
  // Some outputs, such as HDMI displays, have no adjustable volume.
  if (typeof settings.outputVolume !== "number") throw Error("No output volume");
  if (action === "volume/up" || action === "volume/down") {
    var level = settings.outputVolume + (action === "volume/down" ? -amount : amount);
    app.setVolume(null, {outputVolume: Math.max(0, Math.min(100, level))});
  } else if (action === "volume/set") {
    app.setVolume(null, {outputVolume: amount});
  } else if (action === "mute") {
    app.setVolume(null, {outputMuted: !settings.outputMuted});
  }
  settings = app.getVolumeSettings();
  if (typeof settings.outputVolume !== "number") throw Error("No output volume");
  return JSON.stringify({volume: Math.round(settings.outputVolume), muted: !!settings.outputMuted});
}
