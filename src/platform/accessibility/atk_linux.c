//! Linux AT-SPI bridge. Publishes the semantic tree through ATK and queues actions from the OS.

#include <atk/atk.h>
#include <atk-bridge.h>
#include <stdio.h>
#include <string.h>

enum { ZENGY_A11Y_MAX = 64, ZENGY_A11Y_NAME = 96 };

typedef struct ZengyA11yNode {
    unsigned index;
    unsigned generation;
    int role;
    int disabled;
    int focused;
    char name[ZENGY_A11Y_NAME];
    double value;
    int has_value;
} ZengyA11yNode;

typedef struct ZengyA11yAction {
    unsigned index;
    unsigned generation;
    int kind; /* 1 activate, 2 set_value, 3 focus */
    double value;
} ZengyA11yAction;

enum { ROLE_BUTTON = 3, ROLE_SLIDER = 11 };

static ZengyA11yNode nodes[ZENGY_A11Y_MAX];
static int node_count;
static AtkObject *root;
static AtkObject *children[ZENGY_A11Y_MAX];
static ZengyA11yAction pending[ZENGY_A11Y_MAX];
static int pending_count;
static int started;

static void push_action(unsigned index, unsigned generation, int kind, double value) {
    if (pending_count >= ZENGY_A11Y_MAX) return;
    pending[pending_count++] = (ZengyA11yAction){ index, generation, kind, value };
}

typedef struct {
    AtkObject parent;
    int slot;
} ZengyAtkNode;
typedef struct {
    AtkObjectClass parent_class;
} ZengyAtkNodeClass;

static void zengy_node_action_iface(AtkActionIface *iface);
static void zengy_node_value_iface(AtkValueIface *iface);

G_DEFINE_TYPE_WITH_CODE(ZengyAtkNode, zengy_atk_node, ATK_TYPE_OBJECT,
    G_IMPLEMENT_INTERFACE(ATK_TYPE_ACTION, zengy_node_action_iface)
    G_IMPLEMENT_INTERFACE(ATK_TYPE_VALUE, zengy_node_value_iface))

static const gchar *node_get_name(AtkObject *obj) {
    ZengyAtkNode *node = (ZengyAtkNode *)obj;
    if (node->slot < 0 || node->slot >= node_count) return "";
    return nodes[node->slot].name;
}
static AtkObject *node_get_parent(AtkObject *obj) {
    (void)obj;
    return root;
}
static gint node_get_index(AtkObject *obj) {
    return ((ZengyAtkNode *)obj)->slot;
}
static AtkRole node_get_role(AtkObject *obj) {
    ZengyAtkNode *node = (ZengyAtkNode *)obj;
    if (node->slot < 0 || node->slot >= node_count) return ATK_ROLE_UNKNOWN;
    if (nodes[node->slot].role == ROLE_BUTTON) return ATK_ROLE_PUSH_BUTTON;
    if (nodes[node->slot].role == ROLE_SLIDER) return ATK_ROLE_SLIDER;
    return ATK_ROLE_PANEL;
}
static void zengy_atk_node_class_init(ZengyAtkNodeClass *klass) {
    AtkObjectClass *atk = ATK_OBJECT_CLASS(klass);
    atk->get_name = node_get_name;
    atk->get_parent = node_get_parent;
    atk->get_index_in_parent = node_get_index;
    atk->get_role = node_get_role;
}
static void zengy_atk_node_init(ZengyAtkNode *node) { node->slot = -1; }

static gboolean node_do_action(AtkAction *action, gint i) {
    if (i != 0) return FALSE;
    ZengyAtkNode *node = (ZengyAtkNode *)action;
    if (node->slot < 0 || node->slot >= node_count) return FALSE;
    push_action(nodes[node->slot].index, nodes[node->slot].generation, 1, 0);
    return TRUE;
}
static gint node_n_actions(AtkAction *action) {
    ZengyAtkNode *node = (ZengyAtkNode *)action;
    if (node->slot < 0 || node->slot >= node_count) return 0;
    return nodes[node->slot].role == ROLE_BUTTON ? 1 : 0;
}
static const gchar *node_action_name(AtkAction *action, gint i) {
    (void)action;
    return i == 0 ? "activate" : NULL;
}
static void zengy_node_action_iface(AtkActionIface *iface) {
    iface->do_action = node_do_action;
    iface->get_n_actions = node_n_actions;
    iface->get_name = node_action_name;
}

