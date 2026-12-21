import { environment, getPreferenceValues } from "@raycast/api";
import { readFileSync } from "node:fs";
import { mkdir, readdir, rm, stat, writeFile } from "node:fs/promises";
import http from "node:http";
import https from "node:https";
import { join } from "node:path";

export interface Track {
  name: string | null;
  artist: string | null;
  album: string | null;
  number: number | null;
  duration: number | null;
}

export interface Playback {
  state: string;
  position: number | null;
  track: Track | null;
}

export interface NextUp {
  name: string;
  artist: string | null;
  source: "queue" | "playlist" | "repeat";
}

// One /events snapshot. Volume fields are missing when the Mac can't report them.
export interface Snapshot extends Playback {
  id?: string | null;
  shuffle?: boolean;
  repeat?: "off" | "all" | "one";
  nextUp?: NextUp | null;
  volume?: number;
  muted?: boolean;
  musicVolume?: number;
  musicMuted?: boolean;
  error?: string;
}

export interface Volume {
  volume: number;
  muted: boolean;
}

export interface LibraryTrack {
  id: number;
  name: string;
  artist: string;
  album: string;
  albumArtist: string;
  duration: number;
  disc: number;
  number: number;
}

export interface Playlist {
  id: number;
  name: string;
  smart: boolean;
  duration: number;
}

export interface Started {
  id: number;
  name: string;
  album?: string;
  tracks?: number;
}

interface Settings {
  base: URL;
  token?: string;
  ca?: Buffer;
}

export class PlayerError extends Error {
  constructor(
    message: string,
    readonly code?: string,
    readonly status?: number,
  ) {
    super(message);
    this.name = "PlayerError";
  }
}

function parseServerUrl(raw: string): URL | undefined {
  const address = raw.trim().replace(/\/+$/, "");
  try {
    return new URL(address + "/");
  } catch {
    return undefined;
  }
}

function settings(): Settings {
  const preferences = getPreferenceValues<Preferences>();
  const base = parseServerUrl(preferences.serverUrl);
  if (!base) {
    const address = preferences.serverUrl.trim().replace(/\/+$/, "");
    throw new PlayerError(`“${address}” isn't a valid server URL. Check the extension preferences.`);
  }
  return {
    base,
    token: preferences.token?.trim() || undefined,
    ca: preferences.caCertificate ? readFileSync(preferences.caCertificate) : undefined,
  };
}

export function serverUrl(): string | undefined {
  return parseServerUrl(getPreferenceValues<Preferences>().serverUrl)?.toString();
}

export function volumeStep(): number {
  return Number(getPreferenceValues<Preferences>().volumeStep) || 5;
}

// Node's https module accepts a private CA such as mkcert's, which fetch can't.
function send(path: string, method: "GET" | "POST", signal?: AbortSignal, timeout = 10_000) {
  const { base, token, ca } = settings();
  const url = new URL(path.replace(/^\//, ""), base);
  const client = url.protocol === "https:" ? https : http;
  return new Promise<http.IncomingMessage>((resolve, reject) => {
    const request = client.request(
      url,
      { method, ca, signal, timeout, headers: token ? { Authorization: `Bearer ${token}` } : {} },
      resolve,
    );
    request.on("timeout", () => request.destroy(new PlayerError("The player didn't respond in time.")));
    request.on("error", (error) => {
      if (error.name === "AbortError" || error instanceof PlayerError) reject(error);
      else reject(new PlayerError(`Can't reach the player at ${base.origin}: ${error.message}`));
    });
    request.end();
  });
}

async function readAll(response: http.IncomingMessage): Promise<Buffer> {
  const chunks: Buffer[] = [];
  for await (const chunk of response) chunks.push(chunk as Buffer);
  return Buffer.concat(chunks);
}

function failure(status: number, body: Buffer): PlayerError {
  if (status === 401)
    return new PlayerError("The player rejected the token. Check the extension preferences.", "unauthorized", 401);
  try {
    const error = JSON.parse(body.toString("utf8"));
    if (typeof error.error === "string") {
      const message = error.error.charAt(0).toUpperCase() + error.error.slice(1);
      return new PlayerError(message.endsWith(".") ? message : message + ".", error.code, status);
    }
  } catch {
    // Fall through to a generic message.
  }
  return new PlayerError(`The player returned HTTP ${status}.`, undefined, status);
}

export async function get<T>(path: string, signal?: AbortSignal): Promise<T> {
  return call<T>(path, "GET", signal);
}

// Every command that changes playback or volume uses POST.
export async function post<T>(path: string): Promise<T> {
  return call<T>(path, "POST");
}

async function call<T>(path: string, method: "GET" | "POST", signal?: AbortSignal): Promise<T> {
  const response = await send(path, method, signal);
  const body = await readAll(response);
  if (response.statusCode !== 200) throw failure(response.statusCode ?? 0, body);
  return JSON.parse(body.toString("utf8")) as T;
}

const extensions: Record<string, string> = {
  "image/jpeg": "jpg",
  "image/png": "png",
  "image/gif": "gif",
  "image/webp": "webp",
};

// Save the current cover once per track. `id` is the persistentID from /events,
// which makes the server refuse a cover that belongs to a different song.
export async function saveCover(id: string): Promise<string | undefined> {
  const folder = join(environment.supportPath, "covers");
  await mkdir(folder, { recursive: true });
  const safe = id.replace(/[^A-Za-z0-9]/g, "");
  const existing = (await readdir(folder)).find((file) => file.startsWith(safe + "."));
  if (existing) return join(folder, existing);
  const response = await send(`/artwork?id=${encodeURIComponent(id)}`, "GET");
  const body = await readAll(response);
  const extension = extensions[response.headers["content-type"] ?? ""];
  if (response.statusCode !== 200 || !extension) return undefined;
  const file = join(folder, `${safe}.${extension}`);
  await writeFile(file, body);
  await prune(folder);
  return file;
}

// Keep the most recent covers only.
async function prune(folder: string) {
  const files = await Promise.all(
    (await readdir(folder)).map(async (name) => ({ name, time: (await stat(join(folder, name))).mtimeMs })),
  );
  files.sort((a, b) => b.time - a.time);
  await Promise.all(files.slice(20).map((file) => rm(join(folder, file.name), { force: true })));
}

// Read /events and call `onSnapshot` for each server-sent event. Reconnects
// until `signal` aborts, reporting connection problems through `onError`.
export function subscribe(
  onSnapshot: (snapshot: Snapshot) => void,
  onError: (error: Error) => void,
  signal: AbortSignal,
) {
  async function connect() {
    while (!signal.aborted) {
      try {
        // Heartbeat comments keep the socket active between snapshots.
        const response = await send("/events", "GET", signal, 15_000);
        if (response.statusCode !== 200) throw failure(response.statusCode ?? 0, await readAll(response));
        response.setEncoding("utf8");
        let pending = "";
        for await (const chunk of response) {
          pending += chunk;
          const frames = pending.split(/\r?\n\r?\n/);
          pending = frames.pop() ?? "";
          for (const frame of frames) {
            if (!frame.startsWith("data:")) continue;
            const snapshot = JSON.parse(frame.slice(5)) as Snapshot;
            if (snapshot.error) onError(new PlayerError("Music is unavailable on the Mac."));
            else onSnapshot(snapshot);
          }
        }
      } catch (error) {
        if (signal.aborted) return;
        onError(error as Error);
        if ((error as PlayerError).status === 401) return;
      }
      await new Promise((resolve) => setTimeout(resolve, 2000));
    }
  }
  void connect();
}
