import { Icon, launchCommand, LaunchType, MenuBarExtra, open, showHUD } from "@raycast/api";
import { useEffect, useState } from "react";
import { get, Playback, post, serverUrl, Snapshot } from "./api";
import { runControl } from "./shared";

function shorten(text: string, length = 32): string {
  return text.length > length ? text.slice(0, length - 1).trimEnd() + "…" : text;
}

// Raycast refreshes this command every 30 seconds and after each action.
export default function Command() {
  const [playback, setPlayback] = useState<Playback>();
  const [error, setError] = useState<Error>();
  const [loading, setLoading] = useState(true);

  useEffect(() => {
    get<Playback>("/now")
      .then(setPlayback)
      .catch(setError)
      .finally(() => setLoading(false));
  }, []);

  async function toggleShuffle() {
    try {
      const result = await post<Pick<Snapshot, "shuffle">>("/shuffle");
      await showHUD(`Shuffle ${result.shuffle ? "on" : "off"}`);
    } catch (failure) {
      await showHUD(`⚠️ ${(failure as Error).message}`);
    }
  }

  const webUrl = serverUrl();
  const track = playback?.track;
  const playing = playback?.state === "playing";
  const title = track?.name ? shorten([track.name, track.artist].filter(Boolean).join(" — ")) : undefined;

  return (
    <MenuBarExtra
      icon={error ? Icon.Warning : playing ? Icon.Music : Icon.Pause}
      title={title}
      tooltip={error ? error.message : (title ?? "Player")}
      isLoading={loading}
    >
      {error ? <MenuBarExtra.Item title="Can't reach the player" subtitle={error.message} /> : null}
      {track?.name ? (
        <MenuBarExtra.Section title={playing ? "Now Playing" : "Paused"}>
          <MenuBarExtra.Item title={track.name} icon={Icon.Music} onAction={openNowPlaying} />
          {track.artist ? (
            <MenuBarExtra.Item title={track.artist} icon={Icon.Person} onAction={openNowPlaying} />
          ) : null}
          {track.album ? <MenuBarExtra.Item title={track.album} icon={Icon.Cd} onAction={openNowPlaying} /> : null}
        </MenuBarExtra.Section>
      ) : null}
      <MenuBarExtra.Section>
        <MenuBarExtra.Item
          title={playing ? "Pause" : "Play"}
          icon={playing ? Icon.Pause : Icon.Play}
          onAction={() => runControl("toggle")}
        />
        <MenuBarExtra.Item title="Next Track" icon={Icon.Forward} onAction={() => runControl("next")} />
        <MenuBarExtra.Item title="Previous Track" icon={Icon.Rewind} onAction={() => runControl("previous")} />
      </MenuBarExtra.Section>
      <MenuBarExtra.Section>
        <MenuBarExtra.Item title="Raise Volume" icon={Icon.SpeakerUp} onAction={() => runControl("volumeUp")} />
        <MenuBarExtra.Item title="Lower Volume" icon={Icon.SpeakerDown} onAction={() => runControl("volumeDown")} />
        <MenuBarExtra.Item title="Mute or Unmute" icon={Icon.SpeakerOff} onAction={() => runControl("mute")} />
      </MenuBarExtra.Section>
      <MenuBarExtra.Section>
        <MenuBarExtra.Item title="Open Now Playing" icon={Icon.AppWindow} onAction={openNowPlaying} />
        {webUrl ? <MenuBarExtra.Item title="Open Web Player" icon={Icon.Globe} onAction={() => open(webUrl)} /> : null}
        <MenuBarExtra.Item title="Shuffle" icon={Icon.Shuffle} onAction={toggleShuffle} />
      </MenuBarExtra.Section>
    </MenuBarExtra>
  );
}

function openNowPlaying() {
  return launchCommand({ name: "now-playing", type: LaunchType.UserInitiated });
}
