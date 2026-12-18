package main

import (
	"bytes"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"strconv"
	"strings"
)

const (
	playerVersion     = "1.0.0"
	defaultPort       = 8888
	defaultVolumeStep = 5
	configRelPath     = "/.config/player/config.ini"
	maxTokenBytes     = 1024
)

type Config struct {
	Port        uint16
	BindAddress string
	Token       string
}

type configError struct {
	msg       string
	showUsage bool
}

func (e *configError) Error() string { return e.msg }

type resolutionKind int

const (
	resolutionOK resolutionKind = iota
	resolutionVersion
	resolutionHelp
)

type configResolution struct {
	kind   resolutionKind
	config Config
	text   string
}

func formatUsage(prog string) string {
	return fmt.Sprintf(
		"Usage: %s [-p PORT | --port PORT | --port=PORT | PORT] [-t TOKEN | --token TOKEN | --token=TOKEN]\n"+
			"         [-b IP | --bind IP | --bind=IP]\n"+
			"         [--help | --version]\n"+
			"Bind precedence: CLI > PLAYER_BIND > config bind > 0.0.0.0\n"+
			"Config file: ~%s\n"+
			"Port precedence: CLI > PLAYER_PORT > config port > %d\n"+
			"Token precedence: CLI > PLAYER_TOKEN > config token > authentication off\n"+
			"When configured, every request requires Authorization: Bearer <token>.",
		prog, configRelPath, defaultPort,
	)
}

func parsePort(s string) (uint16, bool) {
	if s == "" {
		return 0, false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return 0, false
		}
	}
	n, err := strconv.Atoi(s)
	if err != nil || n < 1 || n > 65535 {
		return 0, false
	}
	return uint16(n), true
}

func isValidIPv4(s string) bool {
	addr, err := netip.ParseAddr(s)
	return err == nil && addr.Is4()
}

func isValidToken(token string) bool {
	if len(token) == 0 || len(token) > maxTokenBytes {
		return false
	}
	i := 0
	for i < len(token) {
		b := token[i]
		isBase := (b >= 'a' && b <= 'z') ||
			(b >= 'A' && b <= 'Z') ||
			(b >= '0' && b <= '9') ||
			b == '-' || b == '.' || b == '_' || b == '~' || b == '+' || b == '/'
		if !isBase {
			break
		}
		i++
	}
	if i == 0 {
		return false
	}
	for i < len(token) {
		if token[i] != '=' {
			return false
		}
		i++
	}
	return true
}

func isASCIIWS(b byte) bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\r' || b == '\v' || b == '\f'
}

func trimASCII(s string) string {
	start := 0
	for start < len(s) && isASCIIWS(s[start]) {
		start++
	}
	end := len(s)
	for end > start && isASCIIWS(s[end-1]) {
		end--
	}
	return s[start:end]
}

func readConfigFile(path string, cfg *Config, needPort, needToken, needBind bool) error {
	if path == "" || (!needPort && !needToken && !needBind) {
		return nil
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return &configError{msg: fmt.Sprintf("%s: %v", path, err)}
	}
	if bytes.IndexByte(raw, 0) >= 0 {
		return &configError{msg: fmt.Sprintf("error: invalid config file %s", path)}
	}

	lines := strings.Split(string(raw), "\n")
	for _, rawLine := range lines {
		if !needPort && !needToken && !needBind {
			break
		}
		line := trimASCII(rawLine)
		if line == "" || line[0] == '#' || line[0] == ';' || line[0] == '[' {
			continue
		}
		sep := strings.IndexAny(line, " \t=:")
		if sep < 0 {
			sep = len(line)
		}
		rawKey := line[:sep]
		lowerKey := strings.ToLower(rawKey)
		isTokenKey := lowerKey == "token"
		isBindKey := lowerKey == "bind"

		after := sep
		for after < len(line) && (line[after] == ' ' || line[after] == '\t') {
			after++
		}
		hasEq := after < len(line) && line[after] == '='
		if ((needToken && isTokenKey) || (needBind && isBindKey)) && !hasEq {
			name := "bind"
			if isTokenKey {
				name = "token"
			}
			return &configError{msg: fmt.Sprintf("error: expected %s = VALUE in %s", name, path)}
		}
		if !hasEq {
			continue
		}

		val := line[after+1:]
		if cIdx := strings.IndexAny(val, "#;"); cIdx >= 0 {
			// Never silently shorten a token containing an invalid character.
			if !isTokenKey || cIdx == 0 || isASCIIWS(val[cIdx-1]) {
				val = val[:cIdx]
			}
		}
		val = trimASCII(val)

		switch {
		case needPort && lowerKey == "port":
			p, ok := parsePort(val)
			if !ok {
				return &configError{msg: fmt.Sprintf("error: invalid port in %s", path)}
			}
			cfg.Port = p
			needPort = false
		case needToken && isTokenKey:
			if !isValidToken(val) {
				return &configError{msg: fmt.Sprintf("error: invalid token in %s", path)}
			}
			cfg.Token = val
			needToken = false
		case needBind && isBindKey:
			if !isValidIPv4(val) {
				return &configError{msg: fmt.Sprintf("error: invalid IPv4 bind address in %s", path)}
			}
			cfg.BindAddress = val
			needBind = false
		}
	}
	return nil
}

