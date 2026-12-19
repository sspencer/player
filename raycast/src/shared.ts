import { showHUD } from "@raycast/api";
import { Playback, post, Volume, volumeStep } from "./api";

export function clock(seconds: number | null | undefined): string {
  if (seconds == null || !Number.isFinite(seconds)) return "–:––";
  const whole = Math.max(0, Math.floor(seconds));
  const hours = Math.floor(whole / 3600);
  const minutes = Math.floor((whole % 3600) / 60);
  const rest = String(whole % 60).padStart(2, "0");
  return hours ? `${hours}:${String(minutes).padStart(2, "0")}:${rest}` : `${minutes}:${rest}`;
}

export function describe(playback: Playback): string {
  const track = playback.track;
  if (!track?.name) return playback.state === "stopped" ? "Stopped" : "Nothing playing";
  return [track.name, track.artist].filter(Boolean).join(" — ");
}

export function describeVolume(result: Volume): string {
  return result.muted ? `Muted (${result.volume}%)` : `Volume ${result.volume}%`;
}

// Each control maps to one endpoint and a short confirmation.
export const controls = {
  toggle: {
    title: "Play or Pause",
    run: async () => {
      const playback = await post<Playback>("/toggle");
      return `${playback.state === "playing" ? "▶︎" : "⏸"} ${describe(playback)}`;
    },
  },
  next: {
    title: "Next Track",
    run: async () => `⏭ ${describe(await post<Playback>("/next"))}`,
  },
  previous: {
    title: "Previous Track",
    run: async () => `⏮ ${describe(await post<Playback>("/previous"))}`,
  },
  volumeUp: {
    title: "Raise Volume",
    run: async () => describeVolume(await post<Volume>(`/volume/up?amount=${volumeStep()}`)),
  },
  volumeDown: {
    title: "Lower Volume",
    run: async () => describeVolume(await post<Volume>(`/volume/down?amount=${volumeStep()}`)),
  },
  mute: {
    title: "Mute or Unmute",
    run: async () => describeVolume(await post<Volume>("/mute")),
  },
};

export type Control = keyof typeof controls;

// No-view commands report through the HUD, including failures.
export async function runControl(control: Control) {
  try {
    await showHUD(await controls[control].run());
  } catch (error) {
    await showHUD(`⚠️ ${(error as Error).message}`);
  }
}
