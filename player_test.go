package main

import (
	"bufio"
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

type fakeBackend struct {
	mu          sync.Mutex
	nextJSON    string
	nextErr     error
	lastAction  string
	lastAmount  int
	nextArtwork *ArtworkPayload
}

func (f *fakeBackend) RunAction(_ context.Context, action string, amount int) (string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.lastAction = action
	f.lastAmount = amount
	if f.nextErr != nil {
		return "", f.nextErr
	}
	return f.nextJSON, nil
}

func (f *fakeBackend) FetchArtwork(_ context.Context) (*ArtworkPayload, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.nextArtwork, nil
}

func (f *fakeBackend) reset() {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.lastAction = ""
	f.lastAmount = 0
}

func (f *fakeBackend) last() (string, int) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.lastAction, f.lastAmount
}

func newTestServer(token string, backend *fakeBackend) *Server {
	s := NewServer(Config{Port: 8888, BindAddress: "0.0.0.0", Token: token}, backend, io.Discard)
	s.startTime = time.Unix(1700000000, 0).UTC()
	s.hostname = "test-mac"
	s.pid = 4242
	return s
}

func doReq(s *Server, method, target string, headers map[string][]string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(method, "http://localhost"+target, nil)
	for k, vals := range headers {
		for _, v := range vals {
			req.Header.Add(k, v)
		}
	}
	rec := httptest.NewRecorder()
	s.ServeHTTP(rec, req)
	return rec
}

func TestParsePort(t *testing.T) {
	valid := map[string]uint16{"8080": 8080, "1": 1, "65535": 65535}
	for s, want := range valid {
		got, ok := parsePort(s)
		if !ok || got != want {
			t.Fatalf("parsePort(%q) = (%d, %v), want (%d, true)", s, got, ok, want)
		}
	}
	for _, bad := range []string{"0", "65536", "-1", "80a", "", " 80", "+80"} {
		if _, ok := parsePort(bad); ok {
			t.Fatalf("parsePort(%q) unexpectedly succeeded", bad)
		}
	}
}

