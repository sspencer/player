package main

import (
	"context"
	"crypto/subtle"
	_ "embed"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

//go:embed index.html
var indexHTML []byte

const (
	maxStreams      = 16
	ssePollInterval = 2 * time.Second
)

// The same list drives routing and /info discovery.
var actions = []string{
	"info", "now", "events", "artwork",
	"play", "pause", "resume", "toggle", "next", "previous", "seek",
	"shuffle", "repeat", "volume",
	"volume/up", "volume/down", "volume/set", "mute",
}

var actionSet = func() map[string]struct{} {
	m := make(map[string]struct{}, len(actions))
	for _, a := range actions {
		m[a] = struct{}{}
	}
	return m
}()

func isVolumeAction(action string) bool {
	return strings.HasPrefix(action, "volume") || action == "mute"
}

func triggersStatePush(action string) bool {
	switch action {
	case "info", "now", "volume", "events", "artwork":
		return false
	default:
		return true
	}
}

type Server struct {
	cfg       Config
	startTime time.Time
	hostname  string
	pid       int
	backend   MusicBackend
	logOut    io.Writer

	coverMu sync.Mutex
	cover   coverTracker

	hub *sseHub
}

func NewServer(cfg Config, backend MusicBackend, logOut io.Writer) *Server {
	host, err := os.Hostname()
	if err != nil || host == "" {
		host = "unknown"
	}
	s := &Server{
		cfg:       cfg,
		startTime: time.Now().UTC(),
		hostname:  host,
		pid:       os.Getpid(),
		backend:   backend,
		logOut:    logOut,
	}
	s.hub = newSSEHub(s.buildSSEFrame)
	return s
}

func (s *Server) Close() {
	s.hub.close()
}

func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	clientIP := clientIPFromRequest(r)

	// Reject overlong request targets (matching C's 255-byte limit).
	if len(r.URL.RequestURI()) > 255 {
		s.writeText(w, http.StatusBadRequest, "bad request\n")
		s.logRequest(clientIP, "-", "-", http.StatusBadRequest)
		return
	}

	publicRoot := r.Method == http.MethodGet && r.URL.Path == "/" && r.URL.RawQuery == ""

	// Cross-site browser requests (CSRF).
	if !publicRoot && hasDisallowedFetchSite(r.Header.Values("Sec-Fetch-Site")) {
		s.writeText(w, http.StatusForbidden, "forbidden\n")
		s.logRequest(clientIP, "-", "-", http.StatusForbidden)
		return
	}

	// Optional bearer token authentication.
	if s.cfg.Token != "" && !publicRoot {
		authHeaders := r.Header.Values("Authorization")
		if len(authHeaders) != 1 || !matchesBearer(authHeaders[0], s.cfg.Token) {
			w.Header().Set("WWW-Authenticate", "Bearer")
			s.writeText(w, http.StatusUnauthorized, "unauthorized\n")
			s.logRequest(clientIP, "-", "-", http.StatusUnauthorized)
			return
		}
	}

	if r.Method != http.MethodGet && r.Method != http.MethodPost {
		s.writeText(w, http.StatusMethodNotAllowed, "method not allowed\n")
		s.logRequest(clientIP, r.Method, r.URL.Path, http.StatusMethodNotAllowed)
		return
	}

	if r.Method == http.MethodGet && r.URL.Path == "/" {
		s.writeResponse(w, http.StatusOK, "text/html; charset=utf-8", indexHTML)
		s.logRequest(clientIP, r.Method, r.URL.Path, http.StatusOK)
		return
	}

	action := strings.TrimPrefix(r.URL.Path, "/")
	if !strings.HasPrefix(r.URL.Path, "/") {
		action = ""
	}
	if _, ok := actionSet[action]; !ok {
		s.writeText(w, http.StatusNotFound, "not found\n")
		s.logRequest(clientIP, r.Method, r.URL.Path, http.StatusNotFound)
		return
	}

	amount := 0
	if strings.HasPrefix(action, "volume/") {
		v, ok := parseVolumeAmount(r.URL.RawQuery, action == "volume/set")
		if !ok {
			s.writeText(w, http.StatusBadRequest, "invalid volume amount\n")
			s.logRequest(clientIP, r.Method, r.URL.Path, http.StatusBadRequest)
			return
		}
		amount = v
	}

	if action == "seek" {
		pos, ok := parseSeekPosition(r.URL.RawQuery)
		if !ok {
			s.writeText(w, http.StatusBadRequest, "invalid position\n")
			s.logRequest(clientIP, r.Method, r.URL.Path, http.StatusBadRequest)
			return
		}
		amount = pos
	}

	switch action {
	case "events":
		status := s.handleEvents(w, r)
		s.logRequest(clientIP, r.Method, r.URL.Path, status)
	case "artwork":
		status := s.handleArtwork(w, r)
		s.logRequest(clientIP, r.Method, r.URL.Path, status)
	default:
		status := s.handleJSONAction(w, r, action, amount)
		if triggersStatePush(action) {
			s.hub.triggerNow()
		}
		s.logRequest(clientIP, r.Method, r.URL.Path, status)
	}
}

