import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import http from "node:http";
import { registerHooks } from "node:module";
import { after, before, describe, it } from "node:test";
import { fileURLToPath } from "node:url";
import ts from "typescript";

const mockPreferences = {
  serverUrl: "http://127.0.0.1:8888",
  token: "",
  caCertificate: "",
  volumeStep: "5",
};

globalThis.__raycastMock = {
  getPreferenceValues: () => ({ ...mockPreferences }),
  environment: { supportPath: "/tmp/raycast-player-test" },
};

registerHooks({
  resolve(specifier, context, nextResolve) {
    if (specifier === "@raycast/api") {
      return { url: "raycast-mock:api", shortCircuit: true };
    }
    return nextResolve(specifier, context);
  },
  load(url, context, nextLoad) {
    if (url === "raycast-mock:api") {
      return {
        format: "module",
        shortCircuit: true,
        source: `
          export function getPreferenceValues() {
            return globalThis.__raycastMock.getPreferenceValues();
          }
          export const environment = globalThis.__raycastMock.environment;
        `,
      };
    }
    if (url.endsWith(".ts")) {
      const source = readFileSync(fileURLToPath(url), "utf8");
      const { outputText } = ts.transpileModule(source, {
        compilerOptions: {
          module: ts.ModuleKind.ESNext,
          target: ts.ScriptTarget.ES2023,
        },
      });
      return { format: "module", shortCircuit: true, source: outputText };
    }
    return nextLoad(url, context);
  },
});

const { PlayerError, get, post, serverUrl, subscribe } = await import("../src/api.ts");

function setPrefs(overrides) {
  Object.assign(mockPreferences, {
    serverUrl: "http://127.0.0.1:8888",
    token: "",
    caCertificate: "",
    volumeStep: "5",
    ...overrides,
  });
}

describe("serverUrl()", () => {
  it("returns normalized URL for a valid serverUrl", () => {
    setPrefs({ serverUrl: "  http://mac-mini.local:8888///  " });
    assert.equal(serverUrl(), "http://mac-mini.local:8888/");
  });

  it("returns undefined for invalid or empty serverUrl without throwing", () => {
    setPrefs({ serverUrl: "not a valid url" });
    assert.equal(serverUrl(), undefined);

    setPrefs({ serverUrl: "   " });
    assert.equal(serverUrl(), undefined);
  });

  it("does not read caCertificate file", () => {
    setPrefs({
      serverUrl: "https://mac-mini.local:8888",
      caCertificate: "/nonexistent/path/to/rootCA.pem",
    });
    assert.equal(serverUrl(), "https://mac-mini.local:8888/");
  });
});

describe("get() and post()", () => {
  let server;
  let baseUrl;
  let handler;

  before(async () => {
    server = http.createServer((req, res) => handler(req, res));
    await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
    const { port } = server.address();
    baseUrl = `http://127.0.0.1:${port}`;
  });

  after(async () => {
    server.closeAllConnections();
    await new Promise((resolve) => server.close(resolve));
  });

  it("sends GET with Authorization header and parses JSON", async () => {
    let seenMethod;
    let seenUrl;
    let seenAuth;
    handler = (req, res) => {
      seenMethod = req.method;
      seenUrl = req.url;
      seenAuth = req.headers.authorization;
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ state: "playing", position: 42, track: null }));
    };

    setPrefs({ serverUrl: baseUrl, token: "secret-token" });
    const result = await get("/now");

    assert.equal(seenMethod, "GET");
    assert.equal(seenUrl, "/now");
    assert.equal(seenAuth, "Bearer secret-token");
    assert.deepEqual(result, { state: "playing", position: 42, track: null });
  });

  it("sends POST and parses JSON", async () => {
    let seenMethod;
    let seenUrl;
    handler = (req, res) => {
      seenMethod = req.method;
      seenUrl = req.url;
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ shuffle: true }));
    };

    setPrefs({ serverUrl: baseUrl });
    const result = await post("/shuffle");

    assert.equal(seenMethod, "POST");
    assert.equal(seenUrl, "/shuffle");
    assert.deepEqual(result, { shuffle: true });
  });

  it("throws PlayerError with formatted JSON error message, code, and status", async () => {
    handler = (_req, res) => {
      res.writeHead(500, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: "music is not running", code: "no_music" }));
    };

    setPrefs({ serverUrl: baseUrl });
    await assert.rejects(
      () => get("/now"),
      (err) => {
        assert.ok(err instanceof PlayerError);
        assert.equal(err.message, "Music is not running.");
        assert.equal(err.code, "no_music");
        assert.equal(err.status, 500);
        return true;
      },
    );
  });

  it("throws PlayerError with unauthorized code on HTTP 401", async () => {
    handler = (_req, res) => {
      res.writeHead(401, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: "bad token" }));
    };

    setPrefs({ serverUrl: baseUrl, token: "wrong" });
    await assert.rejects(
      () => post("/toggle"),
      (err) => {
        assert.ok(err instanceof PlayerError);
        assert.equal(err.code, "unauthorized");
        assert.equal(err.status, 401);
        assert.match(err.message, /rejected the token/i);
        return true;
      },
    );
  });

  it("falls back to HTTP status message on non-JSON error body", async () => {
    handler = (_req, res) => {
      res.writeHead(502, { "Content-Type": "text/plain" });
      res.end("Bad Gateway");
    };

    setPrefs({ serverUrl: baseUrl });
    await assert.rejects(
      () => get("/now"),
      (err) => {
        assert.ok(err instanceof PlayerError);
        assert.equal(err.message, "The player returned HTTP 502.");
        assert.equal(err.status, 502);
        return true;
      },
    );
  });
});

