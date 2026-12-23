// Load a page from the player in headless Chrome, optionally run JavaScript in
// it, and save a screenshot. Commands (POST) are logged and become harmless reads,
// so clicking a control never changes playback.
// Usage: node page.mjs URL WIDTHxHEIGHT OUT.png [JAVASCRIPT]
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";

const [url, size, out, script] = process.argv.slice(2);
const [width, height] = (size ?? "").split("x").map(Number);
if (!out || !width || !height) {
  console.error("Usage: node page.mjs URL WIDTHxHEIGHT OUT.png [JAVASCRIPT]");
  process.exit(2);
}
const profile = mkdtempSync(join(tmpdir(), "player-verify-"));
const chrome = spawn(
  process.env.CHROME ?? "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
  ["--headless=new", "--remote-debugging-port=0", "--no-first-run", "--mute-audio",
    "--ignore-certificate-errors", "--user-data-dir=" + profile, "about:blank"],
  { stdio: ["ignore", "ignore", "pipe"] },
);
const exited = new Promise((resolve) => chrome.once("close", resolve));
let failed = false;
try {
  const browser = await new Promise((resolve, reject) => {
    let log = "";
    chrome.once("error", reject);
    chrome.once("exit", () => reject(Error("Chrome exited: " + log)));
    chrome.stderr.on("data", (data) => {
      log += data;
      const found = log.match(/DevTools listening on (ws:\S+)/);
      if (found) resolve(found[1]);
    });
  });
  const tabs = await (await fetch("http://" + new URL(browser).host + "/json")).json();
  const socket = new WebSocket(tabs.find((tab) => tab.type === "page").webSocketDebuggerUrl);
  await new Promise((resolve, reject) => { socket.onopen = resolve; socket.onerror = reject; });

  let id = 0;
  const waiting = new Map();
  const send = (method, params = {}) => new Promise((resolve, reject) => {
    waiting.set(++id, { resolve, reject });
    socket.send(JSON.stringify({ id, method, params }));
  });
  const problem = (text) => { failed = true; console.log("ERROR " + text); };
  socket.onmessage = ({ data }) => {
    const { id, result, error, method, params } = JSON.parse(data);
    if (id) {
      const call = waiting.get(id);
      waiting.delete(id);
      return error ? call.reject(Error(error.message)) : call.resolve(result);
    }
    if (method === "Runtime.exceptionThrown")
      problem(params.exceptionDetails.exception?.description ?? params.exceptionDetails.text);
    if (method === "Runtime.consoleAPICalled" && params.type === "error")
      problem(params.args.map((arg) => arg.value ?? arg.description).join(" "));
    if (method === "Fetch.requestPaused") {
      const { requestId, request } = params;
      if (request.method === "GET") return void send("Fetch.continueRequest", { requestId });
      const { pathname, search } = new URL(request.url);
      console.log("BLOCKED " + request.method + " " + pathname + search);
      // Answer with the current state, so the page renders as if nothing changed.
      const read = /^\/(mute|volume)/.test(pathname) ? "/volume" : "/now";
      void send("Fetch.continueRequest", { requestId, method: "GET", url: new URL(read, request.url).href });
    }
  };
  await send("Runtime.enable");
  await send("Page.enable");
  await send("Fetch.enable");
  await send("Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: 1, mobile: false });
  const { errorText } = await send("Page.navigate", { url });
  if (errorText) throw Error(errorText + " " + url);
  await sleep(4000); // first snapshot and cover
  if (script) {
    const { result, exceptionDetails } = await send("Runtime.evaluate",
      { expression: script, awaitPromise: true, returnByValue: true, userGesture: true });
    if (exceptionDetails) problem(exceptionDetails.exception?.description ?? exceptionDetails.text);
    else if (result.value !== undefined) console.log("RESULT " + JSON.stringify(result.value));
    await sleep(1000); // let transitions settle
  }
  const { data } = await send("Page.captureScreenshot", { format: "png" });
  writeFileSync(out, Buffer.from(data, "base64"));
  console.log("Saved " + out);
} catch (error) {
  failed = true;
  console.error(error.message);
} finally {
  chrome.kill();
  await exited;
  rmSync(profile, { recursive: true, force: true, maxRetries: 5 });
}
process.exit(failed ? 1 : 0);
