#include <gtk/gtk.h>
#include <webkit2/webkit2.h>

static const char cover_script[] = {
#embed "cover.js"
    , 0
};

static const char css[] = {
#embed "artwork.css"
    , 0
};

// Use the server's own deck selector so the cover, backdrop and controls
// follow the same initialization path as the web remote.
static const char setup[] =
    "document.querySelector('#deckMenu [value=artwork]').click();"
    "window.addEventListener('keydown', e => {"
    "  if (e.key === 'Escape' && document.querySelector('#library[open]')) {"
    "    e.preventDefault(); document.getElementById('library').close(); return;"
    "  }"
    "  if (!e.target.matches('input, textarea') && /^[1-5]$/.test(e.key)) e.stopImmediatePropagation();"
    "}, true);"
    "for (const row of document.querySelectorAll('#keys dt')) {"
    "  if (row.textContent.startsWith('1')) { row.nextElementSibling.remove(); row.remove(); }"
    "}"
    "const fullButton = document.getElementById('expand');"
    "fullButton.hidden = false;"
    "fullButton.onclick = () => window.webkit.messageHandlers.fullscreen.postMessage(null);"
    "{"
    "  let active;"
    "  const report = () => {"
    "    const playing = document.body.classList.contains('playing');"
    "    if (playing === active) return;"
    "    active = playing;"
    "    window.webkit.messageHandlers.playing.postMessage(playing);"
    "  };"
    "  new MutationObserver(report).observe(document.body, {attributes: true, attributeFilter: ['class']});"
    "  report();"
    "}";

typedef enum {
    INHIBIT_NONE,
    INHIBIT_SCREENSAVER,
    INHIBIT_GNOME,
    INHIBIT_PORTAL,
} InhibitKind;

static GtkWindow *window;
static WebKitWebView *view;
static GtkWidget *status;
static const char *url;
static guint retry;
static gboolean fullscreen;
static GDBusConnection *session_bus;
static gboolean want_inhibit;
static gboolean inhibit_pending;
static InhibitKind inhibit_kind;
static guint32 inhibit_cookie;
static char *inhibit_handle;

static void inhibit_try(InhibitKind kind);

static void release_inhibit_handle(GDBusConnection *bus, InhibitKind kind, guint32 cookie, const char *handle) {
    if (!bus || g_dbus_connection_is_closed(bus))
        return;
    if (kind == INHIBIT_SCREENSAVER)
        g_dbus_connection_call(bus,
            "org.freedesktop.ScreenSaver", "/org/freedesktop/ScreenSaver", "org.freedesktop.ScreenSaver",
            "UnInhibit", g_variant_new("(u)", cookie),
            NULL, G_DBUS_CALL_FLAGS_NONE, 5000, NULL, NULL, NULL);
    else if (kind == INHIBIT_GNOME)
        g_dbus_connection_call(bus,
            "org.gnome.SessionManager", "/org/gnome/SessionManager", "org.gnome.SessionManager",
            "Uninhibit", g_variant_new("(u)", cookie),
            NULL, G_DBUS_CALL_FLAGS_NONE, 5000, NULL, NULL, NULL);
    else if (kind == INHIBIT_PORTAL && handle)
        g_dbus_connection_call(bus,
            "org.freedesktop.portal.Desktop", handle, "org.freedesktop.portal.Request",
            "Close", NULL,
            NULL, G_DBUS_CALL_FLAGS_NONE, 5000, NULL, NULL, NULL);
}

static void release_inhibit(void) {
    if (inhibit_kind == INHIBIT_NONE)
        return;
    InhibitKind kind = inhibit_kind;
    guint32 cookie = inhibit_cookie;
    g_autofree char *handle = g_steal_pointer(&inhibit_handle);
    inhibit_kind = INHIBIT_NONE;
    inhibit_cookie = 0;
    release_inhibit_handle(session_bus, kind, cookie, handle);
}

