#define _POSIX_C_SOURCE 200809L

#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "index_html.h"

extern char **environ;

#define PLAYER_VERSION "1.0.0"
#define DEFAULT_PORT 8888
#define DEFAULT_VOLUME_STEP 5
#define CONFIG_REL_PATH "/.config/player/config.ini"
#define MAX_INFO_BYTES (256 * 1024)
#define MAX_ART_BYTES (12 * 1024 * 1024)
#define MAX_STREAMS 16
#define MAX_PENDING 16
#define MAX_TOKEN_BYTES 1024

typedef struct {
    uint16_t port;
    struct in_addr bind_addr;
    time_t start_time;
    char hostname[256];
    char token[MAX_TOKEN_BYTES + 1];
} server_info_t;

#ifndef PLAYER_TEST
static volatile sig_atomic_t g_stop = 0;

static void handle_signal(int sig) {
    (void)sig;
    g_stop = 1;
}

static const char *VOLUME_SCRIPT =
    "on run argv\n"
    "set cmd to item 1 of argv\n"
    "set amount to (item 2 of argv) as integer\n"
    "if cmd is \"volume/up\" or cmd is \"volume/down\" then\n"
    "    if cmd is \"volume/down\" then set amount to -amount\n"
    "    set v to (output volume of (get volume settings)) + amount\n"
    "    if v < 0 then set v to 0\n"
    "    if v > 100 then set v to 100\n"
    "    set volume output volume v\n"
    "else if cmd is \"volume/set\" then\n"
    "    set volume output volume amount\n"
    "else if cmd is \"mute\" then\n"
    "    if output muted of (get volume settings) then\n"
    "        set volume without output muted\n"
    "    else\n"
    "        set volume with output muted\n"
    "    end if\n"
    "end if\n"
    "set settingsRecord to get volume settings\n"
    "set levelValue to (output volume of settingsRecord) as integer\n"
    "set mutedValue to (output muted of settingsRecord) as boolean\n"
    "return \"{\\\"volume\\\":\" & (levelValue as text) & \",\\\"muted\\\":\" & (mutedValue as text) & \"}\"\n"
    "end run";

// NSAppleScript gives us the original image bytes without paths or temporary files.
static const char *ARTWORK_SCRIPT =
    "function run(){"
    "var m=Application('Music');"
    "if(!m.running())return;"
    "function identity(p){return JSON.stringify([p.persistentID||p.id,p.name,p.artist,p.album]);}"
    "var p=m.currentTrack.properties();"
    "var radio=false;"
    "if(p.class==='urlTrack'){"
    "    try{radio=!m.currentPlaylist.id();}catch(e){radio=true;}"
    "}"
    "ObjC.import('AppKit');"
    "var src='tell application \"Music\" to return raw data of artwork 1 of current track';"
    "var data=$.NSAppleScript.alloc.initWithSource(src).executeAndReturnError(null).data;"
    "if(identity(p)!==identity(m.currentTrack.properties()))return;"
    "var id=p.persistentID||p.id||'';"
    "var album=JSON.stringify([p.albumArtist||p.artist,p.album||p.name]);"
    "var header=id+'\\n'+(radio?'R':'T')+album+'\\n';"
    "var out=$.NSFileHandle.fileHandleWithStandardOutput;"
    "out.writeData($(header).dataUsingEncoding($.NSUTF8StringEncoding));"
    "if(data.length)out.writeData(data);"
    "}";

static const char *MUSIC_JXA_SCRIPT =
    "function run(argv){"
    "var action=argv&&argv.length>0?argv[0]:'info';"
    "function clean(v,d){"
    "if(d>4||v===null||v===undefined)return null;"
    "var t=typeof v;"
    "if(t==='boolean'||t==='number'||t==='string')return v;"
    "if(v instanceof Date)return v.toISOString();"
    "if(v instanceof Path)return String(v);"
    "if(Array.isArray(v))return v.map(function(x){return clean(x,d+1);});"
    "if(t==='function'||ObjectSpecifier.hasInstance(v)){"
    "try{return clean(v.name(),d+1);}catch(e){return null;}"
    "}"
    "if(t==='object'){"
    "var o={};var ks=Object.keys(v);"
    "for(var i=0;i<ks.length;i++){var k=ks[i];try{o[k]=clean(v[k],d+1);}catch(e){}}"
    "return o;"
    "}"
    "return null;"
    "}"
    "function trackId(m){"
    "try{return m.currentTrack.persistentID();}catch(e){}"
    "try{return m.currentTrack.id();}catch(e){}"
    "return null;"
    "}"
    "var m=Application('Music');"
    "var running=false;"
    "try{running=m.running();}catch(e){}"
    "function snapshot(state,position,track,id){"
    "var data={state:state,position:position,track:track};"
    "if(action==='events'){"
    "    data.id=id;"
    "    try{data.shuffle=running&&m.shuffleEnabled();"
    "        data.repeat=running?m.songRepeat():'off';}catch(e){}"
    "    try{var app=Application.currentApplication();app.includeStandardAdditions=true;"
    "        var v=app.getVolumeSettings();data.volume=v.outputVolume;data.muted=v.outputMuted;}catch(e){}"
    "}"
    "return JSON.stringify(data);"
    "}"
    "if(action==='seek'){"
    "    if(!running)throw Error('Music is closed');"
    "    m.playerPosition=Number(argv[1]);"
    "}"
    "if(action==='play'){m.play();running=true;}"
    "if(action==='pause'&&running)m.pause();"
    "if(action==='resume'&&running&&m.playerState()==='paused')m.play();"
    "if(action==='toggle'){m.playpause();running=true;}"
    "if(action==='shuffle'){"
    "    m.shuffleEnabled=!m.shuffleEnabled();"
    "    return JSON.stringify({shuffle:m.shuffleEnabled()});"
    "}"
    "if(action==='repeat'){"
    "    var mode=m.songRepeat();"
    "    m.songRepeat=mode==='off'?'all':mode==='all'?'one':'off';"
    "    return JSON.stringify({repeat:m.songRepeat()});"
    "}"
    "if(action==='next'||action==='previous'){"
    "var prevId=running?trackId(m):null;"
    "if(action==='next')m.nextTrack();else m.previousTrack();"
    "running=true;"
    "for(var i=0;i<15;i++){"
    "var curId=trackId(m);"
    "if(curId!==null&&curId!==prevId)break;"
    "var st=null;try{st=m.playerState();}catch(e){}"
    "if(curId===null&&st==='stopped')break;"
    "delay(0.1);"
    "}"
    "}"
    "if(!running)return action==='info'?JSON.stringify({music:{running:false},track:null}):"
    "snapshot('stopped',null,null,null);"
    "var track=null;"
    "try{"
    "var tp=m.currentTrack.properties();"
    "if(tp&&Object.keys(tp).length>0){"
    "if(action!=='info'){"
    "track={name:clean(tp.name,0),artist:clean(tp.artist,0),"
    "album:clean(tp.album,0),duration:clean(tp.duration,0)};"
    "}else{track=clean(tp,0);}"
    "}"
    "}catch(e){}"
    "if(action!=='info'){"
    "var state=m.playerState(),position=null;"
    "if(track)try{position=clean(m.playerPosition(),0);}catch(e){}"
    "return snapshot(state,position,track,tp&&(tp.persistentID||tp.id)||null);"
    "}"
    "var music={running:true};"
    "try{"
    "var ap=clean(m.properties(),0);"
    "if(ap&&typeof ap==='object'){"
    "var ks=Object.keys(ap);"
    "for(var i=0;i<ks.length;i++)music[ks[i]]=ap[ks[i]];"
    "}"
    "}catch(e){music.error=String(e);}"
    "return JSON.stringify({music:music,track:track});"
    "}";
#endif

