// Enter Artwork through the page's own selector so its cover and palette
// initialize the same way on both desktops.
(() => {
    const artwork = document.querySelector('#deckMenu [value=artwork]');
    if (!artwork) return;
    artwork.click();
    window.addEventListener('keydown', e => {
        if (e.key === 'Escape' && document.querySelector('#library[open]')) {
            e.preventDefault();
            document.getElementById('library').close();
            return;
        }
        if (!e.target.matches('input, textarea') && /^[1-5]$/.test(e.key))
            e.stopImmediatePropagation();
    }, true);
    for (const row of document.querySelectorAll('#keys dt')) {
        if (row.textContent.startsWith('1')) {
            row.nextElementSibling.remove();
            row.remove();
        }
    }
    const fullButton = document.getElementById('expand');
    fullButton.hidden = false;
    fullButton.onclick = () => window.webkit.messageHandlers.fullscreen.postMessage(null);
    window.setPlayerFullscreen = active => {
        icon(fullButton, active ? 'closeFull' : 'openFull');
        label(fullButton, active ? 'Exit full screen' : 'Full screen');
    };

    let active;
    function report() {
        const playing = document.body.classList.contains('playing');
        if (playing === active) return;
        active = playing;
        window.webkit.messageHandlers.playing.postMessage(playing);
    }
    new MutationObserver(report).observe(document.body, {attributes: true, attributeFilter: ['class']});
    report();
})();
