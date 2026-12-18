package player

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import p "core:sys/posix"
import "core:testing"
import "core:time"

@(test)
configuration :: proc(t: ^testing.T) {
	defaults, msg := resolve({})
	testing.expect(t, msg == "" && defaults.bind == "0.0.0.0" && defaults.port == 8888)
	opts: Options
	testing.expect(t, arguments({"-p", "9300", "--token=-CliKey=="}, &opts) == "")
	testing.expect(t, read_config(&opts, "port=bad\ntoken: bad\nbind=127.0.0.1 ; local") == "")
	cfg, err := resolve(opts)
	testing.expect(t, err == "" && cfg.port == 9300 && cfg.token == "-CliKey==" && cfg.bind == "127.0.0.1")
	opts = {}
	testing.expect(t, arguments({"9500"}, &opts) == "")
	testing.expect(t, read_config(&opts, "[server]\n Token = File-Key== # inline\nport=9123") == "")
	cfg, err = resolve(opts)
	testing.expect(t, err == "" && cfg.port == 9500 && cfg.token == "File-Key==")
	for bad in ([]string{"", "0", "65536", "-1", "1_2", "+1"}) {
		_, err = resolve({.Port = bad, .Bind = nil, .Token = nil})
		testing.expect(t, err != "")
	}
	for bad in ([]string{"", "=", "a=b", "two words", "a#b", "abc\n"}) {
		_, err = resolve({.Port = nil, .Bind = nil, .Token = bad})
		testing.expect(t, err != "")
	}
	_, err = resolve({.Port = nil, .Bind = "300.0.0.1", .Token = nil})
	testing.expect(t, err != "")
	opts = {}
	testing.expect(t, arguments({"-t"}, &opts) != "")
	testing.expect(t, read_config(&opts, "token: bad") != "")
}

@(test)
authentication :: proc(t: ^testing.T) {
	AUTH :: "Authorization: Bearer Secret\r\n"
	for extra in ([]string{"", "Authorization: Bearer secret\r\n", "Authorization: Basic Secret\r\n",
						  AUTH+AUTH, "\r\n"+AUTH, "X-"+AUTH}) {
		raw := fmt.tprintf("POST /play HTTP/1.1\r\n%s\r\n", extra)
		_, r := parse_request(raw, "Secret")
		testing.expect(t, r.status == 401 && strings.contains(header(r), "WWW-Authenticate: Bearer"))
	}
	for path in ENDPOINTS {
		_, r := parse_request(fmt.tprintf("GET %s HTTP/1.1\r\n\r\n", path), "Secret")
		testing.expect(t, r.status == 401)
	}
	req, r := parse_request("POST /play HTTP/1.1\r\nauthorization:\tbearer Secret \r\n\r\n", "Secret")
	testing.expect(t, r.status == 0 && req.path == "/play")
	_, r = parse_request("GET / HTTP/1.1\r\nSec-Fetch-Site: cross-site\r\n\r\n", "Secret")
	testing.expect(t, r.status == 200 && r.body == PAGE)
	_, r = parse_request("GET /?a HTTP/1.1\r\n\r\n", "Secret")
	testing.expect(t, r.status == 401)
}

@(test)
browser_requests :: proc(t: ^testing.T) {
	for site in ([]string{"same-origin", "none", "cross-site", "same-site"}) {
		raw := fmt.tprintf("GET /now HTTP/1.1\r\nSec-Fetch-Site: %s\r\n\r\n", site)
		_, r := parse_request(raw, "")
		permitted := site == "same-origin" || site == "none"
		testing.expect(t, r.status == (permitted ? 0 : 403))
	}
	for target in ([]string{"/\x1bplay", "/seek", "/seek?position=-1", "/seek?position=123456789",
		"/volume/set", "/volume/up?amount=0", "/volume/set?amount=101", "/volume/down?amount=1&amount=2",
		"/volume/set?amount=", "/volume/up?amount"}) {
		_, r := parse_request(fmt.tprintf("POST %s HTTP/1.1\r\n\r\n", target), "")
		testing.expectf(t, r.status == 400, "expected 400 for %s", target)
	}
	_, r := parse_request("GET /now HTTP/1.1\r\n", "")
	testing.expect(t, r.status == 400)
	_, r = parse_request("DELETE /play HTTP/1.1\r\n\r\n", "")
	testing.expect(t, r.status == 405)
	_, r = parse_request("GET /unknown HTTP/1.1\r\n\r\n", "")
	testing.expect(t, r.status == 404)
	testing.expect(t, volume_amount("other=a&amount=100", false) == 100)
	testing.expect(t, volume_amount("amount=0", true) == 0)
}