static void inhibit_reply(GObject *source, GAsyncResult *res, gpointer data) {
    GDBusConnection *bus = G_DBUS_CONNECTION(source);
    InhibitKind kind = GPOINTER_TO_INT(data);
    g_autoptr(GVariant) reply = g_dbus_connection_call_finish(bus, res, NULL);
    if (!reply) {
        if (!want_inhibit || g_dbus_connection_is_closed(bus)) {
            inhibit_pending = FALSE;
            return;
        }
        if (kind == INHIBIT_SCREENSAVER)
            inhibit_try(INHIBIT_GNOME);
        else if (kind == INHIBIT_GNOME)
            inhibit_try(INHIBIT_PORTAL);
        else
            inhibit_pending = FALSE;
        return;
    }

    inhibit_pending = FALSE;
    guint32 cookie = 0;
    g_autofree char *handle = NULL;
    if (kind == INHIBIT_PORTAL)
        g_variant_get(reply, "(o)", &handle);
    else
        g_variant_get(reply, "(u)", &cookie);

    if (!want_inhibit) {
        release_inhibit_handle(bus, kind, cookie, handle);
        return;
    }

    inhibit_kind = kind;
    inhibit_cookie = cookie;
    inhibit_handle = g_steal_pointer(&handle);
}

static void inhibit_try(InhibitKind kind) {
    if (!session_bus || g_dbus_connection_is_closed(session_bus)) {
        inhibit_pending = FALSE;
        return;
    }
    if (kind == INHIBIT_SCREENSAVER) {
        g_dbus_connection_call(session_bus,
            "org.freedesktop.ScreenSaver", "/org/freedesktop/ScreenSaver", "org.freedesktop.ScreenSaver",
            "Inhibit", g_variant_new("(ss)", "Player", "Playing music"),
            G_VARIANT_TYPE("(u)"), G_DBUS_CALL_FLAGS_NONE, 5000, NULL,
            inhibit_reply, GINT_TO_POINTER(INHIBIT_SCREENSAVER));
    } else if (kind == INHIBIT_GNOME) {
        // Flag 8 inhibits idle/screensaver without blocking logout or suspend.
        g_dbus_connection_call(session_bus,
            "org.gnome.SessionManager", "/org/gnome/SessionManager", "org.gnome.SessionManager",
            "Inhibit", g_variant_new("(susu)", "Player", (guint32)0, "Playing music", (guint32)8),
            G_VARIANT_TYPE("(u)"), G_DBUS_CALL_FLAGS_NONE, 5000, NULL,
            inhibit_reply, GINT_TO_POINTER(INHIBIT_GNOME));
    } else if (kind == INHIBIT_PORTAL) {
        GVariantBuilder options;
        g_variant_builder_init(&options, G_VARIANT_TYPE_VARDICT);
        g_variant_builder_add(&options, "{sv}", "reason", g_variant_new_string("Playing music"));
        g_dbus_connection_call(session_bus,
            "org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop", "org.freedesktop.portal.Inhibit",
            "Inhibit", g_variant_new("(sua{sv})", "", (guint32)8, &options),
            G_VARIANT_TYPE("(o)"), G_DBUS_CALL_FLAGS_NONE, 5000, NULL,
            inhibit_reply, GINT_TO_POINTER(INHIBIT_PORTAL));
    }
}

static void bus_ready(GObject *, GAsyncResult *res, gpointer) {
    g_clear_object(&session_bus);
    session_bus = g_bus_get_finish(res, NULL);
    if (!session_bus || !want_inhibit) {
        inhibit_pending = FALSE;
        return;
    }
    inhibit_try(INHIBIT_SCREENSAVER);
}

static void set_inhibit(gboolean active) {
    want_inhibit = active;
    if (!active) {
        release_inhibit();
        return;
    }
    if (inhibit_kind != INHIBIT_NONE || inhibit_pending)
        return;
    inhibit_pending = TRUE;
    if (!session_bus || g_dbus_connection_is_closed(session_bus))
        g_bus_get(G_BUS_TYPE_SESSION, NULL, bus_ready, NULL);
    else
        inhibit_try(INHIBIT_SCREENSAVER);
}

static void sync_button(void) {
    const char *script = fullscreen
        ? "icon($('expand'),'closeFull'); label($('expand'),'Exit full screen');"
        : "icon($('expand'),'openFull'); label($('expand'),'Full screen');";
    webkit_web_view_evaluate_javascript(view, script, -1, NULL, NULL, NULL, NULL, NULL);
}