static void node_get_value(AtkValue *obj, gdouble *value, gchar **text) {
    ZengyAtkNode *node = (ZengyAtkNode *)obj;
    if (value) *value = (node->slot >= 0 && node->slot < node_count) ? nodes[node->slot].value : 0;
    if (text) *text = NULL;
}
static void node_set_value(AtkValue *obj, gdouble new_value) {
    ZengyAtkNode *node = (ZengyAtkNode *)obj;
    if (node->slot < 0 || node->slot >= node_count) return;
    nodes[node->slot].value = new_value;
    push_action(nodes[node->slot].index, nodes[node->slot].generation, 2, new_value);
}
static AtkRange *node_get_range(AtkValue *obj) {
    (void)obj;
    return atk_range_new(0, 100, "slider");
}
static void zengy_node_value_iface(AtkValueIface *iface) {
    iface->get_value_and_text = node_get_value;
    iface->set_value = node_set_value;
    iface->get_range = node_get_range;
}

typedef struct {
    AtkObject parent;
} ZengyAtkRoot;
typedef struct {
    AtkObjectClass parent_class;
} ZengyAtkRootClass;
G_DEFINE_TYPE(ZengyAtkRoot, zengy_atk_root, ATK_TYPE_OBJECT)

static gint root_n_children(AtkObject *obj) {
    (void)obj;
    return node_count;
}
static AtkObject *root_ref_child(AtkObject *obj, gint i) {
    (void)obj;
    if (i < 0 || i >= node_count || !children[i]) return NULL;
    return g_object_ref(children[i]);
}
static const gchar *root_get_name(AtkObject *obj) {
    (void)obj;
    return "zengy";
}
static AtkRole root_get_role(AtkObject *obj) {
    (void)obj;
    return ATK_ROLE_APPLICATION;
}
static void zengy_atk_root_class_init(ZengyAtkRootClass *klass) {
    AtkObjectClass *atk = ATK_OBJECT_CLASS(klass);
    atk->get_n_children = root_n_children;
    atk->ref_child = root_ref_child;
    atk->get_name = root_get_name;
    atk->get_role = root_get_role;
}
static void zengy_atk_root_init(ZengyAtkRoot *obj) { (void)obj; }

static const gchar *util_name(void) { return "zengy"; }
static AtkObject *util_root(void) { return root; }

int zengy_a11y_start(void) {
    if (started) return 0;
    AtkUtilClass *klass = ATK_UTIL_CLASS(g_type_class_ref(ATK_TYPE_UTIL));
    klass->get_toolkit_name = util_name;
    klass->get_toolkit_version = util_name;
    klass->get_root = util_root;
    root = g_object_new(zengy_atk_root_get_type(), NULL);
    atk_object_initialize(root, NULL);
    atk_object_set_role(root, ATK_ROLE_APPLICATION);
    atk_object_set_name(root, "zengy");
    if (atk_bridge_adaptor_init(NULL, NULL) != 0) return -1;
    started = 1;
    return 0;
}

void zengy_a11y_pump(void) {
    GMainContext *ctx = g_main_context_default();
    for (int i = 0; i < 30; i++) {
        if (!g_main_context_pending(ctx)) break;
        g_main_context_iteration(ctx, FALSE);
    }
}

void zengy_a11y_publish(const ZengyA11yNode *incoming, int count) {
    if (count > ZENGY_A11Y_MAX) count = ZENGY_A11Y_MAX;
    for (int i = 0; i < node_count; i++) {
        if (children[i]) {
            g_object_unref(children[i]);
            children[i] = NULL;
        }
    }
    node_count = count;
    for (int i = 0; i < count; i++) {
        nodes[i] = incoming[i];
        nodes[i].name[ZENGY_A11Y_NAME - 1] = 0;
        ZengyAtkNode *child = g_object_new(zengy_atk_node_get_type(), NULL);
        child->slot = i;
        atk_object_initialize(ATK_OBJECT(child), NULL);
        atk_object_set_name(ATK_OBJECT(child), nodes[i].name);
        children[i] = ATK_OBJECT(child);
    }
    if (root) g_object_notify(G_OBJECT(root), "accessible-name");
    zengy_a11y_pump();
}

int zengy_a11y_poll(ZengyA11yAction *out) {
    zengy_a11y_pump();
    if (pending_count == 0) return 0;
    *out = pending[0];
    memmove(pending, pending + 1, (size_t)(pending_count - 1) * sizeof(pending[0]));
    pending_count -= 1;
    return 1;
}

void zengy_a11y_stop(void) {
    if (!started) return;
    atk_bridge_adaptor_cleanup();
    for (int i = 0; i < node_count; i++) {
        if (children[i]) g_object_unref(children[i]);
        children[i] = NULL;
    }
    node_count = 0;
    if (root) g_object_unref(root);
    root = NULL;
    started = 0;
}
