package main

import (
	"fmt"
	"os"
	"strings"
	"unicode"

	tea "charm.land/bubbletea/v2"
	lip "charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
)

var (
	bold   = lip.NewStyle().Bold(true)
	accent = bold
	dim    = lip.NewStyle().Faint(true)
)

func init() {
	if os.Getenv("NO_COLOR") == "" {
		accent = accent.Foreground(lip.Color("6"))
	}
}

// Never let remote metadata insert control sequences or extra rows.
func fit(s string, width int) string {
	s = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) {
			return ' '
		}
		return r
	}, s)
	return ansi.Truncate(s, width, "…")
}

func clock(seconds float64) string {
	n := int(seconds)
	return fmt.Sprintf("%d:%02d", n/60, n%60)
}

func meter(width int, fraction float64) string {
	filled := int(float64(width) * min(1, max(0, fraction)))
	return accent.Render(strings.Repeat("━", filled)) + dim.Render(strings.Repeat("─", width-filled))
}

func (m model) View() tea.View {
	v := tea.NewView("")
	v.AltScreen = true
	if m.width < 34 || m.height < 10 {
		v.Content = fit("Resize to 34×10 · q quit", m.width)
		return v
	}
	framed := m.width >= 54 && m.height >= 18
	w := min(70, m.width)
	if framed {
		w -= 6
	}
	pair := func(a, b string) string { return a + strings.Repeat(" ", max(1, w-lip.Width(a)-lip.Width(b))) + b }
	header := pair(accent.Render("▂▅█▃  PLAYER"), dim.Render(fit(m.host, w-14)))
	state := map[string]string{"playing": "▶  PLAYING", "paused": "Ⅱ  PAUSED", "stopped": "■  STOPPED"}[m.State]
	if m.busy {
		state = "Sending…"
	}
	if m.notice != "" {
		state = m.notice
	}
	if m.status != "" {
		state = m.status
	}
	title, artist, album := "Nothing playing", "", ""
	var duration float64
	if m.Track != nil {
		title, artist, album, duration = m.Track.Name, m.Track.Artist, m.Track.Album, m.Track.Duration
	} else if m.status != "" {
		title = "Waiting for player"
	}
	pos := m.position()
	left, right, fraction := clock(pos), "–:––", 0.0
	if duration > 0 {
		right = clock(duration)
		fraction = pos / duration
	}
	timeline := left + "  " + meter(max(1, w-lip.Width(left+right)-4), fraction) + "  " + right
	volume := "—"
	if m.Volume != nil {
		volume = fmt.Sprintf("%d%%", *m.Volume)
	}
	if m.Muted {
		volume = "Mute"
	}
	shuffle := "off"
	if m.Shuffle {
		shuffle = "on"
	}
	repeat := fit(m.Repeat, 4)
	if repeat == "" {
		repeat = "—"
	}
	modes := pair("Vol "+bold.Render(volume), "Mix "+bold.Render(shuffle)+"  Loop "+bold.Render(repeat))
	if w >= 48 {
		level := 0.0
		if m.Volume != nil && !m.Muted {
			level = float64(*m.Volume) / 100
		}
		modes = pair("Vol "+meter(min(12, w-40), level)+" "+bold.Render(volume), "Shuffle "+bold.Render(shuffle)+"   Repeat "+bold.Render(repeat))
	}
	rows := []string{header}
	if framed {
		rows = append(rows, dim.Render(strings.Repeat("─", w)), "")
	}
	status := accent.Render(fit(state, w))
	if m.MusicVolume != nil && m.status == "" && m.notice == "" {
		level := fmt.Sprintf("Music %d%%", *m.MusicVolume)
		if m.MusicMuted {
			level = "Music muted"
		}
		status = pair(status, dim.Render(level))
	}
	rows = append(rows, status, bold.Render(fit(title, w)), fit(artist, w), dim.Render(fit(album, w)))
	if framed {
		rows = append(rows, "")
	}
	rows = append(rows, timeline, modes)
	if framed {
		rows = append(rows, "", dim.Render(strings.Repeat("─", w)))
	}
	key := func(k, desc string) string { return accent.Render(k) + " " + desc }
	if w >= 54 {
		rows = append(rows, key("Space", "play/pause")+"   "+key("← →", "track")+"   "+key("[ ]", "seek 10s"),
			key("↑ ↓", "volume")+"   "+key("m", "mute")+"   "+key("s", "shuffle")+"   "+key("r", "repeat")+"   "+key("q", "quit"))
	} else {
		rows = append(rows, "Space play/pause  ← → track", "↑ ↓ vol  [ ] seek  m mute", "s shuffle  r repeat  q quit")
	}
	content := strings.Join(rows, "\n")
	if framed {
		content = lip.NewStyle().Border(lip.RoundedBorder()).Padding(0, 2).Render(content)
	}
	v.Content = lip.Place(m.width, m.height, lip.Center, lip.Center, content)
	return v
}
