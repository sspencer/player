// A long-lived osascript process that answers one request at a time.
// Music.m prepends a `handlers` table built from the other scripts. Each
// request is one line: handler, action, and value separated by tabs. Each
// reply is "ok LENGTH" or "error 0" on its own line, followed by LENGTH
// bytes: UTF-8 when the handler returns a string, or the NSData it returns.
// The process exits when the server closes its input.
//
// Import frameworks here, never in a handler. Repeating ObjC.import("AppKit")
// costs about 20 ms and leaks several megabytes on every call.
ObjC.import("Foundation");
ObjC.import("AppKit");

function run() {
  var input = $.NSFileHandle.fileHandleWithStandardInput;
  var output = $.NSFileHandle.fileHandleWithStandardOutput;
  function bytes(text) {
    return $(text).dataUsingEncoding($.NSUTF8StringEncoding);
  }
  var pending = "";
  while (true) {
    var newline = pending.indexOf("\n");
    if (newline < 0) {
      var chunk = input.availableData;
      // The bridge reports NSData lengths as strings.
      if (Number(chunk.length) === 0) return;
      pending += $.NSString.alloc.initWithDataEncoding(chunk, $.NSUTF8StringEncoding).js;
      continue;
    }
    var fields = pending.slice(0, newline).split("\t");
    pending = pending.slice(newline + 1);
    var reply = null;
    try {
      var handler = handlers[fields[0]];
      if (handler) reply = handler(fields.slice(1));
    } catch (e) {}
    var data = typeof reply === "string" ? bytes(reply) :
      reply && Number(reply.length) ? reply : null;
    output.writeData(bytes((data ? "ok " + data.length : "error 0") + "\n"));
    if (data) output.writeData(data);
  }
}