func TestSettingsPrecedence(t *testing.T) {
	dir := t.TempDir()
	cfgPath := filepath.Join(dir, "config.ini")
	content := "# comment\n[server]\n  port = 9123 ; inline\n  Token = File-Key== # inline\nbind = 127.0.0.1\n"
	if err := os.WriteFile(cfgPath, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}

	env := map[string]string{}
	lookup := func(k string) (string, bool) {
		v, ok := env[k]
		return v, ok
	}

	// Defaults without config file.
	res, err := resolveSettings([]string{"player"}, lookup, "")
	if err != nil || res.config != (Config{Port: defaultPort, BindAddress: "0.0.0.0"}) {
		t.Fatalf("defaults: got (%+v, %v)", res.config, err)
	}

	// Config file values.
	res, err = resolveSettings([]string{"player"}, lookup, cfgPath)
	if err != nil || res.config != (Config{Port: 9123, BindAddress: "127.0.0.1", Token: "File-Key=="}) {
		t.Fatalf("config file: got (%+v, %v)", res.config, err)
	}

	// Env overrides config file; CLI overrides env.
	env["PLAYER_BIND"] = "192.0.2.7"
	res, err = resolveSettings([]string{"player"}, lookup, cfgPath)
	if err != nil || res.config.BindAddress != "192.0.2.7" {
		t.Fatalf("env bind: got (%+v, %v)", res.config, err)
	}
	res, err = resolveSettings([]string{"player", "--bind=127.0.0.1"}, lookup, cfgPath)
	if err != nil || res.config.BindAddress != "127.0.0.1" {
		t.Fatalf("cli bind: got (%+v, %v)", res.config, err)
	}
	if _, err := resolveSettings([]string{"player", "-b", "300.0.0.1"}, lookup, cfgPath); err == nil {
		t.Fatal("expected invalid bind address to fail")
	}
	delete(env, "PLAYER_BIND")

	// Positional port keeps config token.
	res, err = resolveSettings([]string{"player", "9500"}, lookup, cfgPath)
	if err != nil || res.config.Port != 9500 || res.config.Token != "File-Key==" {
		t.Fatalf("positional port: got (%+v, %v)", res.config, err)
	}

	// Env token and port.
	env["PLAYER_TOKEN"] = "EnvKey"
	env["PLAYER_PORT"] = "9200"
	res, err = resolveSettings([]string{"player"}, lookup, cfgPath)
	if err != nil || res.config.Port != 9200 || res.config.Token != "EnvKey" {
		t.Fatalf("env token+port: got (%+v, %v)", res.config, err)
	}

	// Short, long, and equals CLI flags.
	res, err = resolveSettings([]string{"player", "-t", "ShortKey", "-p", "9300"}, lookup, cfgPath)
	if err != nil || res.config.Port != 9300 || res.config.Token != "ShortKey" {
		t.Fatalf("short flags: got (%+v, %v)", res.config, err)
	}
	res, err = resolveSettings([]string{"player", "--token", "LongKey"}, lookup, cfgPath)
	if err != nil || res.config.Port != 9200 || res.config.Token != "LongKey" {
		t.Fatalf("long token: got (%+v, %v)", res.config, err)
	}
	res, err = resolveSettings([]string{"player", "--port=9400", "--token=-CliKey=="}, lookup, cfgPath)
	if err != nil || res.config.Port != 9400 || res.config.Token != "-CliKey==" {
		t.Fatalf("equals flags: got (%+v, %v)", res.config, err)
	}

	// Missing or empty tokens rejected unless overridden by CLI.
	delete(env, "PLAYER_PORT")
	delete(env, "PLAYER_TOKEN")
	if _, err := resolveSettings([]string{"player", "-t"}, lookup, cfgPath); err == nil {
		t.Fatal("expected missing -t value to fail")
	}
	if _, err := resolveSettings([]string{"player", "--token="}, lookup, cfgPath); err == nil {
		t.Fatal("expected empty --token= to fail")
	}
	env["PLAYER_TOKEN"] = ""
	if _, err := resolveSettings([]string{"player"}, lookup, cfgPath); err == nil {
		t.Fatal("expected empty PLAYER_TOKEN to fail")
	}
	if _, err := resolveSettings([]string{"player", "--token", "LongKey"}, lookup, cfgPath); err != nil {
		t.Fatalf("CLI token should override empty env token: %v", err)
	}
	delete(env, "PLAYER_TOKEN")

	// Max-length token in config file.
	maxTok := strings.Repeat("0", maxTokenBytes-1) + "1"
	if err := os.WriteFile(cfgPath, []byte("token = "+maxTok+"\nport = 9000\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	res, err = resolveSettings([]string{"player"}, lookup, cfgPath)
	if err != nil || res.config.Token != maxTok || res.config.Port != 9000 {
		t.Fatalf("max token: got (%+v, %v)", res.config, err)
	}

	// Malformed token lines in config fail unless CLI supplies token.
	oversized := "= " + strings.Repeat("0", maxTokenBytes) + "1"
	for _, bad := range []string{"", "=", ": bad", "= two words", "= abc#def", oversized} {
		if err := os.WriteFile(cfgPath, []byte("token "+bad+"\nport = 9000\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := resolveSettings([]string{"player"}, lookup, cfgPath); err == nil {
			t.Fatalf("expected invalid config token %q to fail", bad)
		}
		res, err = resolveSettings([]string{"player", "--token", "LongKey"}, lookup, cfgPath)
		if err != nil || res.config.Port != 9000 || res.config.Token != "LongKey" {
			t.Fatalf("CLI override for bad config token %q failed: (%+v, %v)", bad, res.config, err)
		}
	}

	// Missing config file falls back to defaults.
	_ = os.Remove(cfgPath)
	res, err = resolveSettings([]string{"player"}, lookup, cfgPath)
	if err != nil || res.config.Port != defaultPort || res.config.Token != "" {
		t.Fatalf("missing config file: got (%+v, %v)", res.config, err)
	}
}

func TestAuthAndCSRF(t *testing.T) {
	for _, bad := range []string{"", "two words", "token\n", "a=b"} {
		if isValidToken(bad) {
			t.Fatalf("isValidToken(%q) = true, want false", bad)
		}
	}
	if !isValidToken("a-Z._~+/9==") {
		t.Fatal("valid bearer token rejected")
	}

	backend := &fakeBackend{nextJSON: "{\"state\":\"playing\",\"position\":0,\"track\":null}\n"}
	srv := newTestServer("Secret", backend)
	defer srv.Close()

	deniedCases := []struct {
		method, target string
		headers        map[string][]string
	}{
		{"GET", "/play", nil},
		{"POST", "/next", map[string][]string{"Authorization": {"Bearer secret"}}},
		{"GET", "/info", map[string][]string{"Authorization": {"Basic Secret"}}},
		{"POST", "/volume/up?token=Secret", nil},
		{"GET", "/volume/down", map[string][]string{"Authorization": {"Bearer Secret2"}}},
		{"GET", "/play", map[string][]string{"X-Authorization": {"Bearer Secret"}}},
		{"GET", "/play", map[string][]string{"Authorization": {"Bearer Secret", "Bearer Secret"}}},
	}
	for _, tc := range deniedCases {
		backend.reset()
		rec := doReq(srv, tc.method, tc.target, tc.headers)
		if rec.Code != http.StatusUnauthorized {
			t.Fatalf("%s %s: status = %d, want 401", tc.method, tc.target, rec.Code)
		}
		if rec.Header().Get("WWW-Authenticate") != "Bearer" {
			t.Fatalf("missing WWW-Authenticate: Bearer header")
		}
		if strings.Contains(rec.Body.String(), "Secret") {
			t.Fatal("response leaked token")
		}
		if act, _ := backend.last(); act != "" {
			t.Fatalf("backend invoked on denied request: %q", act)
		}
	}

	// Case-insensitive scheme and whitespace around bearer token.
	rec := doReq(srv, "POST", "/play", map[string][]string{"authorization": {"\tbearer Secret "}})
	if rec.Code != http.StatusOK {
		t.Fatalf("valid auth returned %d", rec.Code)
	}
	if act, _ := backend.last(); act != "play" {
		t.Fatalf("last action = %q, want play", act)
	}

	// /info never leaks token.
	backend.nextJSON = `{"music":{"running":false},"track":null}`
	rec = doReq(srv, "GET", "/info", map[string][]string{"Authorization": {"Bearer Secret"}})
	if rec.Code != http.StatusOK || strings.Contains(rec.Body.String(), "Secret") {
		t.Fatalf("/info auth failed or leaked secret: %d", rec.Code)
	}

	// Public GET / works without auth and even on cross-site navigation.
	rec = doReq(srv, "GET", "/", map[string][]string{"Sec-Fetch-Site": {"cross-site"}})
	if rec.Code != http.StatusOK ||
		!strings.Contains(rec.Header().Get("Content-Type"), "text/html") ||
		!strings.Contains(rec.Body.String(), "<!doctype html>") ||
		!strings.Contains(rec.Body.String(), "</html>") ||
		strings.Contains(rec.Body.String(), "Secret") {
		t.Fatalf("public GET / failed: status=%d", rec.Code)
	}

	// CSRF and overlong path without token configured.
	openSrv := newTestServer("", backend)
	defer openSrv.Close()
	backend.reset()
	if rec := doReq(openSrv, "POST", "/play", map[string][]string{"Sec-Fetch-Site": {"cross-site"}}); rec.Code != http.StatusForbidden {
		t.Fatalf("cross-site POST /play = %d, want 403", rec.Code)
	}
	if rec := doReq(openSrv, "GET", "/volume/set?amount=100", map[string][]string{"Sec-Fetch-Site": {"same-site"}}); rec.Code != http.StatusForbidden {
		t.Fatalf("same-site /volume/set = %d, want 403", rec.Code)
	}
	if rec := doReq(openSrv, "GET", "/"+strings.Repeat("0", 260), nil); rec.Code != http.StatusBadRequest {
		t.Fatalf("overlong path = %d, want 400", rec.Code)
	}
	if act, _ := backend.last(); act != "" {
		t.Fatalf("backend invoked on blocked request: %q", act)
	}

	backend.nextJSON = "{\"state\":\"playing\",\"position\":0,\"track\":null}\n"
	if rec := doReq(openSrv, "POST", "/play", map[string][]string{"Sec-Fetch-Site": {"same-origin"}}); rec.Code != http.StatusOK {
		t.Fatalf("same-origin POST /play = %d, want 200", rec.Code)
	}
	if rec := doReq(openSrv, "GET", "/now", map[string][]string{"Sec-Fetch-Site": {"none"}}); rec.Code != http.StatusOK {
		t.Fatalf("none GET /now = %d, want 200", rec.Code)
	}
}

func TestArtworkAndCoverTracker(t *testing.T) {
	if got := detectImageMIMEType([]byte("\x89PNG\r\n\x1a\nxxxx")); got != "image/png" {
		t.Fatalf("PNG sniff = %q", got)
	}
	if got := detectImageMIMEType([]byte{0xFF, 0xD8, 0xFF, 0xE0, 0, 0, 0, 0, 0, 0, 0, 0}); got != "image/jpeg" {
		t.Fatalf("JPEG sniff = %q", got)
	}
	if got := detectImageMIMEType([]byte("GIF89a123456")); got != "image/gif" {
		t.Fatalf("GIF sniff = %q", got)
	}
	if got := detectImageMIMEType([]byte("RIFF1234WEBP")); got != "image/webp" {
		t.Fatalf("WebP sniff = %q", got)
	}
	if got := detectImageMIMEType([]byte("<html></html>")); got != "" {
		t.Fatalf("HTML sniff = %q, want empty", got)
	}

	var ct coverTracker
	if !ct.accept(100, 1) ||
		!ct.accept(100, 1) || // Another track on the same album
		ct.accept(100, 2) || // Previous album's stale bytes
		ct.accept(100, 2) || // Still stale on retry
		!ct.accept(200, 2) || // Late artwork
		!ct.accept(200, 2) ||
		ct.accept(200, 3) || // Skipped album saw only stale bytes
		!ct.accept(300, 4) { // Next album's fresh cover accepted immediately
		t.Fatal("coverTracker state machine mismatch")
	}

	jpeg := []byte{0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4, 5, 6, 7, 8}
	backend := &fakeBackend{}
	srv := newTestServer("", backend)
	defer srv.Close()

	// No artwork -> 404
	if rec := doReq(srv, "GET", "/artwork", nil); rec.Code != http.StatusNotFound {
		t.Fatalf("missing artwork = %d, want 404", rec.Code)
	}

	// Trusted Now Playing covers accept identical bytes across two different albums.
	backend.nextArtwork = &ArtworkPayload{TrackID: "T1", Trusted: true, Data: jpeg}
	if rec := doReq(srv, "GET", "/artwork?id=T1", nil); rec.Code != http.StatusOK || rec.Header().Get("Content-Type") != "image/jpeg" {
		t.Fatalf("first trusted cover = %d %s", rec.Code, rec.Header().Get("Content-Type"))
	}
	backend.nextArtwork = &ArtworkPayload{TrackID: "T2", Trusted: true, Data: jpeg}
	if rec := doReq(srv, "GET", "/artwork?id=T2", nil); rec.Code != http.StatusOK {
		t.Fatalf("second trusted cover = %d, want 200", rec.Code)
	}
	if rec := doReq(srv, "GET", "/artwork?id=WRONG", nil); rec.Code != http.StatusNotFound {
		t.Fatalf("mismatched track id = %d, want 404", rec.Code)
	}
}

func TestRoutingVolumeSeekAndInfo(t *testing.T) {
	backend := &fakeBackend{}
	authSrv := newTestServer("Secret", backend)
	defer authSrv.Close()
	srv := newTestServer("", backend)
	defer srv.Close()

	actionCases := []struct {
		action, json string
	}{
		{"now", "{\"state\":\"paused\",\"position\":12.5,\"track\":{\"name\":\"Song\"}}\n"},
		{"now", "{\"state\":\"stopped\",\"position\":null,\"track\":null}\n"},
		{"previous", "{\"state\":\"playing\",\"position\":0,\"track\":{\"name\":\"Earlier\"}}\n"},
		{"pause", "{\"state\":\"paused\",\"position\":19,\"track\":{\"name\":\"Song\"}}\n"},
		{"resume", "{\"state\":\"playing\",\"position\":19,\"track\":{\"name\":\"Song\"}}\n"},
		{"toggle", "{\"state\":\"paused\",\"position\":12,\"track\":{\"name\":\"Song\"}}\n"},
		{"shuffle", "{\"shuffle\":true}\n"},
		{"repeat", "{\"repeat\":\"one\"}\n"},
		{"volume", "{\"volume\":42,\"muted\":false}\n"},
		{"mute", "{\"volume\":42,\"muted\":true}\n"},
		{"play", "{\"state\":\"playing\",\"position\":5,\"track\":{\"name\":\"Song\"}}\n"},
	}

	for _, tc := range actionCases {
		backend.nextJSON = tc.json
		backend.nextErr = nil
		backend.reset()
		if rec := doReq(authSrv, "POST", "/"+tc.action, nil); rec.Code != http.StatusUnauthorized {
			t.Fatalf("unauth /%s = %d, want 401", tc.action, rec.Code)
		}
		rec := doReq(srv, "POST", "/"+tc.action, nil)
		if rec.Code != http.StatusOK || rec.Header().Get("Content-Type") != "application/json" || rec.Body.String() != tc.json {
			t.Fatalf("/%s = %d %q, want 200 %q", tc.action, rec.Code, rec.Body.String(), tc.json)
		}
		if act, _ := backend.last(); act != tc.action {
			t.Fatalf("last action = %q, want %q", act, tc.action)
		}
	}

	// /next error, 404, 405
	backend.nextErr = errors.New("boom")
	rec := doReq(srv, "POST", "/next", nil)
	if rec.Code != http.StatusInternalServerError || !strings.Contains(rec.Body.String(), `"track":null`) || strings.Contains(rec.Body.String(), `"server"`) {
		t.Fatalf("/next error = %d %s", rec.Code, rec.Body.String())
	}
	if rec := doReq(srv, "GET", "/nope", nil); rec.Code != http.StatusNotFound {
		t.Fatalf("/nope = %d, want 404", rec.Code)
	}
	if rec := doReq(srv, "DELETE", "/play", nil); rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("DELETE /play = %d, want 405", rec.Code)
	}

	// /info running and failure
	backend.nextErr = nil
	backend.nextJSON = "{\"music\":{\"running\":true,\"playerState\":\"playing\"},\"track\":{\"name\":\"Song\"}}\n"
	rec = doReq(srv, "GET", "/info", nil)
	if rec.Code != http.StatusOK ||
		!strings.Contains(rec.Body.String(), `"hostname":"test-mac"`) ||
		!strings.Contains(rec.Body.String(), `"version":"`+playerVersion+`"`) ||
		!strings.Contains(rec.Body.String(), `"playerState":"playing"`) {
		t.Fatalf("/info = %d %s", rec.Code, rec.Body.String())
	}
	for _, a := range actions {
		if !strings.Contains(rec.Body.String(), `"/`+a+`"`) {
			t.Fatalf("/info missing endpoint /%s", a)
		}
	}

	backend.nextErr = errors.New("failed")
	rec = doReq(srv, "GET", "/info", nil)
	if rec.Code != http.StatusInternalServerError || !strings.Contains(rec.Body.String(), `"error":"failed to query Music app"`) {
		t.Fatalf("/info failure = %d %s", rec.Code, rec.Body.String())
	}

	// Seek
	backend.nextErr = nil
	backend.nextJSON = "{\"state\":\"playing\",\"position\":42,\"track\":null}\n"
	rec = doReq(srv, "POST", "/seek?position=42", nil)
	if act, amt := backend.last(); rec.Code != http.StatusOK || act != "seek" || amt != 42 {
		t.Fatalf("seek = %d (%q, %d)", rec.Code, act, amt)
	}
	if rec := doReq(srv, "POST", "/seek?position=-1", nil); rec.Code != http.StatusBadRequest {
		t.Fatalf("seek -1 = %d, want 400", rec.Code)
	}
	if rec := doReq(srv, "POST", "/seek", nil); rec.Code != http.StatusBadRequest {
		t.Fatalf("seek missing = %d, want 400", rec.Code)
	}

	// Volume amount parsing & endpoints
	for _, bad := range []string{"", "?amount", "?amount=", "?amount=101", "?amount=-1", "?amount=1.2", "?amount=0&amount=50"} {
		backend.reset()
		if rec := doReq(srv, "POST", "/volume/set"+bad, nil); rec.Code != http.StatusBadRequest {
			t.Fatalf("/volume/set%s = %d, want 400", bad, rec.Code)
		}
	}
	for _, level := range []int{0, 50, 100} {
		backend.nextJSON = "{\"volume\":50,\"muted\":false}\n"
		rec = doReq(srv, "POST", "/volume/set?amount="+strconv.Itoa(level), nil)
		if act, amt := backend.last(); rec.Code != http.StatusOK || act != "volume/set" || amt != level {
			t.Fatalf("/volume/set %d = %d (%q, %d)", level, rec.Code, act, amt)
		}
	}
	backend.nextJSON = "{\"volume\":75,\"muted\":false}\n"
	rec = doReq(srv, "GET", "/volume/up", nil)
	if _, amt := backend.last(); rec.Code != http.StatusOK || amt != defaultVolumeStep {
		t.Fatalf("/volume/up default = %d %d", rec.Code, amt)
	}
	rec = doReq(srv, "GET", "/volume/up?amount=25", nil)
	if _, amt := backend.last(); rec.Code != http.StatusOK || amt != 25 {
		t.Fatalf("/volume/up 25 = %d %d", rec.Code, amt)
	}
	if rec := doReq(srv, "GET", "/volume/up?amount=0", nil); rec.Code != http.StatusBadRequest {
		t.Fatalf("/volume/up 0 = %d, want 400", rec.Code)
	}
	if rec := doReq(srv, "GET", "/volume/down?amount=101", nil); rec.Code != http.StatusBadRequest {
		t.Fatalf("/volume/down 101 = %d, want 400", rec.Code)
	}
}

func TestSSEStream(t *testing.T) {
	backend := &fakeBackend{nextJSON: "{\"state\":\"playing\"}\n"}
	srv := newTestServer("Secret", backend)
	defer srv.Close()

	ts := httptest.NewServer(srv)
	defer ts.Close()

	// Unauthenticated /events -> 401
	resp, err := http.Get(ts.URL + "/events")
	if err != nil {
		t.Fatal(err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("unauth /events = %d, want 401", resp.StatusCode)
	}

	// Authenticated /events receives connected comment + initial JSON snapshot.
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, ts.URL+"/events", nil)
	req.Header.Set("Authorization", "Bearer Secret")
	resp, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK || resp.Header.Get("Content-Type") != "text/event-stream" {
		t.Fatalf("/events headers = %d %q", resp.StatusCode, resp.Header.Get("Content-Type"))
	}

	reader := bufio.NewReader(resp.Body)
	var gotData string
	for i := 0; i < 6; i++ {
		line, err := reader.ReadString('\n')
		if err != nil {
			t.Fatalf("reading SSE stream: %v", err)
		}
		if strings.HasPrefix(line, "data: ") {
			gotData = line
			break
		}
	}
	if gotData != "data: {\"state\":\"playing\"}\n" {
		t.Fatalf("SSE frame = %q, want data: {\"state\":\"playing\"}\\n", gotData)
	}
}
