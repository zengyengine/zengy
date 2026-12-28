//! AT-SPI client used by the Linux accessibility test. It talks to the published tree.

#include <atspi/atspi.h>
#include <stdio.h>
#include <string.h>

static AtspiAccessible *find_named(AtspiAccessible *node, const char *name, int depth) {
    if (!node || depth > 6) return NULL;
    GError *error = NULL;
    gchar *node_name = atspi_accessible_get_name(node, &error);
    if (error) {
        g_error_free(error);
        error = NULL;
    }
    int match = node_name && strcmp(node_name, name) == 0;
    if (node_name) g_free(node_name);
    if (match) return g_object_ref(node);
    int count = atspi_accessible_get_child_count(node, NULL);
    for (int i = 0; i < count; i++) {
        AtspiAccessible *child = atspi_accessible_get_child_at_index(node, i, NULL);
        if (!child) continue;
        AtspiAccessible *found = find_named(child, name, depth + 1);
        g_object_unref(child);
        if (found) return found;
    }
    return NULL;
}

/* The client shares this process with the ATK bridge. `atspi_exit` would tear down that bridge. */
static int client_ready;

static int ensure_client(void) {
    if (client_ready) return 0;
    if (atspi_init() > 1) return -1;
    client_ready = 1;
    return 0;
}

int zengy_a11y_client_activate(const char *app_name, const char *node_name) {
    if (ensure_client() != 0) return -1;
    AtspiAccessible *desktop = atspi_get_desktop(0);
    AtspiAccessible *app = find_named(desktop, app_name, 0);
    if (!app) return -2;
    AtspiAccessible *target = find_named(app, node_name, 0);
    g_object_unref(app);
    if (!target) return -3;
    AtspiAction *action = atspi_accessible_get_action_iface(target);
    int rc = -4;
    if (action) {
        rc = atspi_action_do_action(action, 0, NULL) ? 0 : -5;
        g_object_unref(action);
    }
    g_object_unref(target);
    return rc;
}

int zengy_a11y_client_set_value(const char *app_name, const char *node_name, double value) {
    if (ensure_client() != 0) return -1;
    AtspiAccessible *desktop = atspi_get_desktop(0);
    AtspiAccessible *app = find_named(desktop, app_name, 0);
    if (!app) return -2;
    AtspiAccessible *target = find_named(app, node_name, 0);
    g_object_unref(app);
    if (!target) return -3;
    AtspiValue *iface = atspi_accessible_get_value_iface(target);
    int rc = -4;
    if (iface) {
        rc = atspi_value_set_current_value(iface, value, NULL) ? 0 : -5;
        g_object_unref(iface);
    }
    g_object_unref(target);
    return rc;
}