fake_query :: proc(action: string, value: int) -> string {
	if action == "artwork" { return "42\n\nGIF89a000000" }
	return fmt.tprintf(`{{"action":"%s","value":%d}}`, action, value)
}

@(test)
routes :: proc(t: ^testing.T) {
	s := Server{start = time.tick_now(), hostname = "test\"host", query = fake_query, cfg = {token = "Secret"} }
	testing.expect(t, len(ENDPOINTS) == 18)
	for path in ENDPOINTS {
		query := ""
		expected := 0
		switch path {
		case "/seek": query = "?position=42"; expected = 42
		case "/volume/set": query = "?amount=71"; expected = 71
		case "/volume/down", "/volume/up": expected = 5
		case "/artwork": query = "?id=42"
		}
		raw := fmt.tprintf("POST %s%s HTTP/1.1\r\nAuthorization: Bearer Secret\r\n\r\n", path, query)
		req, early := parse_request(raw, s.cfg.token)
		testing.expect(t, early.status == 0 && req.value == expected)
		r := route(&s, req)
		testing.expectf(t, r.status == 200, "failed %s: %s", path, r.body)
		switch path {
		case "/events": testing.expect(t, r.mime == "text/event-stream")
		case "/artwork": testing.expect(t, r.body == "GIF89a000000")
		case:
			testing.expect(t, json.is_valid(transmute([]byte)r.body, .JSON))
			testing.expect(t, strings.contains(r.body, fmt.tprintf(`"action":"%s"`, path[1:])))
			if path == "/info" {
				testing.expect(t, !strings.contains(r.body, "Secret"))
				testing.expect(t, strings.contains(r.body, `"server":`))
			}
		}
	}
}

@(test)
automation_errors :: proc(t: ^testing.T) {
	testing.expect(t, object("{broken}") == "")
	s := Server{start = time.tick_now(), query = proc(_: string, _: int) -> string { return ""} }
	for path in ([]string{"/info", "/volume", "/play"}) {
		r := route(&s, {path = path})
		testing.expect(t, r.status == 500 && json.is_valid(transmute([]byte)r.body, .JSON))
		testing.expect(t, strings.contains(r.body, `"error"`))
	}
	testing.expect(t, route(&s, {path = "/artwork"}).status == 404)
}

@(test)
stale_artwork :: proc(t: ^testing.T) {
	last: Cover
	IMAGE :: "\xff\xd8\xff123456789\x00\n"
	r := cover_response(&last, "1\na\n"+IMAGE, {has_query = true, query = "id=2"})
	testing.expect(t, r.status == 404)
	testing.expect(t, cover_response(&last, "1\na\n"+IMAGE, {}).body == IMAGE)
	testing.expect(t, cover_response(&last, "2\na\n"+IMAGE, {}).status == 200)
	for _ in 0..<2 {
		testing.expect(t, cover_response(&last, "3\nb\n"+IMAGE, {}).status == 404)
	}
	testing.expect(t, cover_response(&last, "3\n\n"+IMAGE, {}).status == 200)
	testing.expect(t, cover_response(&last, "3\nb\nRIFF0000WEBP", {}).mime == "image/webp")
	testing.expect(t, image_type("\x89PNG\r\n\x1a\n1234") == "image/png")
	testing.expect(t, image_type("<html></html>") == "")
}

@(test)
stream_socket :: proc(t: ^testing.T) {
	pair: [2]p.FD
	if !testing.expect(t, p.socketpair(.UNIX, .STREAM, .IP, &pair) == .OK) { return }
	defer p.close(pair[0])
	defer p.close(pair[1])
	s := Server{start = time.tick_now(), query = fake_query}
	client: Pending
	testing.expect(t, send_all(pair[0], "GET /events HTTP/1.1\r\n\r"))
	testing.expect(t, receive(&s, pair[1], &client) == .More)
	testing.expect(t, send_all(pair[0], "\n"))
	if !testing.expect(t, receive(&s, pair[1], &client) == .Stream) { return }
	publish(&s)
	buf: [1024]byte
	n := p.read(pair[0], raw_data(buf[:]), len(buf))
	if !testing.expect(t, n > 0) { return }
	received := string(buf[:n])
	testing.expect(t, strings.contains(received, "text/event-stream"))
	testing.expect(t, strings.has_suffix(received, "data: {\"action\":\"events\",\"value\":0}\n\n"))
	s.count = len(s.streams)
	testing.expect(t, route(&s, {path = "/events"}).status == 503)
}
