// The TLS server can close a large cover response before Content-Length.
// Read the body here so failures can fall back before the page decodes it.
// Reuse the remote's request helper for authentication and cancellation.
(() => {
    const send = window.request;
    window.request = async function (path, method, signal) {
        if (path !== '/artwork' && !path.startsWith('/artwork?'))
            return send(path, method, signal);

        try {
            const response = await send(path, method, signal);
            if (!response.ok) return response;
            const image = await response.blob();
            const length = Number(response.headers.get('Content-Length'));
            if (length && image.size !== length) throw new Error('Incomplete cover');
            return new Response(image);
        } catch (error) {
            // The page assigns current.track synchronously after starting the
            // cover request. Its persistent ID differs from the library ID.
            const track = current.track;
            if (signal?.aborted || !track?.name || !track.artist) throw error;
            const search = await send('/search?q=' + encodeURIComponent(track.name), 'GET', signal);
            if (!search.ok) throw error;
            const {tracks} = await search.json();
            const match = tracks.find(t => t.name === track.name &&
                t.artist === track.artist && t.album === track.album);
            if (!match || signal?.aborted) throw error;
            return send('/thumbnail?id=' + encodeURIComponent(match.id), 'GET', signal);
        }
    };
})();
