// Detect truncated cover responses before decoding so loadCover retries /artwork
// instead of downgrading to a 112x112 library thumbnail.
async function desktopArtwork(path, signal) {
    const response = await request(path, 'GET', signal);
    if (!response.ok) return response;
    const image = await response.blob();
    const length = Number(response.headers.get('Content-Length'));
    if (length && image.size !== length) throw Error('Incomplete cover');
    const type = response.headers.get('Content-Type') || image.type;
    return new Response(image, type ? {headers: {'Content-Type': type}} : undefined);
}
