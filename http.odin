package player

import "core:crypto"
import "core:fmt"
import "core:strings"

PAGE :: #load("index.html", string)
ENDPOINTS :: [?]string{
	"/info", "/now", "/events", "/artwork", "/play", "/pause", "/resume",
	"/toggle", "/next", "/previous", "/seek", "/shuffle", "/repeat", "/volume",
	"/volume/up", "/volume/down", "/volume/set", "/mute",
}

Request :: struct {
	method, path, query: string,
	has_query: bool,
	value: int,
}

Response :: struct {
	status: int,
	mime, body: string,
}

failure :: proc(code: int, message: string) -> Response {
	return {code, "text/plain", message}
}

header :: proc(r: Response) -> string {
	if r.mime == "text/event-stream" {
		return "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache, no-store\r\nX-Accel-Buffering: no\r\nConnection: close\r\n\r\n"
	}
	reason := "Internal Server Error"
	switch r.status {
	case 200: reason = "OK"
	case 400: reason = "Bad Request"
	case 401: reason = "Unauthorized"
	case 403: reason = "Forbidden"
	case 404: reason = "Not Found"
	case 405: reason = "Method Not Allowed"
	case 503: reason = "Service Unavailable"
	}
	auth := r.status == 401 ? "WWW-Authenticate: Bearer\r\n" : ""
	return fmt.tprintf("HTTP/1.1 %d %s\r\n%sContent-Type: %s\r\nContent-Length: %d\r\n" +
		"Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nConnection: close\r\n\r\n",
		r.status, reason, auth, r.mime, len(r.body))
}

bearer :: proc(value, token: string) -> bool {
	if len(value) < 7 || !strings.equal_fold(value[:7], "Bearer ") { return false }
	key := strings.trim_left(value[7:], " ")
	return len(key) == len(token) && crypto.compare_constant_time(transmute([]byte)key, transmute([]byte)token) == 1
}

volume_amount :: proc(query: string, absolute: bool) -> int {
	amount := -1
	parts := query
	for part in strings.split_by_byte_iterator(&parts, '&') {
		if part == "amount" { return -1 }
		if !strings.has_prefix(part, "amount=") { continue }
		if amount >= 0 || len(part) > 10 { return -1 }
		amount = decimal(part[7:], 100)
		if amount < 0 || (!absolute && amount == 0) { return -1 }
	}
	return amount < 0 && !absolute ? 5 : amount
}

// A zero status means parsing succeeded and the request needs a backend.
parse_request :: proc(raw, token: string) -> (req: Request, reply: Response) {
	bad := failure(400, "bad request\n")
	denied := failure(401, "unauthorized\n")
	head := raw
	first, ok := strings.split_by_byte_iterator(&head, '\n')
	if !ok { return {}, bad }
	first = strings.trim_suffix(first, "\r")
	for ch in first {
		if ch < 32 || ch >= 127 { return {}, bad }
	}
	words := strings.split_n(first, " ", 4, context.temp_allocator)
	if len(words) != 3 || len(words[1]) > 255 || !strings.has_prefix(words[2], "HTTP/1.") {
		return {}, bad
	}
	public_page := words[0] == "GET" && words[1] == "/"
	authorized, forbidden := false, false
	// Ignore everything after the blank line, including apparent credentials.
	for {
		end := strings.index_byte(head, '\n')
		if end < 0 { return {}, bad }
		line := strings.trim_suffix(head[:end], "\r")
		head = head[end+1:]
		if line == "" { break }
		colon := strings.index_byte(line, ':')
		if colon <= 0 || strings.contains_any(line, "\r\x00") || strings.contains_any(line[:colon], " \t") {
			return {}, bad
		}
		key := line[:colon]
		value := strings.trim(line[colon+1:], " \t")
		if token != "" && strings.equal_fold(key, "Authorization") {
			if authorized || !bearer(value, token) { return {}, denied }
			authorized = true
		}
		if strings.equal_fold(key, "Sec-Fetch-Site") &&
		   !strings.equal_fold(value, "same-origin") && !strings.equal_fold(value, "none") {
			forbidden = true
		}
	}
	if forbidden && !public_page { return {}, failure(403, "forbidden\n") }
	if token != "" && !authorized && !public_page { return {}, denied }

	req.method = words[0]
	req.path = words[1]
	if pos := strings.index_byte(req.path, '?'); pos >= 0 {
		req.has_query = true
		req.query = req.path[pos+1:]
		req.path = req.path[:pos]
	}
	if req.method != "GET" && req.method != "POST" { return req, failure(405, "method not allowed\n") }
	if req.method == "GET" && req.path == "/" { return req, {200, "text/html; charset=utf-8", PAGE} }
	found := false
	for path in ENDPOINTS {
		if req.path == path { found = true; break }
	}
	if !found { return req, failure(404, "not found\n") }
	switch req.path {
	case "/volume/up", "/volume/down", "/volume/set":
		req.value = volume_amount(req.query, req.path == "/volume/set")
		if req.value < 0 { return req, failure(400, "invalid volume amount\n") }
	case "/seek":
		if !strings.has_prefix(req.query, "position=") || len(req.query) > 17 {
			return req, failure(400, "invalid position\n")
		}
		req.value = decimal(req.query[9:], 99999999)
		if req.value < 0 { return req, failure(400, "invalid position\n") }
	}
	return
}
