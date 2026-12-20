import { Action, ActionPanel, Color, Detail, Icon, Keyboard, showToast, Toast } from "@raycast/api";
import { useEffect, useRef, useState } from "react";
import { pathToFileURL } from "node:url";
import { post, saveCover, serverUrl, Snapshot, subscribe } from "./api";
import { clock, Control, controls } from "./shared";

const shortcuts: Record<Control, Keyboard.Shortcut> = {
  toggle: { modifiers: ["cmd"], key: "p" },
  next: { modifiers: ["cmd"], key: "arrowRight" },
  previous: { modifiers: ["cmd"], key: "arrowLeft" },
  volumeUp: { modifiers: ["cmd"], key: "arrowUp" },
  volumeDown: { modifiers: ["cmd"], key: "arrowDown" },
  mute: { modifiers: ["cmd", "shift"], key: "m" },
};

const icons: Record<Control, Icon> = {
  toggle: Icon.Play,
  next: Icon.Forward,
  previous: Icon.Rewind,
  volumeUp: Icon.SpeakerUp,
  volumeDown: Icon.SpeakerDown,
  mute: Icon.SpeakerOff,
};

// Live view of the Mac's player: the cover, song details, and controls.
// It follows /events, so it updates as soon as Music changes.
export default function Command() {
  const [snapshot, setSnapshot] = useState<Snapshot>();
  const [received, setReceived] = useState(Date.now());
  const [cover, setCover] = useState<string>();
  const [error, setError] = useState<Error>();
  const [, setTick] = useState(0);
  const coverFor = useRef<string | null>(null);

  useEffect(() => {
    const controller = new AbortController();
    subscribe(
      (next) => {
        setSnapshot(next);
        setReceived(Date.now());
        setError(undefined);
      },
      setError,
      controller.signal,
    );
    return () => controller.abort();
  }, []);

  // Advance the position between snapshots, like the web player does.
  useEffect(() => {
    if (snapshot?.state !== "playing") return;
    const timer = setInterval(() => setTick((tick) => tick + 1), 1000);
    return () => clearInterval(timer);
  }, [snapshot?.state]);

  useEffect(() => {
    const id = snapshot?.id ?? null;
    if (id === coverFor.current) return;
    coverFor.current = id;
    setCover(undefined);
    if (!id) return;
    // A stream's cover can arrive a few seconds after its metadata.
    let attempt = 0;
    let timer: NodeJS.Timeout | undefined;
    const load = () =>
      saveCover(id)
        .then((file) => {
          if (coverFor.current !== id) return;
          if (file) setCover(file);
          else if (++attempt < 4) timer = setTimeout(load, 2000 * attempt);
        })
        .catch(() => undefined);
    load();
    return () => clearTimeout(timer);
  }, [snapshot?.id]);

  async function run(control: Control) {
    try {
      const result = await controls[control].run();
      await showToast({ style: Toast.Style.Success, title: result });
    } catch (failure) {
      await showToast({ style: Toast.Style.Failure, title: "Player", message: (failure as Error).message });
    }
  }

  async function toggleMode(path: "/shuffle" | "/repeat") {
    try {
      const result = await post<Pick<Snapshot, "shuffle" | "repeat">>(path);
      setSnapshot((current) => current && { ...current, ...result });
      const title =
        result.shuffle !== undefined ? `Shuffle ${result.shuffle ? "on" : "off"}` : `Repeat ${result.repeat}`;
      await showToast({ style: Toast.Style.Success, title });
    } catch (failure) {
      await showToast({ style: Toast.Style.Failure, title: "Player", message: (failure as Error).message });
    }
  }

  const webUrl = serverUrl();
  const track = snapshot?.track;
  const playing = snapshot?.state === "playing";
  const elapsed =
    snapshot?.position == null
      ? null
      : Math.min(track?.duration ?? Infinity, snapshot.position + (playing ? (Date.now() - received) / 1000 : 0));

  let markdown: string;
  if (error && !snapshot) {
    markdown = `## Can't reach the player\n\n${error.message}\n\nCheck the server URL and token in the extension preferences.`;
  } else if (!snapshot) {
    markdown = "";
  } else if (!track?.name) {
    markdown = `## Nothing playing\n\nPress **⌘P** to play, or choose a song in Music.`;
  } else {
    const art = cover
      ? `![Cover](${pathToFileURL(cover).href}?raycast-width=320&raycast-height=320)`
      : "![Cover](icon.png?raycast-width=320&raycast-height=320)";
    markdown = `${art}\n\n## ${escape(track.name)}\n\n${escape(track.artist ?? "Unknown artist")}`;
  }

  return (
    <Detail
      isLoading={!snapshot && !error}
      navigationTitle={track?.name ? `${playing ? "▶︎" : "⏸"} ${track.name}` : "Now Playing"}
      markdown={markdown}
      metadata={snapshot && track?.name ? <Metadata snapshot={snapshot} elapsed={elapsed} /> : undefined}
      actions={
        <ActionPanel>
          <ActionPanel.Section>
            <Action
              title={playing ? "Pause" : "Play"}
              icon={playing ? Icon.Pause : Icon.Play}
              shortcut={shortcuts.toggle}
              onAction={() => run("toggle")}
            />
            {(["next", "previous"] as Control[]).map((control) => (
              <Action
                key={control}
                title={controls[control].title}
                icon={icons[control]}
                shortcut={shortcuts[control]}
                onAction={() => run(control)}
              />
            ))}
          </ActionPanel.Section>
          <ActionPanel.Section title="Volume">
            {(["volumeUp", "volumeDown", "mute"] as Control[]).map((control) => (
              <Action
                key={control}
                title={controls[control].title}
                icon={icons[control]}
                shortcut={shortcuts[control]}
                onAction={() => run(control)}
              />
            ))}
          </ActionPanel.Section>
          <ActionPanel.Section>
            <Action
              title="Toggle Shuffle"
              icon={Icon.Shuffle}
              shortcut={{ modifiers: ["opt"], key: "s" }}
              onAction={() => toggleMode("/shuffle")}
            />
            <Action
              title="Cycle Repeat"
              icon={Icon.Repeat}
              shortcut={{ modifiers: ["opt"], key: "r" }}
              onAction={() => toggleMode("/repeat")}
            />
            {webUrl ? <Action.OpenInBrowser title="Open Web Player" url={webUrl} /> : null}
          </ActionPanel.Section>
        </ActionPanel>
      }
    />
  );
}

