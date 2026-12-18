package main

import (
	"bytes"
	"context"
	"hash/fnv"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
)

const maxArtworkBytes = 12 * 1024 * 1024

func detectImageMIMEType(data []byte) string {
	if len(data) < 12 {
		return ""
	}
	switch {
	case bytes.HasPrefix(data, []byte{0xFF, 0xD8, 0xFF}):
		return "image/jpeg"
	case bytes.HasPrefix(data, []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n'}):
		return "image/png"
	case bytes.HasPrefix(data, []byte("GIF8")):
		return "image/gif"
	case bytes.HasPrefix(data, []byte("RIFF")) && bytes.Equal(data[8:12], []byte("WEBP")):
		return "image/webp"
	default:
		return ""
	}
}

func fnv1a64(data []byte) uint64 {
	h := fnv.New64a()
	_, _ = h.Write(data)
	return h.Sum64()
}

// coverTracker rejects stale covers that Music.app sometimes keeps returning
// after currentTrack has already advanced to a different album.
type coverTracker struct {
	lastImage uint64
	lastAlbum uint64
}

func (c *coverTracker) accept(image, album uint64) bool {
	if c.lastImage == image && c.lastAlbum != 0 {
		return c.lastAlbum == album
	}
	c.lastImage = image
	c.lastAlbum = album
	return true
}

type ArtworkPayload struct {
	TrackID  string
	AlbumKey string // empty for trusted Now Playing covers
	Trusted  bool
	Data     []byte
}

func isAllowedArtworkURL(raw string) bool {
	u, err := url.Parse(raw)
	if err != nil {
		return false
	}
	return strings.EqualFold(u.Scheme, "https") &&
		strings.HasSuffix(strings.ToLower(u.Hostname()), ".mzstatic.com")
}

func downloadAppleArtwork(ctx context.Context, rawURL string, timeout time.Duration) ([]byte, bool) {
	if !isAllowedArtworkURL(rawURL) {
		return nil, false
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return nil, false
	}
	client := &http.Client{Timeout: timeout}
	resp, err := client.Do(req)
	if err != nil {
		return nil, false
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		return nil, false
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxArtworkBytes+1))
	if err != nil || len(data) == 0 || len(data) > maxArtworkBytes {
		return nil, false
	}
	return data, true
}