static void toggle_fullscreen(void) {
    if (fullscreen)
        gtk_window_unfullscreen(window);
    else
        gtk_window_fullscreen(window);
}

static void fullscreen_message(WebKitUserContentManager *, WebKitJavascriptResult *, gpointer) {
    toggle_fullscreen();
}

static void playing_message(WebKitUserContentManager *, WebKitJavascriptResult *result, gpointer) {
    JSCValue *value = webkit_javascript_result_get_js_value(result);
    set_inhibit(value && jsc_value_is_boolean(value) && jsc_value_to_boolean(value));
}

static gboolean window_state(GtkWidget *, GdkEventWindowState *event, gpointer) {
    fullscreen = event->new_window_state & GDK_WINDOW_STATE_FULLSCREEN;
    if (event->changed_mask & GDK_WINDOW_STATE_FULLSCREEN)
        sync_button();
    return FALSE;
}

static gboolean key_pressed(GtkWidget *, GdkEventKey *event, gpointer) {
    if (event->keyval == GDK_KEY_F11)
        toggle_fullscreen();
    else if ((event->state & GDK_CONTROL_MASK) && event->keyval == GDK_KEY_q)
        gtk_main_quit();
    else
        return FALSE;
    return TRUE;
}

static gboolean reconnect(gpointer) {
    retry = 0;
    webkit_web_view_load_uri(view, url);
    return G_SOURCE_REMOVE;
}

static gboolean failed(WebKitWebView *, WebKitLoadEvent, const char *, GError *error, gpointer) {
    set_inhibit(FALSE);
    g_autofree char *message = g_strdup_printf("Cannot connect to %s\n%s\nRetrying…", url, error->message);
    gtk_label_set_text(GTK_LABEL(status), message);
    gtk_widget_show(status);
    if (!retry)
        retry = g_timeout_add_seconds(4, reconnect, NULL);
    return TRUE;
}

static void loaded(WebKitWebView *, WebKitLoadEvent event, gpointer) {
    if (event == WEBKIT_LOAD_STARTED)
        set_inhibit(FALSE);
    else if (event == WEBKIT_LOAD_FINISHED && !retry) {
        gtk_widget_hide(status);
        sync_button();
    }
}

static void web_process_terminated(WebKitWebView *, WebKitWebProcessTerminationReason, gpointer) {
    set_inhibit(FALSE);
}

