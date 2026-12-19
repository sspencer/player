import { Action, ActionPanel, Icon, List, showHUD, showToast, Toast } from "@raycast/api";
import { useEffect, useState } from "react";
import { get, Playlist, post, Started } from "./api";

function length(seconds: number): string {
  const minutes = Math.ceil(seconds / 60);
  if (!(minutes > 0)) return "";
  return minutes >= 60 ? `${Math.floor(minutes / 60)}h ${minutes % 60}m` : `${minutes} min`;
}

// Music's playlist IDs can change between sessions, so always list fresh.
export default function Command() {
  const [playlists, setPlaylists] = useState<Playlist[]>();
  const [error, setError] = useState<Error>();

  useEffect(() => {
    const controller = new AbortController();
    get<{ playlists: Playlist[] }>("/playlists", controller.signal)
      .then((result) => setPlaylists(result.playlists.sort((a, b) => a.name.localeCompare(b.name))))
      .catch((failure: Error) => {
        if (!controller.signal.aborted) setError(failure);
      });
    return () => controller.abort();
  }, []);

  async function play(playlist: Playlist) {
    const toast = await showToast({ style: Toast.Style.Animated, title: `Starting ${playlist.name}…` });
    try {
      const result = await post<Started>(`/playlist/play?id=${playlist.id}`);
      await showHUD(`▶︎ ${result.name}`);
    } catch (failure) {
      toast.style = Toast.Style.Failure;
      toast.title = "Couldn't start the playlist";
      toast.message = (failure as Error).message;
    }
  }

  return (
    <List isLoading={!playlists && !error} searchBarPlaceholder="Filter playlists">
      {error ? (
        <List.EmptyView icon={Icon.Warning} title="Couldn't load playlists" description={error.message} />
      ) : null}
      {playlists?.map((playlist) => (
        <List.Item
          key={playlist.id}
          icon={playlist.smart ? Icon.Stars : Icon.List}
          title={playlist.name}
          subtitle={playlist.smart ? "Smart Playlist" : undefined}
          accessories={[{ text: length(playlist.duration) }]}
          actions={
            <ActionPanel>
              <Action title="Play Playlist" icon={Icon.Play} onAction={() => play(playlist)} />
            </ActionPanel>
          }
        />
      ))}
    </List>
  );
}