static bool parse_port(const char *s, uint16_t *out) {
    if (!s || !*s || isspace((unsigned char)*s) || *s == '+' || *s == '-') {
        return false;
    }
    errno = 0;
    char *end = NULL;
    long val = strtol(s, &end, 10);
    if (errno != 0 || end == s || *end != '\0' || val < 1 || val > 65535) {
        return false;
    }
    *out = (uint16_t)val;
    return true;
}

static char *trim(char *s) {
    while (*s && isspace((unsigned char)*s)) s++;
    size_t len = strlen(s);
    while (len > 0 && isspace((unsigned char)s[len - 1])) {
        s[--len] = '\0';
    }
    return s;
}

static bool set_token(server_info_t *srv, const char *token) {
    if (!token) {
        srv->token[0] = '\0';
        return true;
    }
    size_t len = strlen(token);
    if (!len || len > MAX_TOKEN_BYTES) return false;
    size_t base = strspn(token, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~+/");
    if (!base || base + strspn(token + base, "=") != len) return false;
    memcpy(srv->token, token, len + 1);
    return true;
}

/* Fill only settings that weren't supplied on the command line or in the environment. */
static int read_config(const char *path, server_info_t *srv,
                       bool need_port, bool need_token, bool need_bind) {
    if (!path || !*path || (!need_port && !need_token && !need_bind)) return 0;
    FILE *f = fopen(path, "r");
    if (!f) {
        if (errno == ENOENT) return 0;
        perror(path);
        return -1;
    }

    char *line = NULL;
    size_t capacity = 0;
    int status = 0;
    while (need_port || need_token || need_bind) {
        ssize_t len = getline(&line, &capacity, f);
        if (len < 0) {
            if (!feof(f)) {
                perror(path);
                status = -1;
            }
            break;
        }
        if (memchr(line, '\0', (size_t)len)) {
            fprintf(stderr, "error: invalid config file %s\n", path);
            status = -1;
            break;
        }
        char *p = trim(line);
        if (!*p || *p == '#' || *p == ';' || *p == '[') continue;
        char *eq = p + strcspn(p, " \t=:");
        bool token_key = eq - p == 5 && strncasecmp(p, "token", 5) == 0;
        bool bind_key = eq - p == 4 && strncasecmp(p, "bind", 4) == 0;
        eq += strspn(eq, " \t");
        if (((need_token && token_key) || (need_bind && bind_key)) && *eq != '=') {
            fprintf(stderr, "error: expected %s = VALUE in %s\n", token_key ? "token" : "bind", path);
            status = -1;
            break;
        }
        if (*eq != '=') continue;
        *eq = '\0';
        char *key = trim(p);
        char *val = eq + 1;
        char *comment = strpbrk(val, "#;");
        // Never silently shorten a token containing an invalid character.
        if (comment && (!token_key || comment == val || isspace((unsigned char)comment[-1]))) {
            *comment = '\0';
        }
        val = trim(val);

        if (need_port && strcasecmp(key, "port") == 0) {
            if (!parse_port(val, &srv->port)) {
                fprintf(stderr, "error: invalid port in %s\n", path);
                status = -1;
                break;
            }
            need_port = false;
        } else if (need_token && token_key) {
            if (!set_token(srv, val)) {
                fprintf(stderr, "error: invalid token in %s\n", path);
                status = -1;
                break;
            }
            need_token = false;
        } else if (need_bind && bind_key) {
            if (inet_pton(AF_INET, val, &srv->bind_addr) != 1) {
                fprintf(stderr, "error: invalid IPv4 bind address in %s\n", path);
                status = -1;
                break;
            }
            need_bind = false;
        }
    }

    free(line);
    fclose(f);
    return status;
}

static void print_usage(const char *prog) {
    fprintf(stderr,
            "Usage: %s [-p PORT | --port PORT | --port=PORT | PORT] [-t TOKEN | --token TOKEN | --token=TOKEN]\n"
            "         [-b IP | --bind IP | --bind=IP]\n"
            "         [--help | --version]\n"
            "Bind precedence: CLI > PLAYER_BIND > config bind > 0.0.0.0\n"
            "Config file: ~" CONFIG_REL_PATH "\n"
            "Port precedence: CLI > PLAYER_PORT > config port > %d\n"
            "Token precedence: CLI > PLAYER_TOKEN > config token > authentication off\n"
            "When configured, every request requires Authorization: Bearer <token>.\n",
            prog, DEFAULT_PORT);
}

/* Returns 0 on success, 1 on help or version requested, -1 on error. */
static int resolve_settings(int argc, char **argv, const char *config_path, server_info_t *srv) {
    const char *port = NULL;
    const char *token = NULL;
    const char *address = NULL;

    for (int i = 1; i < argc; i++) {
        const char *arg = argv[i];
        if (strcmp(arg, "--version") == 0) {
            puts("player " PLAYER_VERSION);
            return 1;
        } else if (strcmp(arg, "-h") == 0 || strcmp(arg, "--help") == 0) {
            print_usage(argv[0]);
            return 1;
        } else if (strcmp(arg, "-p") == 0 || strcmp(arg, "--port") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "error: %s requires a port number\n", arg);
                return -1;
            }
            port = argv[++i];
        } else if (strncmp(arg, "--port=", 7) == 0) {
            port = arg + 7;
        } else if (strcmp(arg, "-t") == 0 || strcmp(arg, "--token") == 0) {
            if (i + 1 >= argc || argv[i + 1][0] == '-') {
                fprintf(stderr, "error: %s requires a token (use --token=VALUE for a leading dash)\n", arg);
                return -1;
            }
            token = argv[++i];
        } else if (strncmp(arg, "--token=", 8) == 0) {
            token = arg + 8;
        } else if (strcmp(arg, "-b") == 0 || strcmp(arg, "--bind") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "error: %s requires an IPv4 address\n", arg);
                return -1;
            }
            address = argv[++i];
        } else if (strncmp(arg, "--bind=", 7) == 0) {
            address = arg + 7;
        } else if (arg[0] != '-' && !port) {
            port = arg;
        } else {
            fprintf(stderr, "error: unexpected argument\n");
            print_usage(argv[0]);
            return -1;
        }
    }

    if (!port) {
        port = getenv("PLAYER_PORT");
        if (port && !*port) port = NULL;
    }
    if (!token) token = getenv("PLAYER_TOKEN");

    if (!address) address = getenv("PLAYER_BIND");

    srv->bind_addr.s_addr = htonl(INADDR_ANY);
    if (address && inet_pton(AF_INET, address, &srv->bind_addr) != 1) {
        fprintf(stderr, "error: invalid IPv4 bind address\n");
        return -1;
    }
    srv->port = DEFAULT_PORT;
    if (port && !parse_port(port, &srv->port)) {
        fprintf(stderr, "error: invalid port (expected 1-65535)\n");
        return -1;
    }
    if (!set_token(srv, token)) {
        fprintf(stderr, "error: invalid token (expected 1-%d bearer token characters)\n",
                MAX_TOKEN_BYTES);
        return -1;
    }
    return read_config(config_path, srv, !port, !token, !address);
}

typedef int (*query_fn_t)(const char *action, int amount, char **out_json);

static bool is_volume_action(const char *action) {
    return strncmp(action, "volume", 6) == 0 || strcmp(action, "mute") == 0;
}

