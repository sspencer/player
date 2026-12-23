#define _GNU_SOURCE
#include "config.h"
#include <ctype.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static char *join_path(const char *dir, const char *name) {
    char *path;
    return asprintf(&path, "%s/%s", dir, name) < 0 ? NULL : path;
}

static char *trim(char *s) {
    while (isspace((unsigned char)*s)) s++;
    char *end = s + strlen(s);
    while (end > s && isspace((unsigned char)end[-1])) *--end = 0;
    return s;
}

static int parse(FILE *file, JukeboxConfig *config) {
    char *line = NULL;
    size_t capacity = 0;
    int error = 0;
    ssize_t count;
    while ((count = getline(&line, &capacity, file)) >= 0) {
        if (memchr(line, 0, count)) { error = EINVAL; break; }
        char *value = trim(line);
        if (!*value) continue;
        if (!config->legacy) {
            if (*value == '#' || *value == ';') continue;
            char *equals = strchr(value, '=');
            if (!equals || equals == value) { error = EINVAL; break; }
            *equals = 0;
            if (strcmp(trim(value), "url")) continue;
            value = trim(equals + 1);
        }
        if (config->url || !*value) { error = EINVAL; break; }
        config->url = strdup(value);
        if (!config->url) { error = ENOMEM; break; }
    }
    if (!error && !feof(file)) error = errno ? errno : EIO;
    free(line);
    if (!error && config->legacy && !config->url) return EINVAL;
    return error;
}

int read_config(const char *root, JukeboxConfig *config) {
    const char *paths[] = {"jukebox/config.ini", "player/client.ini",
                           "player/client.cfg", "player/client-url", NULL};
    for (int i = 0; paths[i]; i++) {
        char *path = join_path(root, paths[i]);
        if (!path) return ENOMEM;
        FILE *file = fopen(path, "r");
        if (!file) {
            int error = errno;
            free(path);
            if (error != ENOENT) return error;
            continue;
        }
        if (i) config->legacy = path;
        else free(path);
        int error = parse(file, config);
        fclose(file);
        return error;
    }
    return 0;
}

int migrate_config(const char *root, const JukeboxConfig *config) {
    char *dir = join_path(root, "jukebox");
    if (!dir) return ENOMEM;
    char *path = join_path(dir, "config.ini");
    char *temp = join_path(dir, ".config.XXXXXX");
    int error = 0;
    if (!path || !temp) error = ENOMEM;
    else if (mkdir(dir, 0700) && errno != EEXIST) error = errno;
    else {
        int fd = mkstemp(temp);
        if (fd < 0) error = errno;
        else {
            if (dprintf(fd, "url = %s\n", config->url) < 0 || fsync(fd)) error = errno;
            if (close(fd) && !error) error = errno;
            // Publish the complete file without overwriting an existing config.
            if (!error && link(temp, path)) error = errno;
            unlink(temp);
            if (!error && unlink(config->legacy)) error = errno;
        }
    }
    free(temp);
    free(path);
    free(dir);
    return error;
}