func (s *Server) setSecurityHeaders(w http.ResponseWriter) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("X-Frame-Options", "DENY")
}

func (s *Server) writeResponse(w http.ResponseWriter, code int, contentType string, body []byte) {
	s.setSecurityHeaders(w)
	w.Header().Set("Content-Type", contentType)
	w.Header().Set("Content-Length", strconv.Itoa(len(body)))
	w.WriteHeader(code)
	_, _ = w.Write(body)
}

func (s *Server) writeText(w http.ResponseWriter, code int, msg string) {
	s.writeResponse(w, code, "text/plain", []byte(msg))
}

func (s *Server) handleArtwork(w http.ResponseWriter, r *http.Request) int {
	payload, err := s.backend.FetchArtwork(r.Context())
	if err != nil || payload == nil {
		s.writeText(w, http.StatusNotFound, "no artwork\n")
		return http.StatusNotFound
	}

	if q := r.URL.RawQuery; q != "" {
		if !strings.HasPrefix(q, "id=") || q[3:] != payload.TrackID {
			s.writeText(w, http.StatusNotFound, "no artwork\n")
			return http.StatusNotFound
		}
	}

	mime := detectImageMIMEType(payload.Data)
	if mime == "" {
		s.writeText(w, http.StatusNotFound, "no artwork\n")
		return http.StatusNotFound
	}

	if !payload.Trusted {
		imgHash := fnv1a64(payload.Data)
		albumHash := fnv1a64([]byte(payload.AlbumKey))
		s.coverMu.Lock()
		accepted := s.cover.accept(imgHash, albumHash)
		s.coverMu.Unlock()
		if !accepted {
			s.writeText(w, http.StatusNotFound, "no artwork\n")
			return http.StatusNotFound
		}
	}

	s.writeResponse(w, http.StatusOK, mime, payload.Data)
	return http.StatusOK
}

func (s *Server) handleJSONAction(w http.ResponseWriter, r *http.Request, action string, amount int) int {
	prefix := "{"
	if action == "info" {
		prefix = s.formatInfoPrefix()
	}

	code := http.StatusOK
	tail := `"error":"Music command failed","track":null}` + "\n"
	if action == "info" {
		tail = `"music":{"running":false,"error":"failed to query Music app"},"track":null}` + "\n"
	} else if isVolumeAction(action) {
		tail = `"error":"volume command failed"}` + "\n"
	}

	raw, err := s.backend.RunAction(r.Context(), action, amount)
	if err == nil {
		trimmed := trimASCII(raw)
		if len(trimmed) >= 2 && trimmed[0] == '{' && trimmed[len(trimmed)-1] == '}' {
			tail = trimmed[1:]
		} else {
			code = http.StatusInternalServerError
		}
	} else {
		code = http.StatusInternalServerError
	}

	body := prefix + tail
	if !strings.HasSuffix(body, "\n") {
		body += "\n"
	}
	s.writeResponse(w, code, "application/json", []byte(body))
	return code
}

