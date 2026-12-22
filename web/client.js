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

// Open Field colors: the cover's left edge fills the window and its most
// distinct color sets the title. Every text color is moved toward black or
// white until it reaches its WCAG contrast ratio against the field.
function openField(cover) {
    const size = 96, canvas = document.createElement('canvas');
    canvas.width = canvas.height = size;
    const ctx = canvas.getContext('2d', {willReadFrequently: true});
    ctx.drawImage(cover, 0, 0, size, size);
    const pixels = ctx.getImageData(0, 0, size, size).data;

    const linear = v => (v /= 255) <= .04045 ? v / 12.92 : ((v + .055) / 1.055) ** 2.4;
    const luminance = ([r, g, b]) => .2126 * linear(r) + .7152 * linear(g) + .0722 * linear(b);
    const contrast = (a, b) => {
        const [low, high] = [luminance(a), luminance(b)].sort((x, y) => x - y);
        return (high + .05) / (low + .05);
    };
    const mix = (a, b, t) => a.map((v, i) => Math.round(v + (b[i] - v) * t));
    const distance = (a, b) => Math.hypot(...a.map((v, i) => v - b[i]));
    const chroma = c => Math.max(...c) - Math.min(...c);
    const reach = (color, end, against, ratio) => {
        for (let t = 0; t < 1; t += .02) {
            const c = mix(color, end, t);
            if (contrast(c, against) >= ratio) return c;
        }
        return end;
    };

    const buckets = new Map(), edge = [[], [], []];
    for (let i = 0; i < pixels.length; i += 4) {
        const c = [pixels[i], pixels[i + 1], pixels[i + 2]], x = i / 4 % size;
        if (x > 0 && x < 5) c.forEach((v, k) => edge[k].push(v));
        const key = c.map(v => v >> 5).join();
        const bucket = buckets.get(key) || {n: 0, sum: [0, 0, 0]};
        bucket.n++;
        bucket.sum = bucket.sum.map((v, k) => v + c[k]);
        buckets.set(key, bucket);
    }

    const black = [0, 0, 0], white = [255, 255, 255];
    const median = edge.map(v => v.sort((a, b) => a - b)[v.length >> 1]);
    const dark = contrast(median, black) < contrast(median, white) * 1.15;
    const end = dark ? white : black;
    const field = reach(median, dark ? black : white, end, 9);

    // Of the four strongest cover colors, use the one least like the field.
    const vivid = [];
    const ranked = [...buckets.values()].filter(b => b.n > size * size * .002)
        .map(b => ({n: b.n, c: b.sum.map(v => v / b.n)}))
        .sort((a, b) => chroma(b.c) * b.n ** .3 - chroma(a.c) * a.n ** .3);
    for (const {c} of ranked) {
        if (chroma(c) > 50 && vivid.every(v => distance(v, c) > 110)) vivid.push(c);
        if (vivid.length === 4) break;
    }
    vivid.sort((a, b) => distance(b, field) - distance(a, field));
    const type = reach(mix(field, end, .86), end, field, 7.5);
    const bold = vivid[0] && chroma(vivid[0]) > 70 && distance(vivid[0], field) > 120;
    const head = vivid[0] ? reach(vivid[0], end, field, bold ? 4.8 : 7.5) : type;
    for (const [name, c] of Object.entries({field, type, head}))
        document.body.style.setProperty('--' + name, 'rgb(' + c.join() + ')');
}
openField($('fallback'));

// Fit the title on at most two lines: the largest size that fits, else crop.
(() => {
    const title = $('title'), panel = document.querySelector('.panel');
    const landscape = matchMedia('(orientation: landscape)');
    const smallest = 64, largest = 330;
    function fit() {
        title.classList.remove('cropped');
        title.style.fontSize = '';
        if (!landscape.matches) return;
        const top = Math.max($('artist').getBoundingClientRect().bottom, $('album').getBoundingClientRect().bottom);
        const room = document.querySelector('.timeline').getBoundingClientRect().top - top;
        const fits = size => {
            title.style.fontSize = `calc(${size} * var(--u))`;
            const height = title.offsetHeight, line = parseFloat(getComputedStyle(title).lineHeight);
            return title.scrollWidth <= title.clientWidth && height <= Math.min(room, line * 2.5);
        };
        if (!fits(smallest)) {
            title.classList.add('cropped');
            return;
        }
        let low = smallest, high = largest;
        while (high - low > 1) {
            const middle = (low + high) >> 1;
            if (fits(middle)) low = middle; else high = middle;
        }
        fits(low);
    }
    new MutationObserver(fit).observe(title, {childList: true, characterData: true, subtree: true});
    new ResizeObserver(fit).observe(panel);
    document.fonts.load('800 64px Figtree').then(fit, () => {});
})();
