package main

import (
	"context"
	"fmt"
	"io"
	"net/url"
	"os"
	"strings"
	"time"

	tea "charm.land/bubbletea/v2"
)

func main() {
	base := os.Getenv("PLAYER_URL")
	if len(os.Args) == 2 {
		base = os.Args[1]
	}
	if base == "" {
		base = "http://127.0.0.1:8888"
	}
	u, err := url.Parse(base)
	if len(os.Args) > 2 || err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Hostname() == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" {
		fmt.Fprintln(os.Stderr, "Usage: player-tui [http://mac-mini.local:8888]  (env: PLAYER_URL, PLAYER_TOKEN)")
		if base == "-h" || base == "--help" {
			return
		}
		os.Exit(2)
	}
	c := client{strings.TrimRight(base, "/"), os.Getenv("PLAYER_TOKEN")}
	ctx, cancel := context.WithCancel(context.Background())
	p := tea.NewProgram(model{ctx: ctx, client: c, host: u.Host, status: "Connecting…"})
	go func() {
		for ctx.Err() == nil {
			err := c.stream(ctx, func(s snapshot) { p.Send(s) })
			if ctx.Err() != nil {
				return
			}
			p.Send(disconnected{err})
			select {
			case <-ctx.Done():
				return
			case <-time.After(3 * time.Second):
			}
		}
	}()
	_, err = p.Run()
	cancel()
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

type model struct {
	ctx                  context.Context
	client               client
	host, status, notice string
	width, height        int
	updated              time.Time
	busy                 bool
	snapshot
}

type disconnected struct{ error }
type result struct{ err error }
type tick time.Time

func (m model) Init() tea.Cmd {
	return tea.Tick(time.Second, func(t time.Time) tea.Msg { return tick(t) })
}

func (m model) position() float64 {
	p := m.Position
	if m.State == "playing" && m.status == "" {
		p += time.Since(m.updated).Seconds()
	}
	if m.Track != nil && m.Track.Duration > 0 {
		p = min(p, m.Track.Duration)
	}
	return max(0, p)
}

func (m model) action(key string) string {
	switch key {
	case "space", " ":
		return "/toggle"
	case "left", "p":
		return "/previous"
	case "right", "n":
		return "/next"
	case "up", "+", "=":
		return "/volume/up"
	case "down", "-":
		return "/volume/down"
	case "m":
		return "/mute"
	case "s":
		return "/shuffle"
	case "r":
		return "/repeat"
	case "[", "]":
		if m.Track != nil && m.Track.Duration > 0 {
			offset := 10
			if key == "[" {
				offset = -10
			}
			return fmt.Sprintf("/seek?position=%d", min(int(m.Track.Duration), max(0, int(m.position())+offset)))
		}
	}
	return ""
}

func (m model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch v := msg.(type) {
	case tea.WindowSizeMsg:
		m.width, m.height = v.Width, v.Height
	case tick:
		return m, m.Init()
	case snapshot:
		m.snapshot, m.updated, m.status = v, time.Now(), ""
	case disconnected:
		m.Position = m.position()
		m.status = "Retrying · " + v.Error()
		if v.error == io.EOF {
			m.status = "Disconnected · retrying…"
		}
	case result:
		m.busy = false
		if v.err != nil {
			m.notice = "Command failed · " + v.err.Error()
		}
	case tea.KeyPressMsg:
		key := v.String()
		if key == "q" || key == "ctrl+c" {
			return m, tea.Quit
		}
		if path := m.action(key); path != "" && m.status == "" && !m.busy {
			m.busy, m.notice = true, ""
			return m, func() tea.Msg { return result{m.client.command(m.ctx, path)} }
		}
	}
	return m, nil
}