func (s *Server) formatInfoPrefix() string {
	uptime := int64(time.Since(s.startTime).Seconds())
	if uptime < 0 {
		uptime = 0
	}
	endpoints := make([]string, len(actions))
	for i, a := range actions {
		endpoints[i] = "/" + a
	}
	meta := struct {
		Version       string   `json:"version"`
		Port          uint16   `json:"port"`
		Bind          string   `json:"bind"`
		PID           int      `json:"pid"`
		Hostname      string   `json:"hostname"`
		UptimeSeconds int64    `json:"uptime_seconds"`
		StartedAt     string   `json:"started_at"`
		Endpoints     []string `json:"endpoints"`
	}{
		Version:       playerVersion,
		Port:          s.cfg.Port,
		Bind:          s.cfg.BindAddress,
		PID:           s.pid,
		Hostname:      s.hostname,
		UptimeSeconds: uptime,
		StartedAt:     s.startTime.UTC().Format(time.RFC3339),
		Endpoints:     endpoints,
	}
	encoded, _ := json.Marshal(meta)
	return `{"server":` + string(encoded) + `,`
}

func (s *Server) buildSSEFrame(ctx context.Context) []byte {
	payload := `{"error":"Music unavailable"}`
	if raw, err := s.backend.RunAction(ctx, "events", 0); err == nil {
		trimmed := trimASCII(raw)
		if strings.HasPrefix(trimmed, "{") && !strings.ContainsAny(trimmed, "\r\n") {
			payload = trimmed
		}
	}
	return []byte("data: " + payload + "\n\n")
}

func (s *Server) handleEvents(w http.ResponseWriter, r *http.Request) int {
	flusher, ok := w.(http.Flusher)
	if !ok {
		s.writeText(w, http.StatusServiceUnavailable, "stream unavailable\n")
		return http.StatusServiceUnavailable
	}

	ch, ok := s.hub.subscribe()
	if !ok {
		s.writeText(w, http.StatusServiceUnavailable, "stream unavailable\n")
		return http.StatusServiceUnavailable
	}
	defer s.hub.unsubscribe(ch)

	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache, no-store")
	w.Header().Set("X-Accel-Buffering", "no")
	w.WriteHeader(http.StatusOK)
	if _, err := w.Write([]byte(": connected\n\n")); err != nil {
		return http.StatusOK
	}
	flusher.Flush()

	ctx := r.Context()
	for {
		select {
		case <-ctx.Done():
			return http.StatusOK
		case frame, open := <-ch:
			if !open {
				return http.StatusOK
			}
			if _, err := w.Write(frame); err != nil {
				return http.StatusOK
			}
			flusher.Flush()
		}
	}
}

func (s *Server) logRequest(clientIP, method, path string, status int) {
	if s.logOut == nil {
		return
	}
	fmt.Fprintf(s.logOut, "%s %s %s %s %d\n",
		time.Now().UTC().Format(time.RFC3339), clientIP, method, path, status)
}

// sseHub shares one Music query across all connected browsers and stops polling
// once the last subscriber disconnects.
type sseHub struct {
	fetch   func(context.Context) []byte
	ctx     context.Context
	cancel  context.CancelFunc
	mu      sync.Mutex
	subs    map[chan []byte]struct{}
	wakeCh  chan struct{}
	running bool
}

func newSSEHub(fetch func(context.Context) []byte) *sseHub {
	ctx, cancel := context.WithCancel(context.Background())
	return &sseHub{
		fetch:  fetch,
		ctx:    ctx,
		cancel: cancel,
		subs:   make(map[chan []byte]struct{}),
		wakeCh: make(chan struct{}, 1),
	}
}

func (h *sseHub) subscribe() (chan []byte, bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if len(h.subs) >= maxStreams {
		return nil, false
	}
	ch := make(chan []byte, 4)
	h.subs[ch] = struct{}{}
	if !h.running {
		h.running = true
		go h.loop()
	} else {
		h.signalWakeLocked()
	}
	return ch, true
}

