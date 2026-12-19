// Only numeric library track IDs enter the AppleScript.
function run(argv) {
  var id = argv[1];
  if (!/^[1-9][0-9]*$/.test(id) || !Application("Music").running()) return;
  ObjC.import("AppKit");
  var src = 'tell application "Music" to return raw data of artwork 1 of track id ' +
    id + ' of library playlist 1';
  var result = $.NSAppleScript.alloc.initWithSource(src).executeAndReturnError(null);
  if (!result || !result.data || !Number(result.data.length)) return;
  var image = $.NSImage.alloc.initWithData(result.data);
  if (!image || !image.isValid) return;
  var thumb = $.NSImage.alloc.initWithSize($.NSMakeSize(112,112));
  thumb.lockFocus;
  image.drawInRectFromRectOperationFraction($.NSMakeRect(0,0,112,112), $.NSZeroRect, 2, 1);
  thumb.unlockFocus;
  var bitmap = $.NSBitmapImageRep.imageRepWithData(thumb.TIFFRepresentation);
  var jpeg = bitmap.representationUsingTypeProperties(3, $({NSImageCompressionFactor:0.8}));
  $.NSFileHandle.fileHandleWithStandardOutput.writeData(jpeg);
}