#ifndef PLAYER_TEST
static int run_script(const char *action, int amount, char **output, size_t *length) {
    *output = NULL;
    bool artwork = strcmp(action, "artwork") == 0;
    size_t limit = artwork ? MAX_ART_BYTES : MAX_INFO_BYTES;
    int pipefd[2];
    if (pipe(pipefd) != 0) {
        return -1;
    }

    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions) != 0) {
        close(pipefd[0]);
        close(pipefd[1]);
        return -1;
    }
    posix_spawn_file_actions_addclose(&actions, pipefd[0]);
    posix_spawn_file_actions_adddup2(&actions, pipefd[1], STDOUT_FILENO);
    posix_spawn_file_actions_addclose(&actions, pipefd[1]);

    pid_t pid;
    bool volume = is_volume_action(action);
    char value[16];
    snprintf(value, sizeof(value), "%d", amount);
    char *argv[] = {"osascript", "-l", volume ? "AppleScript" : "JavaScript", "-e",
                    (char *)(volume ? VOLUME_SCRIPT : artwork ? ARTWORK_SCRIPT : MUSIC_JXA_SCRIPT), "--",
                    (char *)action, value, NULL};
    int spawn_rc = posix_spawn(&pid, "/usr/bin/osascript", &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    close(pipefd[1]);
    if (spawn_rc != 0) {
        close(pipefd[0]);
        return -1;
    }

    size_t cap = 4096;
    size_t len = 0;
    char *buf = malloc(cap);
    if (!buf) {
        close(pipefd[0]);
        waitpid(pid, NULL, 0);
        return -1;
    }

    for (;;) {
        if (len + 1 >= cap) {
            if (cap >= limit) break;
            size_t next_cap = cap * 2;
            if (next_cap > limit) next_cap = limit;
            char *tmp = realloc(buf, next_cap);
            if (!tmp) {
                free(buf);
                close(pipefd[0]);
                waitpid(pid, NULL, 0);
                return -1;
            }
            buf = tmp;
            cap = next_cap;
        }
        ssize_t r = read(pipefd[0], buf + len, cap - 1 - len);
        if (r < 0) {
            if (errno == EINTR) continue;
            free(buf);
            close(pipefd[0]);
            waitpid(pid, NULL, 0);
            return -1;
        }
        if (r == 0) break;
        len += (size_t)r;
    }
    close(pipefd[0]);
    buf[len] = '\0';

    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            free(buf);
            return -1;
        }
    }
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0 || len == limit - 1) {
        free(buf);
        return -1;
    }

    *output = buf;
    if (length) *length = len;
    return 0;
}

static int run_query(const char *action, int amount, char **out_json) {
    return run_script(action, amount, out_json, NULL);
}
#endif

static void write_all(int fd, const char *buf, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t w = write(fd, buf + sent, len - sent);
        if (w <= 0) {
            if (w < 0 && errno == EINTR) continue;
            break;
        }
        sent += (size_t)w;
    }
}

static void send_response(int fd, int code, const char *reason,
                          const char *content_type, const char *body, size_t body_len) {
    char hdr[256];
    int n = snprintf(hdr, sizeof(hdr),
                     "HTTP/1.1 %d %s\r\n"
                     "%s"
                     "Content-Type: %s\r\n"
                     "Content-Length: %zu\r\n"
                     "Cache-Control: no-store\r\n"
                     "X-Content-Type-Options: nosniff\r\n"
                     "X-Frame-Options: DENY\r\n"
                     "Connection: close\r\n"
                     "\r\n",
                     code, reason, code == 401 ? "WWW-Authenticate: Bearer\r\n" : "",
                     content_type, body_len);
    if (n <= 0 || (size_t)n >= sizeof(hdr)) return;
    write_all(fd, hdr, (size_t)n);
    if (body_len > 0) {
        write_all(fd, body, body_len);
    }
}

static void send_text(int fd, int code, const char *reason, const char *body) {
    send_response(fd, code, reason, "text/plain", body, strlen(body));
}

static void json_escape(const char *src, char *dst, size_t dst_size) {
    size_t j = 0;
    for (size_t i = 0; src[i] != '\0' && j + 2 < dst_size; i++) {
        unsigned char c = (unsigned char)src[i];
        if (c == '"' || c == '\\') {
            dst[j++] = '\\';
            dst[j++] = (char)c;
        } else if (c >= 0x20) {
            dst[j++] = (char)c;
        }
    }
    dst[j] = '\0';
}

static void log_request(const char *client_ip, const char *method, const char *path, int status) {
    char ts[32] = "1970-01-01T00:00:00Z";
    time_t now = time(NULL);
    struct tm gmt;
    if (gmtime_r(&now, &gmt) != NULL) {
        strftime(ts, sizeof(ts), "%Y-%m-%dT%H:%M:%SZ", &gmt);
    }
    fprintf(stdout, "%s %s %s %s %d\n", ts, client_ip ? client_ip : "-", method, path, status);
    fflush(stdout);
}

// The same list drives routing and /info discovery.
static const char *const actions[] = {
    "info", "now", "events", "artwork",
    "play", "pause", "resume", "toggle", "next", "previous", "seek",
    "shuffle", "repeat", "volume",
    "volume/up", "volume/down", "volume/set", "mute",
};

static const char *lookup_action(const char *path) {
    if (path[0] != '/') return NULL;
    for (size_t i = 0; i < sizeof(actions) / sizeof(actions[0]); i++) {
        if (strcmp(path + 1, actions[i]) == 0) return actions[i];
    }
    return NULL;
}

static int format_info_prefix(char *prefix, size_t size, const server_info_t *srv) {
    char escaped_host[512];
    json_escape(srv->hostname, escaped_host, sizeof(escaped_host));

    char started_at[32] = "1970-01-01T00:00:00Z";
    struct tm gmt;
    if (gmtime_r(&srv->start_time, &gmt) != NULL) {
        strftime(started_at, sizeof(started_at), "%Y-%m-%dT%H:%M:%SZ", &gmt);
    }

    time_t now = time(NULL);
    long long uptime = (now >= srv->start_time) ? (long long)(now - srv->start_time) : 0;

    int n = snprintf(prefix, size,
                     "{\"server\":{\"version\":\"" PLAYER_VERSION "\",\"port\":%u,\"bind\":\"%s\",\"pid\":%ld,\"hostname\":\"%s\","
                     "\"uptime_seconds\":%lld,\"started_at\":\"%s\",\"endpoints\":[",
                     srv->port, inet_ntoa(srv->bind_addr), (long)getpid(), escaped_host, uptime, started_at);
    if (n < 0 || (size_t)n >= size) return -1;
    for (size_t i = 0; i < sizeof(actions) / sizeof(actions[0]); i++) {
        int len = snprintf(prefix + n, size - n, "%s\"/%s\"", i ? "," : "", actions[i]);
        if (len < 0 || (size_t)len >= size - n) return -1;
        n += len;
    }
    if (size - n < sizeof("]},")) return -1;
    memcpy(prefix + n, "]},", sizeof("]},"));
    return n + 3;
}

static int handle_json_action(int fd, const server_info_t *srv,
                              query_fn_t query_fn, const char *action, int amount) {
    bool info = strcmp(action, "info") == 0;
    char prefix[1024] = "{";
    int plen = info ? format_info_prefix(prefix, sizeof(prefix), srv) : 1;
    if (plen <= 0 || (size_t)plen >= sizeof(prefix)) {
        send_text(fd, 500, "Internal Server Error", "internal error\n");
        return 500;
    }

    char *json = NULL;
    int code = 200;
    const char *reason = "OK";
    const char *tail = !info
        ? "\"error\":\"Music command failed\",\"track\":null}\n"
        : "\"music\":{\"running\":false,\"error\":\"failed to query Music app\"},\"track\":null}\n";
    if (is_volume_action(action)) tail = "\"error\":\"volume command failed\"}\n";
    char *trimmed = NULL;

    if (query_fn(action, amount, &json) == 0 && json != NULL) {
        trimmed = trim(json);
        size_t tlen = strlen(trimmed);
        if (tlen >= 2 && trimmed[0] == '{' && trimmed[tlen - 1] == '}') {
            tail = trimmed + 1;
        } else {
            code = 500;
            reason = "Internal Server Error";
        }
    } else {
        code = 500;
        reason = "Internal Server Error";
    }

    size_t tail_len = strlen(tail);
    bool need_nl = (tail_len == 0 || tail[tail_len - 1] != '\n');
    size_t total = (size_t)plen + tail_len + (need_nl ? 1 : 0);
    char *body = malloc(total + 1);
    if (!body) {
        free(json);
        send_text(fd, 500, "Internal Server Error", "out of memory\n");
        return 500;
    }

    memcpy(body, prefix, (size_t)plen);
    memcpy(body + plen, tail, tail_len);
    if (need_nl) {
        body[plen + tail_len] = '\n';
    }
    body[total] = '\0';

    send_response(fd, code, reason, "application/json", body, total);
    free(body);
    free(json);
    return code;
}

