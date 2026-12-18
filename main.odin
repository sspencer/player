package player

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import p "core:sys/posix"
import "core:time"

Server :: struct {
	cfg: Config,
	start: time.Tick,
	started_at, hostname: string,
	query: Query,
	cover: Cover,
	streams: [16]p.FD,
	count, due: int,
}

Server_Info :: struct {
	version, bind: string,
	port: u16,
	pid: int,
	hostname, started_at: string,
	uptime_seconds: int,
	endpoints: [len(ENDPOINTS)]string,
}

millis :: proc(s: ^Server) -> int {
	return int(time.tick_since(s.start)/time.Millisecond)
}

info :: proc(s: ^Server) -> string {
	metadata := Server_Info{
		version = VERSION, bind = s.cfg.bind, port = s.cfg.port, pid = int(p.getpid()),
		hostname = s.hostname, started_at = s.started_at, uptime_seconds = millis(s)/1000,
		endpoints = ENDPOINTS,
	}
	data, err := json.marshal(metadata, allocator = context.temp_allocator)
	if err != nil { return "{}" }
	return string(data)
}

route :: proc(s: ^Server, req: Request) -> Response {
	if req.path == "/events" {
		if s.count == len(s.streams) { return failure(503, "stream unavailable\n") }
		return {200, "text/event-stream", ": connected\n\n"}
	}
	action := req.path[1:]
	raw := s.query(action, req.value)
	if action == "artwork" { return cover_response(&s.cover, raw, req) }
	if action != "info" && action != "now" && action != "volume" {s.due = 0}
	body := object(raw)
	status := 200
	if body == "" {
		status = 500
		switch {
		case action == "info": body = `{"music":{"running":false,"error":"failed to query Music app"},"track":null}`
		case is_volume(action): body = `{"error":"volume command failed"}`
		case: body = `{"error":"Music command failed","track":null}`
		}
	}
	if action == "info" {
		separator := strings.trim_space(body[1:len(body)-1]) == "" ? "" : ","
		body = strings.concatenate({`{"server":`, info(s), separator, body[1:]}, context.temp_allocator)
	}
	return {status, "application/json", fmt.tprintf("%s\n", body)}
}

send_all :: proc(fd: p.FD, data: string) -> bool {
	remaining := data
	for len(remaining) > 0 {
		n := p.write(fd, raw_data(remaining), c.size_t(len(remaining)))
		if n < 0 && p.errno() == .EINTR { continue }
		if n <= 0 { return false }
		remaining = remaining[n:]
	}
	return true
}

publish :: proc(s: ^Server) {
	data := object(s.query("events", 0))
	if data == "" {data = `{"error":"Music unavailable"}` }
	frame := fmt.tprintf("data: %s\n\n", data)
	// Nonblocking streams share one snapshot. Drop slow readers rather than
	// queueing updates or holding up controls.
	for i := s.count-1; i >= 0; i -= 1 {
		fd := s.streams[i]
		if p.write(fd, raw_data(frame), c.size_t(len(frame))) != c.ssize_t(len(frame)) {
			p.close(fd)
			s.count -= 1
			s.streams[i] = s.streams[s.count]
		}
	}
	s.due = millis(s)+2000
}

Pending :: struct {
	peer: p.in_addr,
	expires, used: int,
	buf: [8192]byte,
}

Read_Result :: enum {More, Done, Stream}

// Keep partial requests in the poll set. Browsers often open connections
// speculatively, so one idle socket must not stall the other clients.
receive :: proc(s: ^Server, fd: p.FD, client: ^Pending) -> Read_Result {
	n := p.read(fd, &client.buf[client.used], c.size_t(len(client.buf)-client.used))
	if n < 0 && p.errno() == .EINTR { return .More }
	if n < 0 || n == 0 && client.used == 0 { return .Done }
	offset := max(0, client.used-2)
	client.used += int(n)
	data := string(client.buf[:client.used])
	if n > 0 && client.used < len(client.buf) &&
		!strings.contains(data[offset:], "\n\r\n") && !strings.contains(data[offset:], "\n\n") {
		return .More
	}
	req, reply := parse_request(data, s.cfg.token)
	if reply.status == 0 {reply = route(s, req)}
	stream := reply.mime == "text/event-stream"
	if stream && p.fcntl(fd, .SETFL, c.int(p.O_NONBLOCK)) < 0 {
		reply = failure(503, "stream unavailable\n")
		stream = false
	}
	stamp, _ := time.time_to_rfc3339(time.now(), include_nanos = false, allocator = context.temp_allocator)
	ip: [16]byte
	peer := p.inet_ntop(.INET, &client.peer, raw_data(ip[:]), len(ip))
	method := req.method == "" ? "-" : req.method
	path := req.path == "" ? "-" : req.path
	fmt.eprintfln("%s %s %s %s %d", stamp, string(peer), method, path, reply.status)
	if !send_all(fd, header(reply)) || !send_all(fd, reply.body) { return .Done }
	if stream {
		s.streams[s.count] = fd
		s.count += 1
		s.due = 0
		return .Stream
	}
	return .Done
}