describe("subscribe()", () => {
  let server;
  let baseUrl;
  let handler;

  before(async () => {
    server = http.createServer((req, res) => handler(req, res));
    await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
    const { port } = server.address();
    baseUrl = `http://127.0.0.1:${port}`;
  });

  after(async () => {
    server.closeAllConnections();
    await new Promise((resolve) => server.close(resolve));
  });

  it("parses SSE frames split across chunks and ignores non-data frames", async () => {
    handler = (_req, res) => {
      res.writeHead(200, { "Content-Type": "text/event-stream" });
      res.write(": keepalive\n\n");
      res.write('data: {"state":"play');
      setTimeout(() => {
        res.write('ing","position":10,"track":null}\n\ndata: {"state":"paused","position":15,"track":null}\n\n');
      }, 20);
    };

    setPrefs({ serverUrl: baseUrl });
    const controller = new AbortController();
    const snapshots = [];
    const errors = [];

    await new Promise((resolve) => {
      subscribe(
        (snapshot) => {
          snapshots.push(snapshot);
          if (snapshots.length === 2) {
            controller.abort();
            resolve();
          }
        },
        (err) => errors.push(err),
        controller.signal,
      );
    });

    assert.equal(errors.length, 0);
    assert.deepEqual(snapshots, [
      { state: "playing", position: 10, track: null },
      { state: "paused", position: 15, track: null },
    ]);
  });

  it("reports SSE error frames via onError without calling onSnapshot", async () => {
    handler = (_req, res) => {
      res.writeHead(200, { "Content-Type": "text/event-stream" });
      res.write('data: {"state":"stopped","position":null,"track":null,"error":"apple_script"}\n\n');
    };

    setPrefs({ serverUrl: baseUrl });
    const controller = new AbortController();
    const snapshots = [];
    const errors = [];

    await new Promise((resolve) => {
      subscribe(
        (snapshot) => snapshots.push(snapshot),
        (err) => {
          errors.push(err);
          controller.abort();
          resolve();
        },
        controller.signal,
      );
    });

    assert.equal(snapshots.length, 0);
    assert.equal(errors.length, 1);
    assert.ok(errors[0] instanceof PlayerError);
    assert.equal(errors[0].message, "Music is unavailable on the Mac.");
  });

  it("stops reconnecting when /events returns 401", async () => {
    let requests = 0;
    handler = (_req, res) => {
      requests += 1;
      res.writeHead(401, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: "unauthorized" }));
    };

    setPrefs({ serverUrl: baseUrl, token: "bad" });
    const controller = new AbortController();
    const errors = [];

    await new Promise((resolve) => {
      subscribe(
        () => {},
        (err) => {
          errors.push(err);
          resolve();
        },
        controller.signal,
      );
    });

    // Wait past the 2000ms reconnect delay to verify subscribe() does not retry.
    await new Promise((resolve) => setTimeout(resolve, 2200));
    controller.abort();

    assert.equal(requests, 1);
    assert.equal(errors.length, 1);
    assert.ok(errors[0] instanceof PlayerError);
    assert.equal(errors[0].status, 401);
    assert.equal(errors[0].code, "unauthorized");
  });
});