function Metadata({ snapshot, elapsed }: { snapshot: Snapshot; elapsed: number | null }) {
  const track = snapshot.track;
  const state = snapshot.state.charAt(0).toUpperCase() + snapshot.state.slice(1);
  const color = snapshot.state === "playing" ? Color.Green : Color.SecondaryText;
  return (
    <Detail.Metadata>
      {track?.album ? <Detail.Metadata.Label title="Album" text={track.album} /> : null}
      {track?.number ? <Detail.Metadata.Label title="Track" text={String(track.number)} /> : null}
      <Detail.Metadata.TagList title="Status">
        <Detail.Metadata.TagList.Item text={state} color={color} />
        {snapshot.shuffle ? <Detail.Metadata.TagList.Item text="Shuffle" /> : null}
        {snapshot.repeat && snapshot.repeat !== "off" ? (
          <Detail.Metadata.TagList.Item text={snapshot.repeat === "one" ? "Repeat One" : "Repeat"} />
        ) : null}
      </Detail.Metadata.TagList>
      <Detail.Metadata.Label title="Time" text={`${clock(elapsed)} / ${clock(track?.duration)}`} />
      {typeof snapshot.volume === "number" ? (
        <Detail.Metadata.Label
          title="Mac Volume"
          text={snapshot.muted ? `Muted (${snapshot.volume}%)` : `${snapshot.volume}%`}
          icon={snapshot.muted ? Icon.SpeakerOff : Icon.SpeakerOn}
        />
      ) : null}
      {typeof snapshot.musicVolume === "number" ? (
        <Detail.Metadata.Label
          title="Music Volume"
          text={snapshot.musicMuted ? `Muted (${snapshot.musicVolume}%)` : `${snapshot.musicVolume}%`}
          icon={snapshot.musicMuted ? Icon.SpeakerOff : Icon.SpeakerOn}
        />
      ) : null}
      {snapshot.nextUp ? (
        <>
          <Detail.Metadata.Separator />
          <Detail.Metadata.Label
            title={snapshot.nextUp.source === "playlist" ? "Next Up (Playlist Order)" : "Next Up"}
            text={[snapshot.nextUp.name, snapshot.nextUp.artist].filter(Boolean).join(" — ")}
          />
        </>
      ) : null}
    </Detail.Metadata>
  );
}

// Song titles are plain text, not Markdown.
function escape(text: string): string {
  return text.replace(/([\\`*_{}[\]()#+\-.!|<>])/g, "\\$1");
}
