#pragma once

// The caller owns both strings. Only migrate after validating the saved URL.
typedef struct {
    char *url;
    char *legacy;
} JukeboxConfig;

int read_config(const char *root, JukeboxConfig *config);
int migrate_config(const char *root, const JukeboxConfig *config);