static bool parse_volume_amount(const char *query, bool absolute, int *out) {
    bool found = false;
    *out = DEFAULT_VOLUME_STEP;
    for (const char *p = query; p && *p; ) {
        size_t len = strcspn(p, "&");
        if (len == 6 && strncmp(p, "amount", 6) == 0) return false;
        if (len >= 7 && strncmp(p, "amount=", 7) == 0) {
            if (found || len == 7 || len > 10) return false;
            int n = 0;
            for (size_t i = 7; i < len; i++) {
                if (!isdigit((unsigned char)p[i])) return false;
                n = n * 10 + (p[i] - '0');
            }
            if (n > 100 || (!absolute && n == 0)) return false;
            *out = n;
            found = true;
        }
        p += len;
        if (*p) p++;
    }
    return found || !absolute;
}

static bool matches_bearer(const char *value, const char *token) {
    value += strspn(value, " \t");
    if (strncasecmp(value, "Bearer ", 7) != 0) return false;
    value += 7;
    value += strspn(value, " ");
    size_t len = strcspn(value, " \t");
    const char *tail = value + len;
    if (len != strlen(token) || tail[strspn(tail, " \t")] != '\0') return false;

    // Compare all bytes even when the first byte differs.
    volatile unsigned char diff = 0;
    for (size_t i = 0; i < len; i++) diff |= value[i] ^ token[i];
    return diff == 0;
}

static bool is_allowed_fetch_site(const char *value) {
    value += strspn(value, " \t");
    size_t len = strcspn(value, " \t");
    if (value[len + strspn(value + len, " \t")] != '\0') return false;
    return (len == 11 && strncasecmp(value, "same-origin", 11) == 0) ||
           (len == 4 && strncasecmp(value, "none", 4) == 0);
}

// Split complete lines in place. Only headers before the first blank line count.
static int read_request(int fd, char *buf, size_t capacity, const char *token) {
    size_t used = 0;
    size_t start = 0;
    bool authorized = false;
    bool public_root = false;
    bool cross_site = false;
    while (used < capacity) {
        ssize_t r = read(fd, buf + used, capacity - used);
        if (r < 0) {
            if (errno == EINTR) continue;
            return 0;
        }
        if (r == 0) return used ? 400 : 0;
        size_t end = used + (size_t)r;
        for (; used < end; used++) {
            if (buf[used] == '\0') return 400;
            if (buf[used] != '\n') continue;
            char *line = buf + start;
            buf[used] = '\0';
            if (used > start && buf[used - 1] == '\r') buf[used - 1] = '\0';
            if (strchr(line, '\r')) return 400;
            if (start == 0) {
                for (const unsigned char *p = (const unsigned char *)line; *p; p++) {
                    if (*p < 0x20 || *p >= 0x7f) return 400;
                }
                // Only the static browser shell is public. It contains no player data.
                public_root = strncmp(line, "GET / HTTP/", 11) == 0;
            } else if (!*line) {
                if (!public_root && cross_site) return 403;
                if (*token && !public_root && !authorized) return 401;
                return 200;
            } else if (*token && strncasecmp(line, "Authorization:", 14) == 0) {
                if (authorized || !matches_bearer(line + 14, token)) return 401;
                authorized = true;
            } else if (strncasecmp(line, "Sec-Fetch-Site:", 15) == 0) {
                if (!is_allowed_fetch_site(line + 15)) cross_site = true;
            } else if (*line == ' ' || *line == '\t') {
                return 400;
            }
            start = used + 1;
        }
    }
    return 400;
}

static const char *image_type(const unsigned char *data, size_t len) {
    if (len < 12) return NULL;
    if (!memcmp(data, "\xff\xd8\xff", 3)) return "image/jpeg";
    if (!memcmp(data, "\x89PNG\r\n\x1a\n", 8)) return "image/png";
    if (!memcmp(data, "GIF8", 4)) return "image/gif";
    if (!memcmp(data, "RIFF", 4) && !memcmp(data + 8, "WEBP", 4)) return "image/webp";
    return NULL;
}

// Music can keep returning the last cover on a radio station, even after
// currentTrack and its artwork's parent both point to a different album.
typedef struct {
    uint64_t image;
    uint64_t album;
    uint64_t seen_album;
    bool verified;
} cover_t;

static uint64_t fingerprint(const char *bytes, size_t n) {
    uint64_t hash = UINT64_C(14695981039346656037);
    for (size_t i = 0; i < n; i++) {
        hash ^= (unsigned char)bytes[i];
        hash *= UINT64_C(1099511628211);
    }
    return hash;
}

static bool accept_cover(cover_t *last, uint64_t image, uint64_t album, bool radio) {
    if (last->image == image && last->album) {
        last->seen_album = album;
        // A retry must not turn a rejected image into a valid one.
        if (last->verified) return last->album == album;
        if (radio) return false;
    }
    // On a radio stream, if an intervening album never got new bytes,
    // wait for the bytes to change during this album before trusting them.
    bool verified = !radio || last->album == 0 ||
        last->seen_album == album || last->seen_album == last->album;
    *last = (cover_t){image, album, album, verified};
    return verified;
}

static int send_artwork(int fd, const char *query) {
    static cover_t last;
    char *data = NULL;
    size_t length = 0;
#ifndef PLAYER_TEST
    run_script("artwork", 0, &data, &length);
#endif
    // Private script output is two metadata lines followed by the original bytes.
    const char *type = NULL;
    char *id_end = data ? memchr(data, '\n', length) : NULL;
    char *album_end = id_end ? memchr(id_end + 1, '\n', (data + length) - (id_end + 1)) : NULL;
    if (album_end && album_end > id_end + 2) {
        *id_end = '\0';
        const char *bytes = album_end + 1;
        size_t size = (data + length) - bytes;
        bool matches = !query || (strncmp(query, "id=", 3) == 0 && !strcmp(query + 3, data));
        if (matches) {
            uint64_t album = fingerprint(id_end + 2, album_end - (id_end + 2));
            type = image_type((const unsigned char *)bytes, size);
            if (type) {
                if (accept_cover(&last, fingerprint(bytes, size), album, id_end[1] == 'R'))
                    send_response(fd, 200, "OK", type, bytes, size);
                else type = NULL;
            } else {
                last.seen_album = album;
            }
        }
    }
    if (!type) send_text(fd, 404, "Not Found", "no artwork\n");
    free(data);
    return type ? 200 : 404;
}

// Share one Music query across all browsers. Never queue data for a slow client.
static int streams[MAX_STREAMS];
static size_t stream_count;
static int64_t next_update;

static int subscribe(int fd) {
    static const char headers[] = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
        "Cache-Control: no-cache, no-store\r\nX-Accel-Buffering: no\r\n"
        "Connection: close\r\n\r\n: connected\n\n";
    int stream = stream_count < MAX_STREAMS ? dup(fd) : -1;
    if (stream < 0 || fcntl(stream, F_SETFD, FD_CLOEXEC) < 0 ||
        fcntl(stream, F_SETFL, O_NONBLOCK) < 0) {
        if (stream >= 0) close(stream);
        send_text(fd, 503, "Service Unavailable", "stream unavailable\n");
        return 503;
    }
    if (write(stream, headers, sizeof(headers) - 1) != (ssize_t)sizeof(headers) - 1) {
        close(stream);
        return 503;
    }
    streams[stream_count++] = stream;
    next_update = 0;
    return 200;
}