func resolveSettings(args []string, lookupEnv func(string) (string, bool), configPath string) (configResolution, error) {
	prog := "player"
	if len(args) > 0 {
		prog = args[0]
	}

	var (
		portVal  string
		hasPort  bool
		tokenVal string
		hasToken bool
		bindVal  string
		hasBind  bool
	)

	for i := 1; i < len(args); i++ {
		arg := args[i]
		switch {
		case arg == "--version":
			return configResolution{kind: resolutionVersion, text: "player " + playerVersion}, nil
		case arg == "-h" || arg == "--help":
			return configResolution{kind: resolutionHelp, text: formatUsage(prog)}, nil
		case arg == "-p" || arg == "--port":
			if i+1 >= len(args) {
				return configResolution{}, &configError{msg: fmt.Sprintf("error: %s requires a port number", arg)}
			}
			i++
			portVal, hasPort = args[i], true
		case strings.HasPrefix(arg, "--port="):
			portVal, hasPort = strings.TrimPrefix(arg, "--port="), true
		case arg == "-t" || arg == "--token":
			if i+1 >= len(args) || strings.HasPrefix(args[i+1], "-") {
				return configResolution{}, &configError{
					msg: fmt.Sprintf("error: %s requires a token (use --token=VALUE for a leading dash)", arg),
				}
			}
			i++
			tokenVal, hasToken = args[i], true
		case strings.HasPrefix(arg, "--token="):
			tokenVal, hasToken = strings.TrimPrefix(arg, "--token="), true
		case arg == "-b" || arg == "--bind":
			if i+1 >= len(args) {
				return configResolution{}, &configError{msg: fmt.Sprintf("error: %s requires an IPv4 address", arg)}
			}
			i++
			bindVal, hasBind = args[i], true
		case strings.HasPrefix(arg, "--bind="):
			bindVal, hasBind = strings.TrimPrefix(arg, "--bind="), true
		case !strings.HasPrefix(arg, "-") && !hasPort:
			portVal, hasPort = arg, true
		default:
			return configResolution{}, &configError{msg: "error: unexpected argument", showUsage: true}
		}
	}

	if !hasPort {
		if v, ok := lookupEnv("PLAYER_PORT"); ok && v != "" {
			portVal, hasPort = v, true
		}
	}
	if !hasToken {
		if v, ok := lookupEnv("PLAYER_TOKEN"); ok {
			tokenVal, hasToken = v, true
		}
	}
	if !hasBind {
		if v, ok := lookupEnv("PLAYER_BIND"); ok {
			bindVal, hasBind = v, true
		}
	}

	cfg := Config{
		Port:        defaultPort,
		BindAddress: "0.0.0.0",
	}

	if hasBind {
		if !isValidIPv4(bindVal) {
			return configResolution{}, &configError{msg: "error: invalid IPv4 bind address"}
		}
		cfg.BindAddress = bindVal
	}
	if hasPort {
		p, ok := parsePort(portVal)
		if !ok {
			return configResolution{}, &configError{msg: "error: invalid port (expected 1-65535)"}
		}
		cfg.Port = p
	}
	if hasToken {
		if !isValidToken(tokenVal) {
			return configResolution{}, &configError{
				msg: fmt.Sprintf("error: invalid token (expected 1-%d bearer token characters)", maxTokenBytes),
			}
		}
		cfg.Token = tokenVal
	}

	if err := readConfigFile(configPath, &cfg, !hasPort, !hasToken, !hasBind); err != nil {
		return configResolution{}, err
	}

	return configResolution{kind: resolutionOK, config: cfg}, nil
}
