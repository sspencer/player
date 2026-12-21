// Detect truncated cover responses before decoding and try the library thumbnail.
async function desktopArtwork(path, signal) {
    try {
        const response = await request(path, 'GET', signal);
        if (!response.ok) return response;
        const image = await response.blob();
        const length = Number(response.headers.get('Content-Length'));
        if (length && image.size !== length) throw Error('Incomplete cover');
        return new Response(image);
    } catch (error) {
        // The persistent ID from /events differs from the library ID.
        const track = current.track;
        if (signal.aborted || !track?.name || !track.artist) throw error;
        const search = await request('/search?q=' + encodeURIComponent(track.name), 'GET', signal);
        if (!search.ok) throw error;
        const {tracks} = await search.json();
        const match = tracks.find(t => t.name === track.name &&
            t.artist === track.artist && t.album === track.album);
        if (!match || signal.aborted) throw error;
        return request('/thumbnail?id=' + encodeURIComponent(match.id), 'GET', signal);
    }
}