static void publish_state(query_fn_t query_fn) {
    char *json = NULL;
    const char *data = "{\"error\":\"Music unavailable\"}";
    if (query_fn("events", 0, &json) == 0 && json) {
        char *line = trim(json);
        if (*line == '{' && !strpbrk(line, "\r\n")) data = line;
    }
    size_t size = strlen(data) + sizeof("data: \n\n");
    char *frame = malloc(size);
    if (frame) {
        int n = snprintf(frame, size, "data: %s\n\n", data);
        for (size_t i = stream_count; i > 0; i--) {
            int fd = streams[i - 1];
            if (write(fd, frame, (size_t)n) != n) {
                close(fd);
                streams[i - 1] = streams[--stream_count];
            }
        }
        free(frame);
    }
    free(json);
}

static bool parse_position(const char *query, int *seconds) {
    if (!query || strncmp(query, "position=", 9) != 0) return false;
    const char *value = query + 9;
    size_t len = strlen(value);
    if (!len || len > 8 || strspn(value, "0123456789") != len) return false;
    *seconds = (int)strtol(value, NULL, 10);
    return true;
}

static void handle_client(int fd, const char *client_ip, const server_info_t *srv,
                          query_fn_t query_fn) {
    struct timeval tv = {.tv_sec = 5, .tv_usec = 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    char buf[8192];
    int status = read_request(fd, buf, sizeof(buf), srv->token);
    if (status == 0) return;
    if (status == 401) {
        send_text(fd, 401, "Unauthorized", "unauthorized\n");
        log_request(client_ip, "-", "-", 401);
        return;
    }
    if (status == 403) {
        send_text(fd, 403, "Forbidden", "forbidden\n");
        log_request(client_ip, "-", "-", 403);
        return;
    }

    char method[16] = {0};
    char path[256] = {0};
    char version[16] = {0};
    if (status != 200 || sscanf(buf, "%15s %255s %15s", method, path, version) != 3 ||
        strncmp(version, "HTTP/1.", 7) != 0) {
        send_text(fd, 400, "Bad Request", "bad request\n");
        log_request(client_ip, "-", "-", 400);
        return;
    }

    if (strcmp(method, "GET") != 0 && strcmp(method, "POST") != 0) {
        send_text(fd, 405, "Method Not Allowed", "method not allowed\n");
        log_request(client_ip, method, path, 405);
        return;
    }

    char *q = strchr(path, '?');
    const char *query = NULL;
    if (q) {
        *q = '\0';
        query = q + 1;
    }

    if (strcmp(path, "/") == 0 && strcmp(method, "GET") == 0) {
        send_response(fd, 200, "OK", "text/html; charset=utf-8",
                      (const char *)index_html, index_html_len);
        log_request(client_ip, method, path, 200);
        return;
    }
    const char *action = lookup_action(path);
    if (!action) {
        send_text(fd, 404, "Not Found", "not found\n");
        log_request(client_ip, method, path, 404);
        return;
    }

    int amount = 0;
    if (strncmp(action, "volume/", 7) == 0 &&
        !parse_volume_amount(query, strcmp(action, "volume/set") == 0, &amount)) {
        send_text(fd, 400, "Bad Request", "invalid volume amount\n");
        log_request(client_ip, method, path, 400);
        return;
    }

    if (strcmp(action, "seek") == 0 && !parse_position(query, &amount)) {
        send_text(fd, 400, "Bad Request", "invalid position\n");
        log_request(client_ip, method, path, 400);
        return;
    }
    if (strcmp(action, "events") == 0) {
        status = subscribe(fd);
    } else if (strcmp(action, "artwork") == 0) {
        status = send_artwork(fd, query);
    } else {
        status = handle_json_action(fd, srv, query_fn, action, amount);
        if (strcmp(action, "info") && strcmp(action, "now") && strcmp(action, "volume"))
            next_update = 0;
    }
    log_request(client_ip, method, path, status);
}

#ifndef PLAYER_TEST
static int64_t millis(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

int main(int argc, char **argv) {
    char config_path[1024] = {0};
    const char *home = getenv("HOME");
    if (home && *home) {
        int n = snprintf(config_path, sizeof(config_path), "%s%s", home, CONFIG_REL_PATH);
        if (n < 0 || (size_t)n >= sizeof(config_path)) {
            fprintf(stderr, "error: config file path too long\n");
            return 1;
        }
    }

    server_info_t srv_info = {0};
    int rc = resolve_settings(argc, argv, config_path, &srv_info);
    if (rc != 0) {
        return rc > 0 ? 0 : 1;
    }

    // Keep the shared secret out of the environment inherited by osascript.
    unsetenv("PLAYER_TOKEN");

    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa = {0};
    sa.sa_handler = handle_signal;
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);

    int srv_fd = socket(AF_INET, SOCK_STREAM, 0);
    if (srv_fd < 0) {
        perror("socket");
        return 1;
    }

    int opt = 1;
    setsockopt(srv_fd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));

    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_addr = srv_info.bind_addr;
    addr.sin_port = htons(srv_info.port);

    if (bind(srv_fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        perror("bind");
        close(srv_fd);
        return 1;
    }
    if (listen(srv_fd, 16) < 0) {
        perror("listen");
        close(srv_fd);
        return 1;
    }

    srv_info.start_time = time(NULL);
    if (gethostname(srv_info.hostname, sizeof(srv_info.hostname) - 1) != 0) {
        snprintf(srv_info.hostname, sizeof(srv_info.hostname), "unknown");
    }

    fprintf(stdout, "Listening on %s:%u auth=%s\n",
            inet_ntoa(srv_info.bind_addr), srv_info.port, *srv_info.token ? "bearer" : "off");
    fflush(stdout);

    fcntl(srv_fd, F_SETFD, FD_CLOEXEC);
    // Browsers may open speculative connections. Wait for their first byte
    // alongside the listener so an idle connection never stalls the stream.
    struct pollfd pending[MAX_PENDING + 1] = {{.fd = srv_fd, .events = POLLIN}};
    int64_t expires[MAX_PENDING + 1];
    size_t count = 1;
    while (!g_stop) {
        int64_t now = millis();
        if (stream_count && now >= next_update) {
            publish_state(run_query);
            now = millis();
            next_update = now + 2000;
        }
        int timeout = stream_count ? (int)(next_update - now) : -1;
        for (size_t i = 1; i < count; i++) {
            int left = expires[i] > now ? (int)(expires[i] - now) : 0;
            if (timeout < 0 || left < timeout) timeout = left;
        }
        if (poll(pending, count, timeout) < 0) {
            if (errno == EINTR) continue;
            perror("poll");
            break;
        }
        now = millis();
        for (size_t i = count - 1; i > 0; i--) {
            if (!pending[i].revents && now < expires[i]) continue;
            int fd = pending[i].fd;
            if (pending[i].revents & POLLIN) {
                struct sockaddr_in peer;
                socklen_t len = sizeof(peer);
                char ip[INET_ADDRSTRLEN] = "-";
                if (!getpeername(fd, (struct sockaddr *)&peer, &len))
                    inet_ntop(AF_INET, &peer.sin_addr, ip, sizeof(ip));
                handle_client(fd, ip, &srv_info, run_query);
            }
            close(fd);
            pending[i] = pending[--count];
            expires[i] = expires[count];
        }
        if (!(pending[0].revents & POLLIN)) continue;
        int client = accept(srv_fd, NULL, NULL);
        if (client < 0) {
            if (errno == EINTR) continue;
            perror("accept");
            break;
        }
        if (count == sizeof(pending) / sizeof(*pending)) {
            close(client);
            continue;
        }
        fcntl(client, F_SETFD, FD_CLOEXEC);
        pending[count] = (struct pollfd){.fd = client, .events = POLLIN};
        expires[count++] = millis() + 5000;
    }

    while (stream_count) close(streams[--stream_count]);
    while (count) close(pending[--count].fd);
    return 0;
}
#else
#include <assert.h>

static char g_last_action[32];
static int g_last_amount;
static const char *g_fake_info = NULL;
static int g_info_rc = 0;

static int fake_query(const char *action, int amount, char **out_json) {
    g_last_amount = amount;
    snprintf(g_last_action, sizeof(g_last_action), "%s", action);
    if (g_info_rc != 0 || !g_fake_info) {
        *out_json = NULL;
        return -1;
    }
    *out_json = strdup(g_fake_info);
    return *out_json ? 0 : -1;
}

static void send_http_with_token(const char *req, char *resp, size_t resp_size, const char *token) {
    server_info_t srv = {.port = 8888, .start_time = 1700000000, .hostname = "test-mac"};
    assert(set_token(&srv, token));
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    // Both ends run synchronously here. Buffer the full page until read().
    if (resp_size > 8192) {
        int capacity = (int)resp_size * 2;
        assert(setsockopt(sv[1], SOL_SOCKET, SO_SNDBUF, &capacity, sizeof(capacity)) == 0);
        assert(setsockopt(sv[0], SOL_SOCKET, SO_RCVBUF, &capacity, sizeof(capacity)) == 0);
    }
    assert(write(sv[0], req, strlen(req)) == (ssize_t)strlen(req));
    assert(shutdown(sv[0], SHUT_WR) == 0);
    handle_client(sv[1], "127.0.0.1", &srv, fake_query);
    close(sv[1]);
    size_t used = 0;
    while (used < resp_size - 1) {
        ssize_t n = read(sv[0], resp + used, resp_size - 1 - used);
        assert(n >= 0);
        if (!n) break;
        used += (size_t)n;
    }
    resp[used] = '\0';
    close(sv[0]);
}

static void send_http(const char *req, char *resp, size_t resp_size) {
    send_http_with_token(req, resp, resp_size, NULL);
}

static void test_settings(void) {
    server_info_t srv = {0};
    char tmp[] = "/tmp/player_test_config.XXXXXX";
    int fd = mkstemp(tmp);
    assert(fd >= 0);
    FILE *f = fdopen(fd, "w");
    assert(f != NULL);
    fprintf(f, "# comment\n[server]\n  port = 9123 ; inline\n  Token = File-Key== # inline\nbind = 127.0.0.1\n");
    fclose(f);

    unsetenv("PLAYER_BIND");
    unsetenv("PLAYER_PORT");
    unsetenv("PLAYER_TOKEN");
    char *none[] = {"player"};
    assert(resolve_settings(1, none, NULL, &srv) == 0);
    assert(srv.port == DEFAULT_PORT && !*srv.token);
    assert(srv.bind_addr.s_addr == htonl(INADDR_ANY));
    assert(resolve_settings(1, none, tmp, &srv) == 0);
    assert(srv.port == 9123 && strcmp(srv.token, "File-Key==") == 0);

    assert(strcmp(inet_ntoa(srv.bind_addr), "127.0.0.1") == 0);
    setenv("PLAYER_BIND", "192.0.2.7", 1);
    assert(resolve_settings(1, none, tmp, &srv) == 0);
    assert(strcmp(inet_ntoa(srv.bind_addr), "192.0.2.7") == 0);
    char *local[] = {"player", "--bind=127.0.0.1"};
    assert(resolve_settings(2, local, tmp, &srv) == 0);
    assert(strcmp(inet_ntoa(srv.bind_addr), "127.0.0.1") == 0);
    char *bad_bind[] = {"player", "-b", "300.0.0.1"};
    assert(resolve_settings(3, bad_bind, tmp, &srv) == -1);
    unsetenv("PLAYER_BIND");

    char *pos[] = {"player", "9500"};
    assert(resolve_settings(2, pos, tmp, &srv) == 0);
    assert(srv.port == 9500 && strcmp(srv.token, "File-Key==") == 0);

    setenv("PLAYER_TOKEN", "EnvKey", 1);
    assert(resolve_settings(1, none, tmp, &srv) == 0);
    assert(srv.port == 9123 && strcmp(srv.token, "EnvKey") == 0);
    setenv("PLAYER_PORT", "9200", 1);
    assert(resolve_settings(1, none, tmp, &srv) == 0);
    assert(srv.port == 9200 && strcmp(srv.token, "EnvKey") == 0);

    char *short_opts[] = {"player", "-t", "ShortKey", "-p", "9300"};
    assert(resolve_settings(5, short_opts, tmp, &srv) == 0);
    assert(srv.port == 9300 && strcmp(srv.token, "ShortKey") == 0);
    char *long_opts[] = {"player", "--token", "LongKey"};
    assert(resolve_settings(3, long_opts, tmp, &srv) == 0);
    assert(srv.port == 9200 && strcmp(srv.token, "LongKey") == 0);
    char *equals[] = {"player", "--port=9400", "--token=-CliKey=="};
    assert(resolve_settings(3, equals, tmp, &srv) == 0);
    assert(srv.port == 9400 && strcmp(srv.token, "-CliKey==") == 0);

    char *missing[] = {"player", "-t"};
    char *empty[] = {"player", "--token="};
    assert(resolve_settings(2, missing, tmp, &srv) == -1);
    assert(resolve_settings(2, empty, tmp, &srv) == -1);
    setenv("PLAYER_TOKEN", "", 1);
    assert(resolve_settings(1, none, tmp, &srv) == -1);
    assert(resolve_settings(3, long_opts, tmp, &srv) == 0);
    unsetenv("PLAYER_TOKEN");
    unsetenv("PLAYER_PORT");

    f = fopen(tmp, "w");
    assert(f);
    fprintf(f, "token = %0*d\nport = 9000\n", MAX_TOKEN_BYTES, 1);
    fclose(f);
    assert(resolve_settings(1, none, tmp, &srv) == 0);
    assert(strlen(srv.token) == MAX_TOKEN_BYTES && srv.port == 9000);

    char oversized[MAX_TOKEN_BYTES + 4];
    snprintf(oversized, sizeof(oversized), "= %0*d", MAX_TOKEN_BYTES + 1, 1);
    const char *invalid[] = {"", "=", ": bad", "= two words", "= abc#def", oversized};
    for (size_t i = 0; i < sizeof(invalid) / sizeof(invalid[0]); i++) {
        f = fopen(tmp, "w");
        assert(f);
        fprintf(f, "token %s\nport = 9000\n", invalid[i]);
        fclose(f);
        assert(resolve_settings(1, none, tmp, &srv) == -1);
        assert(resolve_settings(3, long_opts, tmp, &srv) == 0);
        assert(srv.port == 9000 && strcmp(srv.token, "LongKey") == 0);
    }
    remove(tmp);
    assert(resolve_settings(1, none, tmp, &srv) == 0);
    assert(srv.port == DEFAULT_PORT && !*srv.token);
}

static void check_action(const char *action, const char *json) {
    char req[128], resp[2048];
    snprintf(req, sizeof(req), "POST /%s HTTP/1.1\r\n\r\n", action);
    g_fake_info = json;
    g_last_action[0] = '\0';
    send_http_with_token(req, resp, sizeof(resp), "Secret");
    assert(strstr(resp, "401 Unauthorized") && !*g_last_action);
    send_http(req, resp, sizeof(resp));
    assert(strstr(resp, "200 OK") && strstr(resp, "Content-Type: application/json"));
    assert(strcmp(g_last_action, action) == 0);
    const char *body = strstr(resp, "\r\n\r\n");
    assert(body && strcmp(body + 4, json) == 0);
}

static void test_browser(void) {
    cover_t last = {0};
    assert(accept_cover(&last, 100, 1, false));
    assert(accept_cover(&last, 100, 1, true));   // Another track on the same album
    assert(!accept_cover(&last, 100, 2, true));  // Previous album's bytes
    assert(!accept_cover(&last, 100, 2, true));  // Still stale on retry
    assert(accept_cover(&last, 200, 2, true));   // Late artwork
    assert(accept_cover(&last, 200, 2, true));
    last = (cover_t){0};
    assert(accept_cover(&last, 100, 1, true));   // Initial radio image accepted on startup
    assert(accept_cover(&last, 100, 1, true));
    // Unverified intervening album: next song must not accept its late cover.
    assert(!accept_cover(&last, 100, 2, true));  // Album 2 never got new bytes
    assert(!accept_cover(&last, 200, 3, true));  // Could be album 2's late cover
    assert(!accept_cover(&last, 200, 3, true));  // Still unverified on retry
    assert(accept_cover(&last, 300, 3, true));   // Bytes changed during album 3
    // Missing bytes on album 4 also breaks the anchor for album 5.
    last.seen_album = 4;
    assert(!accept_cover(&last, 400, 5, true));
    assert(accept_cover(&last, 500, 5, true));
    // Unverified album 7 still anchors album 8 once bytes change.
    last.seen_album = 6;
    assert(!accept_cover(&last, 600, 7, true));  // Gap from 5->6->7: unverified
    assert(!accept_cover(&last, 600, 8, true));  // Same bytes on album 8: stale
    assert(accept_cover(&last, 700, 8, true));   // New bytes on album 8: accepted

    char resp[4096];
    char page[sizeof(index_html) + 512];
    send_http_with_token("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n", page, sizeof(page), "Secret");
    assert(strstr(page, "200 OK") && strstr(page, "text/html") && strstr(page, "<!doctype html>"));
    assert(!strstr(page, "Secret") && strstr(page, "</html>"));
    send_http_with_token("POST /seek?position=5 HTTP/1.1\r\n\r\n", resp, sizeof(resp), "Secret");
    assert(strstr(resp, "401 Unauthorized"));
    send_http_with_token("GET /events HTTP/1.1\r\n\r\n", resp, sizeof(resp), "Secret");
    assert(strstr(resp, "401 Unauthorized") && !stream_count);
    send_http_with_token("GET /artwork HTTP/1.1\r\n\r\n", resp, sizeof(resp), "Secret");
    assert(strstr(resp, "401 Unauthorized"));
    send_http("GET /artwork HTTP/1.1\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "404 Not Found"));
    assert(!strcmp(image_type((const unsigned char *)"\x89PNG\r\n\x1a\nxxxx", 12), "image/png"));
    assert(!image_type((const unsigned char *)"<html></html>", 13));

    server_info_t srv = {.token = "Secret"};
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    const char req[] = "GET /events HTTP/1.1\r\nAuthorization: Bearer Secret\r\n\r\n";
    assert(write(sv[0], req, sizeof(req) - 1) == (ssize_t)sizeof(req) - 1);
    handle_client(sv[1], "127.0.0.1", &srv, fake_query);
    close(sv[1]);
    assert(stream_count == 1);
    ssize_t n = read(sv[0], resp, sizeof(resp) - 1);
    assert(n > 0);
    resp[n] = '\0';
    assert(strstr(resp, "text/event-stream"));
    g_fake_info = "{\"state\":\"playing\"}\n";
    publish_state(fake_query);
    assert(!strcmp(g_last_action, "events"));
    n = read(sv[0], resp, sizeof(resp) - 1);
    assert(n > 0);
    resp[n] = '\0';
    assert(!strcmp(resp, "data: {\"state\":\"playing\"}\n\n"));
    send_http("POST /seek?position=42 HTTP/1.1\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "200 OK") && !strcmp(g_last_action, "seek") && g_last_amount == 42);
    send_http("POST /seek?position=-1 HTTP/1.1\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "400 Bad Request"));
    send_http("POST /seek HTTP/1.1\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "400 Bad Request"));
    close(sv[0]);
    close(streams[--stream_count]);
}

static void test_auth(void) {
    server_info_t srv = {0};
    assert(!set_token(&srv, ""));
    assert(!set_token(&srv, "two words"));
    assert(!set_token(&srv, "token\n"));
    assert(!set_token(&srv, "a=b"));
    assert(set_token(&srv, "a-Z._~+/9=="));

    char resp[2048];
    const char *denied[] = {
        "GET /play HTTP/1.1\r\n\r\n",
        "POST /next HTTP/1.1\r\nAuthorization: Bearer secret\r\n\r\n",
        "GET /info HTTP/1.1\r\nAuthorization: Basic Secret\r\n\r\n",
        "POST /volume/up?token=Secret HTTP/1.1\r\n\r\n",
        "GET /volume/down HTTP/1.1\r\nAuthorization: Bearer Secret2\r\n\r\n",
        "GET /play HTTP/1.1\r\nX-Authorization: Bearer Secret\r\n\r\n",
        "GET /play HTTP/1.1\r\nAuthorization: Bearer Secret\r\nAuthorization: Bearer Secret\r\n\r\n",
        "POST /play HTTP/1.1\r\n\r\nAuthorization: Bearer Secret\r\n",
    };
    g_last_action[0] = '\0';
    for (size_t i = 0; i < sizeof(denied) / sizeof(denied[0]); i++) {
        send_http_with_token(denied[i], resp, sizeof(resp), "Secret");
        assert(strstr(resp, "401 Unauthorized") && strstr(resp, "WWW-Authenticate: Bearer\r\n"));
        assert(!strstr(resp, "Secret"));
        assert(!*g_last_action);
    }

    send_http_with_token("GET /play HTTP/1.1\r\nAuthorization: Bearer Secret\r\n",
                         resp, sizeof(resp), "Secret");
    assert(strstr(resp, "400 Bad Request") && !*g_last_action);

    g_fake_info = "{\"state\":\"playing\",\"position\":0,\"track\":null}\n";
    send_http_with_token("POST /play HTTP/1.1\r\nHost: localhost\r\nauthorization:\tbearer Secret \r\n\r\n",
                         resp, sizeof(resp), "Secret");
    assert(strstr(resp, "200 OK") && strcmp(g_last_action, "play") == 0);

    g_fake_info = "{\"music\":{\"running\":false},\"track\":null}";
    send_http_with_token("GET /info HTTP/1.1\r\nAuthorization: Bearer Secret\r\n\r\n",
                         resp, sizeof(resp), "Secret");
    assert(strstr(resp, "200 OK") && strcmp(g_last_action, "info") == 0);
    assert(!strstr(resp, "Secret"));

    /* Cross-site browser requests (CSRF) and control chars in request line */
    g_last_action[0] = '\0';
    send_http("POST /play HTTP/1.1\r\nSec-Fetch-Site: cross-site\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "403 Forbidden") && !*g_last_action);
    send_http("GET /volume/set?amount=100 HTTP/1.1\r\nSec-Fetch-Site: same-site\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "403 Forbidden") && !*g_last_action);
    send_http("GET /\x1b[31mplay HTTP/1.1\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "400 Bad Request") && !*g_last_action);
    char long_req[320];
    snprintf(long_req, sizeof(long_req), "GET /%0*d HTTP/1.1\r\n\r\n", 260, 0);
    send_http(long_req, resp, sizeof(resp));
    assert(strstr(resp, "400 Bad Request") && !*g_last_action);
    g_fake_info = "{\"state\":\"playing\",\"position\":0,\"track\":null}\n";
    send_http("POST /play HTTP/1.1\r\nSec-Fetch-Site: same-origin\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "200 OK") && strcmp(g_last_action, "play") == 0);
    send_http("GET /now HTTP/1.1\r\nSec-Fetch-Site: none\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "200 OK") && strcmp(g_last_action, "now") == 0);
    char page[sizeof(index_html) + 512];
    send_http("GET / HTTP/1.1\r\nSec-Fetch-Site: cross-site\r\n\r\n", page, sizeof(page));
    assert(strstr(page, "200 OK") && strstr(page, "<!doctype html>"));
}

int main(void) {
    uint16_t p = 0;

    /* Port validation */
    assert(parse_port("8080", &p) && p == 8080);
    assert(parse_port("1", &p) && p == 1);
    assert(parse_port("65535", &p) && p == 65535);
    assert(!parse_port("0", &p));
    assert(!parse_port("65536", &p));
    assert(!parse_port("-1", &p));
    assert(!parse_port("80a", &p));
    assert(!parse_port("", &p));

    test_settings();
    test_browser();
    test_auth();
    check_action("now", "{\"state\":\"paused\",\"position\":12.5,\"track\":{\"name\":\"Song\"}}\n");
    check_action("now", "{\"state\":\"stopped\",\"position\":null,\"track\":null}\n");

    check_action("previous", "{\"state\":\"playing\",\"position\":0,\"track\":{\"name\":\"Earlier\"}}\n");

    check_action("pause", "{\"state\":\"paused\",\"position\":19,\"track\":{\"name\":\"Song\"}}\n");

    check_action("resume", "{\"state\":\"playing\",\"position\":19,\"track\":{\"name\":\"Song\"}}\n");

    check_action("toggle", "{\"state\":\"paused\",\"position\":12,\"track\":{\"name\":\"Song\"}}\n");

    check_action("shuffle", "{\"shuffle\":true}\n");

    check_action("repeat", "{\"repeat\":\"one\"}\n");

    check_action("volume", "{\"volume\":42,\"muted\":false}\n");

    check_action("mute", "{\"volume\":42,\"muted\":true}\n");

    /* HTTP routing */
    char resp[2048];
    check_action("play", "{\"state\":\"playing\",\"position\":5,\"track\":{\"name\":\"Song\"}}\n");

    g_info_rc = 0;
    g_fake_info = "{\"state\":\"playing\",\"position\":0,\"track\":{\"name\":\"Next Song\",\"artist\":\"Next Band\","
                  "\"album\":\"Next Album\",\"duration\":212.5}}\n";
    send_http("POST /next?foo=1 HTTP/1.1\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "200 OK") != NULL);
    assert(strstr(resp, "Content-Type: application/json") != NULL);
    assert(strcmp(g_last_action, "next") == 0);
    const char *body = strstr(resp, "\r\n\r\n");
    assert(body && strcmp(body + 4, g_fake_info) == 0);

    g_fake_info = "{\"state\":\"stopped\",\"position\":null,\"track\":null}\n";
    send_http("GET /next HTTP/1.1\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "200 OK") && strstr(resp, g_fake_info));

    g_info_rc = -1;
    send_http("POST /next HTTP/1.1\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "500 Internal Server Error") && strstr(resp, "\"track\":null"));
    assert(strstr(resp, "\"error\"") && !strstr(resp, "\"server\"") && !strstr(resp, "\"music\""));

    send_http("GET /nope HTTP/1.1\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "404 Not Found") != NULL);

    send_http("DELETE /play HTTP/1.1\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "405 Method Not Allowed") != NULL);

    g_info_rc = -1;
    send_http("GET /play HTTP/1.1\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "500 Internal Server Error") != NULL);

    /* /info: Music running with track */
    g_info_rc = 0;
    g_fake_info = "{\"music\":{\"running\":true,\"playerState\":\"playing\"},"
                  "\"track\":{\"name\":\"Song\",\"artist\":\"Band\",\"album\":\"Album\",\"duration\":212.5}}\n";
    send_http("GET /info HTTP/1.1\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "200 OK") != NULL);
    assert(strstr(resp, "Content-Type: application/json") != NULL);
    assert(strstr(resp, "\"hostname\":\"test-mac\"") != NULL);
    assert(strstr(resp, "\"version\":\"" PLAYER_VERSION "\""));
    assert(strstr(resp, "\"playerState\":\"playing\"") != NULL);
    assert(strstr(resp, "\"track\":{\"name\":\"Song\",\"artist\":\"Band\",\"album\":\"Album\",\"duration\":212.5}"));

    /* /info: Music not running */
    g_fake_info = "{\"music\":{\"running\":false},\"track\":null}";
    send_http("GET /info HTTP/1.1\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "200 OK") != NULL);
    assert(strstr(resp, "\"running\":false") != NULL);
    assert(strstr(resp, "\"track\":null") != NULL);

    /* /info: osascript failure still returns JSON */
    g_info_rc = -1;
    send_http("GET /info HTTP/1.1\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "500 Internal Server Error") != NULL);
    assert(strstr(resp, "Content-Type: application/json") != NULL);
    assert(strstr(resp, "\"error\":\"failed to query Music app\"") != NULL);
    for (size_t i = 0; i < sizeof(actions) / sizeof(actions[0]); i++) {
        char quoted[64];
        snprintf(quoted, sizeof(quoted), "\"/%s\"", actions[i]);
        assert(strstr(resp, quoted));
    }
    assert(strstr(resp, "\"/volume/down\"") != NULL);

    /* Volume step parsing */
    int step = 0;
    assert(parse_volume_amount(NULL, false, &step) && step == DEFAULT_VOLUME_STEP);
    assert(parse_volume_amount("", false, &step) && step == DEFAULT_VOLUME_STEP);
    assert(parse_volume_amount("foo=1", false, &step) && step == DEFAULT_VOLUME_STEP);
    assert(parse_volume_amount("amount=1", false, &step) && step == 1);
    assert(parse_volume_amount("amount=100", false, &step) && step == 100);
    assert(parse_volume_amount("foo=1&amount=25&bar=2", false, &step) && step == 25);
    assert(!parse_volume_amount("amount=", false, &step));
    assert(!parse_volume_amount("amount=0", false, &step));
    assert(!parse_volume_amount("amount=101", false, &step));
    assert(!parse_volume_amount("amount=-5", false, &step));
    assert(!parse_volume_amount("amount=abc", false, &step));

    /* Absolute volume requires exactly one amount, including zero. */
    const char *bad_amounts[] = {"", "?amount", "?amount=", "?amount=101",
                                 "?amount=-1", "?amount=1.2", "?amount=0&amount=50"};
    g_last_action[0] = '\0';
    for (size_t i = 0; i < sizeof(bad_amounts) / sizeof(bad_amounts[0]); i++) {
        char req[128];
        snprintf(req, sizeof(req), "POST /volume/set%s HTTP/1.1\r\n\r\n", bad_amounts[i]);
        send_http(req, resp, sizeof(resp));
        assert(strstr(resp, "400 Bad Request") && !*g_last_action);
    }
    g_info_rc = 0;
    for (int i = 0; i <= 100; i += 50) {
        char req[128], json[80];
        snprintf(req, sizeof(req), "POST /volume/set?amount=%d HTTP/1.1\r\n\r\n", i);
        snprintf(json, sizeof(json), "{\"volume\":%d,\"muted\":false}\n", i);
        g_fake_info = json;
        send_http(req, resp, sizeof(resp));
        assert(strstr(resp, "200 OK") && strstr(resp, json));
        assert(strcmp(g_last_action, "volume/set") == 0 && g_last_amount == i);
    }

    /* /volume/up and /volume/down */
    g_info_rc = 0;
    g_fake_info = "{\"volume\":75,\"muted\":false}\n";
    send_http("GET /volume/up HTTP/1.1\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "200 OK") != NULL);
    assert(strstr(resp, g_fake_info));
    assert(strcmp(g_last_action, "volume/up") == 0 && g_last_amount == DEFAULT_VOLUME_STEP);

    send_http("POST /volume/down HTTP/1.1\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "200 OK") != NULL);
    assert(strstr(resp, g_fake_info));
    assert(strcmp(g_last_action, "volume/down") == 0 && g_last_amount == DEFAULT_VOLUME_STEP);

    send_http("GET /volume/up?amount=25 HTTP/1.1\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "200 OK") != NULL);
    assert(g_last_amount == 25 && strstr(resp, g_fake_info));

    send_http("POST /volume/down?foo=1&amount=5 HTTP/1.1\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "200 OK") != NULL);
    assert(g_last_amount == 5 && strstr(resp, g_fake_info));

    send_http("GET /volume/up?amount=0 HTTP/1.1\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "400 Bad Request") != NULL);

    send_http("GET /volume/down?amount=101 HTTP/1.1\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "400 Bad Request") != NULL);

    g_info_rc = -1;
    send_http("GET /volume/up HTTP/1.1\r\n\r\n", resp, sizeof(resp));
    assert(strstr(resp, "500 Internal Server Error") != NULL);

    puts("All tests passed.");
    return 0;
}
#endif