serve :: proc(s: ^Server) -> string {
	listener := p.socket(.INET, .STREAM)
	if listener < 0 { return "socket" }
	defer p.close(listener)
	p.fcntl(listener, .SETFD, c.int(p.FD_CLOEXEC))
	yes: c.int = 1
	p.setsockopt(listener, p.SOL_SOCKET, .REUSEADDR, &yes, size_of(yes))
	addr := p.sockaddr_in{sin_len = size_of(p.sockaddr_in), sin_family = .INET,
						  sin_port = u16be(s.cfg.port), sin_addr = s.cfg.addr }
	if p.bind(listener, auto_cast &addr, size_of(addr)) != .OK { return "bind" }
	if p.listen(listener, 16) != .OK { return "listen" }
	fmt.printfln("Listening on %s:%d auth=%s", s.cfg.bind, s.cfg.port, s.cfg.token == "" ? "off" : "bearer")

	clients: [16]Pending
	polls: [len(clients)+1]p.pollfd
	for &slot in polls {slot = {fd = -1, events = {.IN}} }
	polls[0].fd = listener
	for {
		now := millis(s)
		if s.count > 0 && now >= s.due {
			publish(s)
			free_all(context.temp_allocator)
			now = millis(s)
		}
		wait := -1
		if s.count > 0 { wait = max(0, s.due-now) }
		for &slot, i in polls[1:] {
			if slot.fd < 0 { continue }
			left := max(0, clients[i].expires-now)
			if wait < 0 || left < wait { wait = left }
		}
		if p.poll(raw_data(polls[:]), len(polls), c.int(wait)) < 0 {
			if p.errno() == .EINTR { continue }
			return "poll"
		}
		now = millis(s)
		for &slot, i in polls[1:] {
			if slot.fd < 0 { continue }
			if .IN in slot.revents {
				result := receive(s, slot.fd, &clients[i])
				// Release the previous cover before handling another browser.
				free_all(context.temp_allocator)
				if result == .More && now < clients[i].expires { continue }
				if result == .Stream { slot.fd = -1; continue }
			} else if slot.revents == {} && now < clients[i].expires { continue }
			p.close(slot.fd)
			slot.fd = -1
		}
		if .IN not_in polls[0].revents { continue }
		peer: p.sockaddr_in
		size: p.socklen_t = size_of(peer)
		fd := p.accept(listener, auto_cast &peer, &size)
		if fd < 0 {
			if p.errno() == .EINTR { continue }
			return "accept"
		}
		p.fcntl(fd, .SETFD, c.int(p.FD_CLOEXEC))
		timeout := p.timeval{tv_sec = 5}
		p.setsockopt(fd, p.SOL_SOCKET, .SNDTIMEO, &timeout, size_of(timeout))
		assigned := false
		for &slot, i in polls[1:] {
			if slot.fd >= 0 { continue }
			slot.fd = fd
			clients[i] = {peer = peer.sin_addr, expires = millis(s)+5000}
			assigned = true
			break
		}
		if !assigned {p.close(fd)}
	}
}

main :: proc() {
	cfg, err := load_config()
	if err != "" { fmt.eprintln("error:", err); os.exit(1) }
	if !os.unset_env("PLAYER_TOKEN") {
		fmt.eprintln("could not remove PLAYER_TOKEN from the child environment")
		os.exit(1)
	}
	p.signal(.SIGPIPE, auto_cast p.SIG_IGN)
	host: [256]byte
	p.gethostname(auto_cast &host[0], len(host)-1)
	started, _ := time.time_to_rfc3339(time.now(), include_nanos = false)
	s := Server{cfg = cfg, start = time.tick_now(), started_at = started,
				hostname = strings.trim_right_null(string(host[:])), query = run_script }
	msg := serve(&s)
	fmt.eprintln(msg, p.errno())
	os.exit(1)
}
