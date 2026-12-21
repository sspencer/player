// /client also works in a browser, using the page's normal fullscreen controls.
(() => {
    window.addEventListener('keydown', e => {
        if (e.key === 'Escape' && library.open) {
            e.preventDefault();
            library.close();
        }
    }, true);

    const native = window.webkit?.messageHandlers;
    if (!native?.fullscreen || !native.playing) return;
    const button = $('expand');
    button.hidden = false;
    button.onclick = () => native.fullscreen.postMessage(null);
    window.setPlayerFullscreen = active => {
        icon(button, active ? 'closeFull' : 'openFull');
        label(button, active ? 'Exit full screen' : 'Full screen');
    };

    let active;
    function report() {
        const playing = document.body.classList.contains('playing');
        if (playing === active) return;
        active = playing;
        native.playing.postMessage(playing);
    }
    new MutationObserver(report).observe(document.body, {attributes: true, attributeFilter: ['class']});
    report();
})();
