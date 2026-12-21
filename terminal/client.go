package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
)

type snapshot struct {
	State, Repeat       string
	Position            float64
	Shuffle, Muted      bool
	Volume, MusicVolume *int
	MusicMuted          bool
	Track               *struct {
		Name, Artist, Album string
		Duration            float64
	}
}

type client struct {
	base, token string
}

func (c client) request(ctx context.Context, method, path string) (io.ReadCloser, error) {
	req, err := http.NewRequestWithContext(ctx, method, c.base+path, nil)
	if err != nil {
		return nil, err
	}
	if c.token != "" {
		req.Header.Set("Authorization", "Bearer "+c.token)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != 200 {
		resp.Body.Close()
		if resp.StatusCode == 401 {
			return nil, fmt.Errorf("check PLAYER_TOKEN")
		}
		return nil, fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	return resp.Body, nil
}

func (c client) command(ctx context.Context, path string) error {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	body, err := c.request(ctx, "POST", path)
	if err != nil {
		return err
	}
	defer body.Close()
	_, err = io.Copy(io.Discard, body)
	return err
}

// Heartbeats keep the connection alive between snapshots without changing playback.
// Cancel a silent connection too, e.g. when the Mac goes to sleep.
func (c client) stream(ctx context.Context, send func(snapshot)) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	timer := time.AfterFunc(15*time.Second, cancel)
	defer timer.Stop()
	body, err := c.request(ctx, "GET", "/events")
	if err != nil {
		return err
	}
	defer body.Close()
	scanner := bufio.NewScanner(body)
	received := false
	for scanner.Scan() {
		text := scanner.Text()
		if received && text == ": heartbeat" {
			timer.Reset(15 * time.Second)
			continue
		}
		line, ok := strings.CutPrefix(text, "data:")
		if !ok {
			continue
		}
		var s snapshot
		if json.Unmarshal([]byte(line), &s) != nil || s.State == "" {
			return fmt.Errorf("no playback data")
		}
		timer.Reset(15 * time.Second)
		received = true
		send(s)
	}
	if err := scanner.Err(); err != nil {
		return err
	}
	return io.EOF
}