int main(int argc, char **argv) {
    g_autofree char *option_url = NULL;
    gboolean print_url = FALSE;
    GOptionEntry options[] = {
        {"url", 'u', 0, G_OPTION_ARG_STRING, &option_url, "Player server address", "URL"},
        {"print-url", 0, 0, G_OPTION_ARG_NONE, &print_url, "Print resolved address and exit", NULL},
        {0}
    };
    g_autoptr(GOptionContext) args = g_option_context_new("[URL]");
    g_option_context_add_main_entries(args, options, NULL);
    g_option_context_set_summary(args, "Priority: --url or positional URL, PLAYER_URL, "
                                       "$XDG_CONFIG_HOME/player/client-url, http://127.0.0.1:8888");
    g_autoptr(GError) error = NULL;
    if (!g_option_context_parse(args, &argc, &argv, &error)) {
        g_printerr("%s\n", error->message);
        return 2;
    }
    if (argc > 2 || (argc == 2 && option_url)) {
        g_printerr("Specify just one URL. See --help.\n");
        return 2;
    }

    g_autofree char *saved = NULL;
    url = option_url ? option_url : argv[1];
    if (!url) {
        url = g_getenv("PLAYER_URL");
        if (!url || !*url) {
            g_autofree char *path = g_build_filename(g_get_user_config_dir(), "player", "client-url", NULL);
            if (g_file_get_contents(path, &saved, NULL, &error))
                url = g_strstrip(saved);
            else if (g_error_matches(error, G_FILE_ERROR, G_FILE_ERROR_NOENT))
                url = "http://127.0.0.1:8888";
            else {
                g_printerr("%s\n", error->message);
                return 2;
            }
        }
    }
    g_autoptr(GUri) uri = g_uri_parse(url, G_URI_FLAGS_NONE, NULL);
    if (!uri || !g_uri_get_host(uri) || !*g_uri_get_host(uri) ||
        g_uri_get_userinfo(uri) || g_uri_get_query(uri) || g_uri_get_fragment(uri) ||
        (*g_uri_get_path(uri) && !g_str_equal(g_uri_get_path(uri), "/")) ||
        !(g_str_equal(g_uri_get_scheme(uri), "http") || g_str_equal(g_uri_get_scheme(uri), "https"))) {
        g_printerr("Expected an HTTP or HTTPS server URL such as https://mini.local:8888\n");
        return 2;
    }

    if (print_url) {
        g_print("%s\n", url);
        return 0;
    }

    gtk_init(NULL, NULL);
    window = GTK_WINDOW(gtk_window_new(GTK_WINDOW_TOPLEVEL));
    gtk_window_set_title(window, "Player");
    gtk_window_set_default_size(window, 1280, 720);
    g_signal_connect(window, "destroy", G_CALLBACK(gtk_main_quit), NULL);
    g_signal_connect(window, "key-press-event", G_CALLBACK(key_pressed), NULL);
    g_signal_connect(window, "window-state-event", G_CALLBACK(window_state), NULL);

    // A private session keeps preferences and cached pages out of other apps.
    g_autoptr(WebKitWebContext) context = webkit_web_context_new_ephemeral();
    view = WEBKIT_WEB_VIEW(webkit_web_view_new_with_context(context));
    WebKitUserContentManager *manager = webkit_web_view_get_user_content_manager(view);
    g_signal_connect(manager, "script-message-received::fullscreen", G_CALLBACK(fullscreen_message), NULL);
    webkit_user_content_manager_register_script_message_handler(manager, "fullscreen");
    g_signal_connect(manager, "script-message-received::playing", G_CALLBACK(playing_message), NULL);
    webkit_user_content_manager_register_script_message_handler(manager, "playing");
    g_autoptr(WebKitUserStyleSheet) style = webkit_user_style_sheet_new(
        css, WEBKIT_USER_CONTENT_INJECT_TOP_FRAME, WEBKIT_USER_STYLE_LEVEL_USER, NULL, NULL);
    webkit_user_content_manager_add_style_sheet(manager, style);
    g_autoptr(WebKitUserScript) script = webkit_user_script_new(
        setup, WEBKIT_USER_CONTENT_INJECT_TOP_FRAME, WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_END, NULL, NULL);
    webkit_user_content_manager_add_script(manager, script);
    g_autoptr(WebKitUserScript) cover = webkit_user_script_new(
        cover_script, WEBKIT_USER_CONTENT_INJECT_TOP_FRAME, WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_END, NULL, NULL);
    webkit_user_content_manager_add_script(manager, cover);
    g_signal_connect(view, "load-failed", G_CALLBACK(failed), NULL);
    g_signal_connect(view, "load-changed", G_CALLBACK(loaded), NULL);
    g_signal_connect(view, "web-process-terminated", G_CALLBACK(web_process_terminated), NULL);

    GtkWidget *overlay = gtk_overlay_new();
    gtk_container_add(GTK_CONTAINER(window), overlay);
    gtk_container_add(GTK_CONTAINER(overlay), GTK_WIDGET(view));
    GdkRGBA background = {0.063, 0.059, 0.075, 1};
    webkit_web_view_set_background_color(view, &background);
    status = gtk_label_new(NULL);
    gtk_label_set_justify(GTK_LABEL(status), GTK_JUSTIFY_CENTER);
    gtk_style_context_add_class(gtk_widget_get_style_context(status), "view");
    gtk_overlay_add_overlay(GTK_OVERLAY(overlay), status);
    gtk_label_set_text(GTK_LABEL(status), "Connecting to Player…");
    gtk_window_set_decorated(window, FALSE);
    gtk_widget_show_all(GTK_WIDGET(window));
    webkit_web_view_load_uri(view, url);
    gtk_main();
    set_inhibit(FALSE);
    if (session_bus) {
        if (!g_dbus_connection_is_closed(session_bus))
            g_dbus_connection_flush_sync(session_bus, NULL, NULL);
        g_clear_object(&session_bus);
    }
    return 0;
}
