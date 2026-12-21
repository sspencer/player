package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	lip "charm.land/lipgloss/v2"
)

const sample = `{"state":"paused","track":{"name":"Night Drive","artist":"Test","album":"Afterglow","duration":200},"position":42.5,"volume":25,"musicVolume":82,"repeat":"off","shuffle":true}`

func TestRemote(t *testing.T) {
	requests := make(chan string, 1)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer test" {
			w.WriteHeader(401)
			return
		}
		if r.Method == "GET" && r.URL.Path == "/events" {
			fmt.Fprintf(w, ": heartbeat\n\ndata: %s\n\n: heartbeat\n\ndata: {\"state\":\"stopped\",\"track\":null}\n\n", sample)
			return
		}
		requests <- r.Method + " " + r.RequestURI
		fmt.Fprint(w, "{}")
	}))
	defer server.Close()
	c := client{server.URL, "test"}
	var events []snapshot
	if err := c.stream(t.Context(), func(s snapshot) { events = append(events, s) }); err != io.EOF {
		t.Fatal(err)
	}
	if len(events) != 2 || events[0].Track.Name != "Night Drive" || events[1].Track != nil {
		t.Fatal(events)
	}
	m := model{client: c, ctx: t.Context(), snapshot: events[0]}
	for key, path := range map[rune]string{tea.KeySpace: "toggle", tea.KeyLeft: "previous", tea.KeyRight: "next", tea.KeyUp: "volume/up", tea.KeyDown: "volume/down", 'm': "mute", 's': "shuffle", 'r': "repeat", '[': "seek?position=32", ']': "seek?position=52"} {
		_, cmd := m.Update(tea.KeyPressMsg{Code: key})
		if cmd == nil {
			t.Fatalf("unhandled key %q", key)
		}
		if err := cmd().(result).err; err != nil {
			t.Fatal(err)
		}
		if got := <-requests; got != "POST /"+path {
			t.Errorf("%q: %s", key, got)
		}
	}
	c.token = ""
	if err := c.command(t.Context(), "/toggle"); err == nil || !strings.Contains(err.Error(), "PLAYER_TOKEN") {
		t.Fatal(err)
	}
}

func TestViewAndSeekBounds(t *testing.T) {
	m := model{host: strings.Repeat("x", 100)}
	if err := json.Unmarshal([]byte(sample), &m.snapshot); err != nil {
		t.Fatal(err)
	}
	m.Track.Name = "\033[2J\n" + strings.Repeat("音楽", 80)
	for _, w := range []int{34, 48, 54, 60, 80} {
		for _, h := range []int{10, 18, 24} {
			m.width, m.height = w, h
			s := m.View().Content
			if !strings.Contains(s, "Music 82%") || strings.Contains(s, "\033[2J") || lip.Width(s) > w || lip.Height(s) > h {
				t.Errorf("bad layout at %dx%d: %q", w, h, s)
			}
		}
	}
	m.Position = 2
	if m.action("[") != "/seek?position=0" {
		t.Fatal("negative seek")
	}
	m.Position = 195
	if m.action("]") != "/seek?position=200" {
		t.Fatal("seek past end")
	}
	m.Track = nil
	if m.action("]") != "" {
		t.Fatal("seek without track")
	}
}
