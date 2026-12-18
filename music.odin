package player

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:io"
import "core:os"
import "core:strings"

MUSIC :: #load("scripts/music.js", string)
ARTWORK :: #load("scripts/artwork.js", string)
VOLUME :: #load("scripts/volume.applescript", string)

Query :: #type proc(action: string, value: int) -> string

is_volume :: proc(action: string) -> bool {
	return action == "mute" || strings.has_prefix(action, "volume")
}

run_script :: proc(action: string, value: int) -> string {
	lang, script := "JavaScript", MUSIC
	limit := 256 * 1024
	if is_volume(action) {
		lang, script = "AppleScript", VOLUME
	} else if action == "artwork" {
		script = ARTWORK
		limit = 12 * 1024 * 1024
	}

	reader, writer, pipe_err := os.pipe()
	if pipe_err != nil { return "" }
	args := []string{"/usr/bin/osascript", "-l", lang, "-e", script, "--", action, fmt.tprintf("%d", value)}
	child, err := os.process_start({command = args, stdout = writer, stderr = os.stderr})
	os.close(writer)
	if err != nil { os.close(reader); return "" }

	// Drain before waiting and close the read end on oversized output.
	output := make([dynamic]byte, 0, 4096, context.temp_allocator)
	buf: [16384]byte
	valid := true
	for {
		n, read_err := os.read(reader, buf[:])
		if len(output)+n > limit { valid = false; break }
		append(&output, ..buf[:n])
		if read_err == io.Error.EOF || read_err == .Broken_Pipe { break }
		if read_err != nil { valid = false; break }
		if n == 0 { break }
	}
	os.close(reader)
	state, wait_err := os.process_wait(child)
	if !valid || wait_err != nil || !state.success || state.exit_code != 0 { return "" }
	return string(output[:])
}

Cover :: struct {image, album: u64}

image_type :: proc(data: string) -> string {
	if len(data) < 12 { return "" }
	switch {
	case data[:3] == "\xff\xd8\xff": return "image/jpeg"
	case data[:8] == "\x89PNG\r\n\x1a\n": return "image/png"
	case data[:4] == "GIF8": return "image/gif"
	case data[:4] == "RIFF" && data[8:12] == "WEBP": return "image/webp"
	}
	return ""
}

cover_response :: proc(last: ^Cover, raw: string, req: Request) -> Response {
	missing := failure(404, "no artwork\n")
	data := raw
	id, _ := strings.split_by_byte_iterator(&data, '\n')
	album, _ := strings.split_by_byte_iterator(&data, '\n')
	if req.has_query && (!strings.has_prefix(req.query, "id=") || req.query[3:] != id) { return missing }
	mime := image_type(data)
	if mime == "" { return missing }
	// An empty album identifies a verified Now Playing cover. Library
	// artwork can lag behind the track change and needs a fingerprint check.
	if album != "" {
		next := Cover{hash.fnv64a(transmute([]byte)data), hash.fnv64a(transmute([]byte)album)}
		if last.image == next.image && last.album != 0 && last.album != next.album { return missing }
		last^ = next
	}
	return {200, mime, data}
}

object :: proc(raw: string) -> string {
	data := strings.trim_space(raw)
	if len(data) < 2 || data[0] != '{' || data[len(data)-1] != '}' || strings.contains_any(data, "\r\n") { return "" }
	if !json.is_valid(transmute([]byte)data, .JSON) { return "" }
	return data
}
