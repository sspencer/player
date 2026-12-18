package player

import "core:fmt"
import "core:os"
import "core:strings"
import p "core:sys/posix"

VERSION :: "1.0.0"
USAGE :: `Usage: player [-p PORT | --port PORT | PORT] [-b IP | --bind IP] [-t TOKEN | --token TOKEN]
	   player [--help | --version]
Long options accept --name=value. Use --token=VALUE for a leading dash.
Options override PLAYER_PORT, PLAYER_BIND and PLAYER_TOKEN, then ~/.config/player/config.ini.
Defaults to 0.0.0.0:8888 with authentication off.`

Config :: struct {
	bind: string,
	addr: p.in_addr,
	port: u16,
	token: string,
}

Option :: enum {Port, Bind, Token}
Options :: [Option]Maybe(string)

decimal :: proc(s: string, limit: int) -> int {
	if s == "" { return -1 }
	n := 0
	for i in 0..<len(s) {
		if s[i] < '0' || s[i] > '9' { return -1 }
		n = 10*n + int(s[i]-'0')
		if n > limit { return -1 }
	}
	return n
}

arguments :: proc(args: []string, opts: ^Options) -> string {
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "--help" || arg == "-h" { fmt.println(USAGE); os.exit(0) }
		if arg == "--version" { fmt.println("player", VERSION); os.exit(0) }
		key := arg
		eq := strings.index_byte(arg, '=')
		if eq >= 0 && strings.has_prefix(arg, "--") { key = arg[:eq] }
		field: Option
		switch key {
		case "-b", "--bind": field = .Bind
		case "-p", "--port": field = .Port
		case "-t", "--token": field = .Token
		case:
			if strings.has_prefix(arg, "-") || opts[.Port] != nil { return "unexpected argument" }
			opts[.Port] = arg
			continue
		}
		if eq >= 0 {
			opts[field] = arg[eq+1:]
		} else {
			i += 1
			if i >= len(args) || strings.has_prefix(args[i], "-") { return "missing option value" }
			opts[field] = args[i]
		}
	}
	return ""
}

complete :: proc(opts: Options) -> bool {
	return opts[.Port] != nil && opts[.Bind] != nil && opts[.Token] != nil
}

// Fill only missing values, preserving higher priority options even when the
// corresponding file entry is malformed.
read_config :: proc(opts: ^Options, data: string) -> string {
	lines := data
	for raw in strings.split_by_byte_iterator(&lines, '\n') {
		if complete(opts^) { break }
		if strings.contains(raw, "\x00") { return "invalid config file" }
		line := strings.trim_space(raw)
		end := strings.index_any(line, " \t=:")
		if end < 0 { end = len(line) }
		key := line[:end]
		field: Option
		switch {
		case strings.equal_fold(key, "bind"): field = .Bind
		case strings.equal_fold(key, "port"): field = .Port
		case strings.equal_fold(key, "token"): field = .Token
		case: continue
		}
		if opts[field] != nil { continue }
		rest := strings.trim_left_space(line[end:])
		if !strings.has_prefix(rest, "=") { return "expected key = value in config file" }
		value := rest[1:]
		pos := strings.index_any(value, "#;")
		// A comment marker inside a token is invalid, never truncate it.
		if pos >= 0 && (field != .Token || pos == 0 || value[pos-1] == ' ' || value[pos-1] == '\t') {
			value = value[:pos]
		}
		opts[field] = strings.trim_space(value)
	}
	return ""
}

resolve :: proc(opts: Options) -> (cfg: Config, err: string) {
	cfg.bind = opts[.Bind].(string) or_else "0.0.0.0"
	if strings.contains(cfg.bind, "\x00") || p.inet_pton(.INET, strings.clone_to_cstring(cfg.bind, context.temp_allocator), &cfg.addr) != .SUCCESS {
		return {}, "invalid IPv4 bind address"
	}
	port := decimal(opts[.Port].(string) or_else "8888", 65535)
	if port < 1 { return {}, "invalid port (expected 1-65535)" }
	cfg.port = u16(port)
	if token, ok := opts[.Token].(string); ok {
		base := strings.trim_right(token, "=")
		if base == "" || len(token) > 1024 { return {}, "invalid bearer token" }
		for ch in base {
			if !('A' <= ch && ch <= 'Z' || 'a' <= ch && ch <= 'z' || '0' <= ch && ch <= '9' ||
				strings.contains_rune("-._~+/", ch)) { return {}, "invalid bearer token" }
		}
		cfg.token = token
	}
	return
}

load_config :: proc() -> (Config, string) {
	opts: Options
	if err := arguments(os.args[1:], &opts); err != "" { return {}, err }
	names := [Option]string{.Port = "PLAYER_PORT", .Bind = "PLAYER_BIND", .Token = "PLAYER_TOKEN"}
	for key, field in names {
		if opts[field] != nil { continue }
		if value, found := os.lookup_env(key, context.allocator); found && (field != .Port || value != "") {
			opts[field] = value
		}
	}
	home := os.get_env("HOME", context.temp_allocator)
	if home != "" && !complete(opts) {
		path := fmt.tprintf("%s/.config/player/config.ini", home)
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil && err != .Not_Exist { return {}, "cannot read config.ini" }
		if msg := read_config(&opts, string(data)); msg != "" { return {}, msg }
	}
	return resolve(opts)
}