func (h *sseHub) unsubscribe(ch chan []byte) {
	h.mu.Lock()
	delete(h.subs, ch)
	h.mu.Unlock()
}

func (h *sseHub) subscriberCount() int {
	h.mu.Lock()
	defer h.mu.Unlock()
	return len(h.subs)
}

func (h *sseHub) triggerNow() {
	h.mu.Lock()
	h.signalWakeLocked()
	h.mu.Unlock()
}

func (h *sseHub) signalWakeLocked() {
	select {
	case h.wakeCh <- struct{}{}:
	default:
	}
}

func (h *sseHub) close() {
	h.cancel()
	h.mu.Lock()
	for ch := range h.subs {
		close(ch)
		delete(h.subs, ch)
	}
	h.mu.Unlock()
}

func (h *sseHub) loop() {
	timer := time.NewTimer(ssePollInterval)
	defer timer.Stop()

	for {
		h.publishOnce()

		h.mu.Lock()
		if len(h.subs) == 0 {
			h.running = false
			h.mu.Unlock()
			return
		}
		h.mu.Unlock()

		if !timer.Stop() {
			select {
			case <-timer.C:
			default:
			}
		}
		timer.Reset(ssePollInterval)

		select {
		case <-h.ctx.Done():
			return
		case <-timer.C:
		case <-h.wakeCh:
		}
	}
}

func (h *sseHub) publishOnce() {
	frame := h.fetch(h.ctx)
	h.mu.Lock()
	defer h.mu.Unlock()
	for ch := range h.subs {
		// Never block on a slow client.
		select {
		case ch <- frame:
		default:
		}
	}
}

func matchesBearer(value, expected string) bool {
	s := strings.TrimLeft(value, " \t")
	if len(s) < 7 || !strings.EqualFold(s[:7], "Bearer ") {
		return false
	}
	s = strings.TrimLeft(s[7:], " ")
	end := strings.IndexAny(s, " \t")
	var candidate, tail string
	if end < 0 {
		candidate = s
	} else {
		candidate = s[:end]
		tail = s[end:]
	}
	if strings.TrimLeft(tail, " \t") != "" {
		return false
	}
	if len(candidate) != len(expected) {
		return false
	}
	return subtle.ConstantTimeCompare([]byte(candidate), []byte(expected)) == 1
}

func hasDisallowedFetchSite(values []string) bool {
	for _, v := range values {
		trimmed := strings.Trim(v, " \t")
		if !strings.EqualFold(trimmed, "same-origin") && !strings.EqualFold(trimmed, "none") {
			return true
		}
	}
	return false
}

func parseVolumeAmount(rawQuery string, absolute bool) (int, bool) {
	if rawQuery == "" {
		if absolute {
			return 0, false
		}
		return defaultVolumeStep, true
	}
	found := false
	out := defaultVolumeStep
	for _, part := range strings.Split(rawQuery, "&") {
		if part == "amount" {
			return 0, false
		}
		if strings.HasPrefix(part, "amount=") {
			val := part[len("amount="):]
			if found || len(val) == 0 || len(val) > 3 {
				return 0, false
			}
			for i := 0; i < len(val); i++ {
				if val[i] < '0' || val[i] > '9' {
					return 0, false
				}
			}
			n, err := strconv.Atoi(val)
			if err != nil || n > 100 || (!absolute && n == 0) {
				return 0, false
			}
			out = n
			found = true
		}
	}
	if !found && absolute {
		return 0, false
	}
	return out, true
}

func parseSeekPosition(rawQuery string) (int, bool) {
	if !strings.HasPrefix(rawQuery, "position=") {
		return 0, false
	}
	val := rawQuery[len("position="):]
	if len(val) == 0 || len(val) > 8 {
		return 0, false
	}
	for i := 0; i < len(val); i++ {
		if val[i] < '0' || val[i] > '9' {
			return 0, false
		}
	}
	n, err := strconv.Atoi(val)
	if err != nil {
		return 0, false
	}
	return n, true
}

func clientIPFromRequest(r *http.Request) string {
	if r.RemoteAddr == "" {
		return "-"
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}
