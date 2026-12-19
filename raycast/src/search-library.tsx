import { Action, ActionPanel, Icon, Keyboard, List, showHUD, showToast, Toast } from "@raycast/api";
import { useEffect, useState } from "react";
import { get, LibraryTrack, post, Started } from "./api";
import { clock } from "./shared";

// The server searches song titles, artists, albums, and album artists,
// ignoring case and accents.
export default function Command() {
  const [text, setText] = useState("");
  const [tracks, setTracks] = useState<LibraryTrack[]>([]);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<Error>();

  useEffect(() => {
    const query = text.trim();
    setError(undefined);
    if (!query) {
      setTracks([]);
      setLoading(false);
      return;
    }
    const controller = new AbortController();
    setLoading(true);
    get<{ tracks: LibraryTrack[] }>(`/search?q=${encodeURIComponent(query.slice(0, 200))}`, controller.signal)
      .then((result) => setTracks(result.tracks.slice(0, 200)))
      .catch((failure: Error) => {
        if (!controller.signal.aborted) setError(failure);
      })
      .finally(() => {
        if (!controller.signal.aborted) setLoading(false);
      });
    return () => controller.abort();
  }, [text]);

  return (
    <List
      isLoading={loading}
      filtering={false}
      throttle
      onSearchTextChange={setText}
      searchBarPlaceholder="Songs, albums, and artists"
    >
      {error ? (
        <List.EmptyView icon={Icon.Warning} title="Couldn't search Music" description={error.message} />
      ) : !text.trim() ? (
        <List.EmptyView icon={Icon.MagnifyingGlass} title="Search the Music library on your Mac" />
      ) : (
        <List.EmptyView icon={Icon.Music} title={loading ? "Searching…" : "No matches"} />
      )}
      {tracks.map((track) => (
        <SongItem key={track.id} track={track} inAlbum={false} />
      ))}
    </List>
  );
}

function SongItem({ track, inAlbum }: { track: LibraryTrack; inAlbum: boolean }) {
  const playSong = <Action title="Play Song" icon={Icon.Play} onAction={() => start(`/track/play?id=${track.id}`)} />;
  const playAlbum = track.album ? (
    <Action title="Play Album from This Song" icon={Icon.List} onAction={() => start(`/album/play?id=${track.id}`)} />
  ) : null;
  return (
    <List.Item
      icon={Icon.Music}
      title={inAlbum && track.number ? `${track.number}. ${track.name}` : track.name}
      subtitle={inAlbum ? track.artist : [track.artist, track.album].filter(Boolean).join(" · ")}
      accessories={[{ text: clock(track.duration) }]}
      actions={
        <ActionPanel>
          {inAlbum ? (
            <>
              {playAlbum}
              {playSong}
            </>
          ) : (
            <>
              {playSong}
              {playAlbum}
            </>
          )}
          {!inAlbum && track.album ? (
            <Action.Push
              title="Show Album"
              icon={Icon.AppWindowList}
              shortcut={Keyboard.Shortcut.Common.Open}
              target={<Album track={track} />}
            />
          ) : null}
        </ActionPanel>
      }
    />
  );
}

function Album({ track }: { track: LibraryTrack }) {
  const [tracks, setTracks] = useState<LibraryTrack[]>();
  const [error, setError] = useState<Error>();
  useEffect(() => {
    const controller = new AbortController();
    get<{ tracks: LibraryTrack[] }>(`/search?album=${track.id}`, controller.signal)
      .then((result) => setTracks(result.tracks.sort((a, b) => a.disc - b.disc || a.number - b.number)))
      .catch((failure: Error) => {
        if (!controller.signal.aborted) setError(failure);
      });
    return () => controller.abort();
  }, [track.id]);
  return (
    <List isLoading={!tracks && !error} navigationTitle={track.album}>
      {error ? (
        <List.EmptyView icon={Icon.Warning} title="Couldn't load the album" description={error.message} />
      ) : null}
      <List.Section title={track.album} subtitle={track.albumArtist}>
        {tracks?.map((song) => (
          <SongItem key={song.id} track={song} inAlbum />
        ))}
      </List.Section>
    </List>
  );
}

async function start(path: string) {
  const toast = await showToast({ style: Toast.Style.Animated, title: "Starting…" });
  try {
    const result = await post<Started>(path);
    await showHUD(`▶︎ ${result.name}${result.album ? ` — ${result.album}` : ""}`);
  } catch (failure) {
    toast.style = Toast.Style.Failure;
    toast.title = "Couldn't start playback";
    toast.message = (failure as Error).message;
  }
}
