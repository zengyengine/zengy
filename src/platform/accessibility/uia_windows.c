//! Windows UI Automation bridge. Publishes the semantic tree and queues the same actions as the Linux adapter.

#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <ole2.h>
#include <uiautomation.h>
#include <uiautomationcoreapi.h>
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
    int kind;
    double value;
} ZengyA11yAction;

enum { ROLE_BUTTON = 3, ROLE_SLIDER = 11 };

typedef struct Provider Provider;

typedef struct {
    IRawElementProviderSimpleVtbl *lpVtbl;
    Provider *owner;
} SimpleIface;
typedef struct {
    IRawElementProviderFragmentVtbl *lpVtbl;
    Provider *owner;
} FragmentIface;
typedef struct {
    IRawElementProviderFragmentRootVtbl *lpVtbl;
    Provider *owner;
} RootIface;
typedef struct {
    IInvokeProviderVtbl *lpVtbl;
    Provider *owner;
} InvokeIface;
typedef struct {
    IRangeValueProviderVtbl *lpVtbl;
    Provider *owner;
} RangeIface;

struct Provider {
    SimpleIface simple;
    FragmentIface fragment;
    RootIface root;
    InvokeIface invoke;
    RangeIface range;
    LONG refs;
    int slot; /* -1 window/root */
};

static ZengyA11yNode nodes[ZENGY_A11Y_MAX];
static int node_count;
static Provider window_provider;
static Provider child_providers[ZENGY_A11Y_MAX];
static ZengyA11yAction pending[ZENGY_A11Y_MAX];
static int pending_count;
static int started;
static int focus_slot = -1;
static HWND hwnd;
static int com_ready;

static void push_action(unsigned index, unsigned generation, int kind, double value) {
    if (pending_count >= ZENGY_A11Y_MAX) return;
    pending[pending_count++] = (ZengyA11yAction){ index, generation, kind, value };
}

static HRESULT set_bstr(VARIANT *out, const char *utf8) {
    int wide_len = MultiByteToWideChar(CP_UTF8, 0, utf8, -1, NULL, 0);
    BSTR text = SysAllocStringLen(NULL, wide_len > 0 ? (UINT)(wide_len - 1) : 0);
    if (!text) return E_OUTOFMEMORY;
    if (wide_len > 1) MultiByteToWideChar(CP_UTF8, 0, utf8, -1, text, wide_len);
    VariantInit(out);
    out->vt = VT_BSTR;
    out->bstrVal = text;
    return S_OK;
}

static HRESULT set_i4(VARIANT *out, int value) {
    VariantInit(out);
    out->vt = VT_I4;
    out->lVal = value;
    return S_OK;
}

static HRESULT set_bool(VARIANT *out, int value) {
    VariantInit(out);
    out->vt = VT_BOOL;
    out->boolVal = value ? VARIANT_TRUE : VARIANT_FALSE;
    return S_OK;
}

static Provider *from_simple(IRawElementProviderSimple *self) { return ((SimpleIface *)self)->owner; }
static Provider *from_fragment(IRawElementProviderFragment *self) { return ((FragmentIface *)self)->owner; }
static Provider *from_root(IRawElementProviderFragmentRoot *self) { return ((RootIface *)self)->owner; }
static Provider *from_invoke(IInvokeProvider *self) { return ((InvokeIface *)self)->owner; }
static Provider *from_range(IRangeValueProvider *self) { return ((RangeIface *)self)->owner; }

static ULONG provider_addref(Provider *provider) { return (ULONG)InterlockedIncrement(&provider->refs); }
static ULONG provider_release(Provider *provider) {
    LONG refs = InterlockedDecrement(&provider->refs);
    return (ULONG)refs;
}

static HRESULT query_provider(Provider *provider, REFIID riid, void **out) {
    if (!out) return E_POINTER;
    *out = NULL;
    if (IsEqualIID(riid, &IID_IUnknown) || IsEqualIID(riid, &IID_IRawElementProviderSimple)) {
        *out = &provider->simple;
    } else if (IsEqualIID(riid, &IID_IRawElementProviderFragment)) {
        *out = &provider->fragment;
    } else if (provider->slot < 0 && IsEqualIID(riid, &IID_IRawElementProviderFragmentRoot)) {
        *out = &provider->root;
    } else if (provider->slot >= 0 && provider->slot < node_count && nodes[provider->slot].role == ROLE_BUTTON && IsEqualIID(riid, &IID_IInvokeProvider)) {
        *out = &provider->invoke;
    } else if (provider->slot >= 0 && provider->slot < node_count && nodes[provider->slot].role == ROLE_SLIDER && IsEqualIID(riid, &IID_IRangeValueProvider)) {
        *out = &provider->range;
    } else {
        return E_NOINTERFACE;
    }
    provider_addref(provider);
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE simple_qi(IRawElementProviderSimple *self, REFIID riid, void **out) {
    return query_provider(from_simple(self), riid, out);
}
static ULONG STDMETHODCALLTYPE simple_addref(IRawElementProviderSimple *self) { return provider_addref(from_simple(self)); }
static ULONG STDMETHODCALLTYPE simple_release(IRawElementProviderSimple *self) { return provider_release(from_simple(self)); }
static HRESULT STDMETHODCALLTYPE simple_options(IRawElementProviderSimple *self, enum ProviderOptions *out) {
    (void)self;
    if (!out) return E_POINTER;
    *out = ProviderOptions_ServerSideProvider;
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE simple_pattern(IRawElementProviderSimple *self, PATTERNID pattern, IUnknown **out) {
    Provider *provider = from_simple(self);
    if (!out) return E_POINTER;
    *out = NULL;
    if (provider->slot >= 0 && provider->slot < node_count) {
        if (pattern == UIA_InvokePatternId && nodes[provider->slot].role == ROLE_BUTTON) {
            *out = (IUnknown *)&provider->invoke;
            provider_addref(provider);
        } else if (pattern == UIA_RangeValuePatternId && nodes[provider->slot].role == ROLE_SLIDER) {
            *out = (IUnknown *)&provider->range;
            provider_addref(provider);
        }
    }
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE simple_property(IRawElementProviderSimple *self, PROPERTYID id, VARIANT *out) {
    Provider *provider = from_simple(self);
    if (!out) return E_POINTER;
    VariantInit(out);
    if (id == UIA_NamePropertyId) {
        const char *name = provider->slot < 0 ? "zengy" : (provider->slot < node_count ? nodes[provider->slot].name : "");
        return set_bstr(out, name);
    }
    if (id == UIA_ControlTypePropertyId) {
        int type = UIA_WindowControlTypeId;
        if (provider->slot >= 0 && provider->slot < node_count) {
            type = nodes[provider->slot].role == ROLE_SLIDER ? UIA_SliderControlTypeId : UIA_ButtonControlTypeId;
        }
        return set_i4(out, type);
    }
    if (id == UIA_IsEnabledPropertyId) {
        int enabled = provider->slot < 0 || (provider->slot < node_count && !nodes[provider->slot].disabled);
        return set_bool(out, enabled);
    }
    if (id == UIA_IsKeyboardFocusablePropertyId || id == UIA_IsControlElementPropertyId || id == UIA_IsContentElementPropertyId) {
        return set_bool(out, 1);
    }
    if (id == UIA_HasKeyboardFocusPropertyId) {
        return set_bool(out, provider->slot >= 0 && provider->slot == focus_slot);
    }
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE simple_host(IRawElementProviderSimple *self, IRawElementProviderSimple **out) {
    Provider *provider = from_simple(self);
    if (!out) return E_POINTER;
    *out = NULL;
    if (provider->slot < 0 && hwnd) return UiaHostProviderFromHwnd(hwnd, out);
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE fragment_qi(IRawElementProviderFragment *self, REFIID riid, void **out) {
    return query_provider(from_fragment(self), riid, out);
}
static ULONG STDMETHODCALLTYPE fragment_addref(IRawElementProviderFragment *self) { return provider_addref(from_fragment(self)); }
static ULONG STDMETHODCALLTYPE fragment_release(IRawElementProviderFragment *self) { return provider_release(from_fragment(self)); }
static HRESULT STDMETHODCALLTYPE fragment_navigate(IRawElementProviderFragment *self, enum NavigateDirection direction, IRawElementProviderFragment **out) {
    Provider *provider = from_fragment(self);
    if (!out) return E_POINTER;
    *out = NULL;
    Provider *target = NULL;
    if (provider->slot < 0) {
        if (direction == NavigateDirection_FirstChild && node_count > 0) target = &child_providers[0];
        if (direction == NavigateDirection_LastChild && node_count > 0) target = &child_providers[node_count - 1];
    } else {
        if (direction == NavigateDirection_Parent) target = &window_provider;
        if (direction == NavigateDirection_NextSibling && provider->slot + 1 < node_count) target = &child_providers[provider->slot + 1];
        if (direction == NavigateDirection_PreviousSibling && provider->slot > 0) target = &child_providers[provider->slot - 1];
    }
    if (target) {
        *out = (IRawElementProviderFragment *)&target->fragment;
        provider_addref(target);
    }
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE fragment_runtime(IRawElementProviderFragment *self, SAFEARRAY **out) {
    Provider *provider = from_fragment(self);
    if (!out) return E_POINTER;
    *out = NULL;
    if (provider->slot < 0) return S_OK;
    SAFEARRAY *ids = SafeArrayCreateVector(VT_I4, 0, 2);
    if (!ids) return E_OUTOFMEMORY;
    LONG i0 = 0, i1 = 1;
    int runtime = UiaAppendRuntimeId;
    int slot = provider->slot;
    SafeArrayPutElement(ids, &i0, &runtime);
    SafeArrayPutElement(ids, &i1, &slot);
    *out = ids;
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE fragment_bounds(IRawElementProviderFragment *self, struct UiaRect *out) {
    Provider *provider = from_fragment(self);
    if (!out) return E_POINTER;
    RECT rect = { 0, 0, 360, 220 };
    if (hwnd) GetWindowRect(hwnd, &rect);
    out->left = rect.left + 16;
    out->top = rect.top + 16 + (provider->slot < 0 ? 0 : provider->slot * 36);
    out->width = provider->slot < 0 ? 320 : 200;
    out->height = provider->slot < 0 ? 180 : 28;
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE fragment_embedded(IRawElementProviderFragment *self, SAFEARRAY **out) {
    (void)self;
    if (!out) return E_POINTER;
    *out = NULL;
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE fragment_focus(IRawElementProviderFragment *self) {
    Provider *provider = from_fragment(self);
    if (provider->slot < 0 || provider->slot >= node_count) return S_OK;
    focus_slot = provider->slot;
    nodes[focus_slot].focused = 1;
    push_action(nodes[focus_slot].index, nodes[focus_slot].generation, 3, 0);
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE fragment_root(IRawElementProviderFragment *self, IRawElementProviderFragmentRoot **out) {
    (void)self;
    if (!out) return E_POINTER;
    *out = (IRawElementProviderFragmentRoot *)&window_provider.root;
    provider_addref(&window_provider);
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE root_qi(IRawElementProviderFragmentRoot *self, REFIID riid, void **out) {
    return query_provider(from_root(self), riid, out);
}
static ULONG STDMETHODCALLTYPE root_addref(IRawElementProviderFragmentRoot *self) { return provider_addref(from_root(self)); }
static ULONG STDMETHODCALLTYPE root_release(IRawElementProviderFragmentRoot *self) { return provider_release(from_root(self)); }
static HRESULT STDMETHODCALLTYPE root_from_point(IRawElementProviderFragmentRoot *self, double x, double y, IRawElementProviderFragment **out) {
    (void)self; (void)x; (void)y;
    if (!out) return E_POINTER;
    *out = NULL;
    if (focus_slot >= 0 && focus_slot < node_count) {
        *out = (IRawElementProviderFragment *)&child_providers[focus_slot].fragment;
        provider_addref(&child_providers[focus_slot]);
    } else {
        *out = (IRawElementProviderFragment *)&window_provider.fragment;
        provider_addref(&window_provider);
    }
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE root_focus(IRawElementProviderFragmentRoot *self, IRawElementProviderFragment **out) {
    (void)self;
    if (!out) return E_POINTER;
    *out = NULL;
    if (focus_slot >= 0 && focus_slot < node_count) {
        *out = (IRawElementProviderFragment *)&child_providers[focus_slot].fragment;
        provider_addref(&child_providers[focus_slot]);
    }
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE invoke_qi(IInvokeProvider *self, REFIID riid, void **out) {
    return query_provider(from_invoke(self), riid, out);
}
static ULONG STDMETHODCALLTYPE invoke_addref(IInvokeProvider *self) { return provider_addref(from_invoke(self)); }
static ULONG STDMETHODCALLTYPE invoke_release(IInvokeProvider *self) { return provider_release(from_invoke(self)); }
static HRESULT STDMETHODCALLTYPE invoke_do(IInvokeProvider *self) {
    Provider *provider = from_invoke(self);
    if (provider->slot < 0 || provider->slot >= node_count) return E_FAIL;
    push_action(nodes[provider->slot].index, nodes[provider->slot].generation, 1, 0);
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE range_qi(IRangeValueProvider *self, REFIID riid, void **out) {
    return query_provider(from_range(self), riid, out);
}
static ULONG STDMETHODCALLTYPE range_addref(IRangeValueProvider *self) { return provider_addref(from_range(self)); }
static ULONG STDMETHODCALLTYPE range_release(IRangeValueProvider *self) { return provider_release(from_range(self)); }
static HRESULT STDMETHODCALLTYPE range_set(IRangeValueProvider *self, double value) {
    Provider *provider = from_range(self);
    if (provider->slot < 0 || provider->slot >= node_count) return E_FAIL;
    nodes[provider->slot].value = value;
    push_action(nodes[provider->slot].index, nodes[provider->slot].generation, 2, value);
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE range_get(IRangeValueProvider *self, double *out) {
    Provider *provider = from_range(self);
    if (!out) return E_POINTER;
    *out = (provider->slot >= 0 && provider->slot < node_count) ? nodes[provider->slot].value : 0;
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE range_readonly(IRangeValueProvider *self, WINBOOL *out) {
    (void)self;
    if (!out) return E_POINTER;
    *out = FALSE;
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE range_max(IRangeValueProvider *self, double *out) { (void)self; if (!out) return E_POINTER; *out = 100; return S_OK; }
static HRESULT STDMETHODCALLTYPE range_min(IRangeValueProvider *self, double *out) { (void)self; if (!out) return E_POINTER; *out = 0; return S_OK; }
static HRESULT STDMETHODCALLTYPE range_large(IRangeValueProvider *self, double *out) { (void)self; if (!out) return E_POINTER; *out = 10; return S_OK; }
static HRESULT STDMETHODCALLTYPE range_small(IRangeValueProvider *self, double *out) { (void)self; if (!out) return E_POINTER; *out = 1; return S_OK; }

static IRawElementProviderSimpleVtbl simple_vtbl = {
    simple_qi, simple_addref, simple_release, simple_options, simple_pattern, simple_property, simple_host
};
static IRawElementProviderFragmentVtbl fragment_vtbl = {
    fragment_qi, fragment_addref, fragment_release, fragment_navigate, fragment_runtime, fragment_bounds, fragment_embedded, fragment_focus, fragment_root
};
static IRawElementProviderFragmentRootVtbl root_vtbl = {
    root_qi, root_addref, root_release, root_from_point, root_focus
};
static IInvokeProviderVtbl invoke_vtbl = {
    invoke_qi, invoke_addref, invoke_release, invoke_do
};
static IRangeValueProviderVtbl range_vtbl = {
    range_qi, range_addref, range_release, range_set, range_get, range_readonly, range_max, range_min, range_large, range_small
};

static void init_provider(Provider *provider, int slot) {
    memset(provider, 0, sizeof(*provider));
    provider->simple.lpVtbl = &simple_vtbl;
    provider->simple.owner = provider;
    provider->fragment.lpVtbl = &fragment_vtbl;
    provider->fragment.owner = provider;
    provider->root.lpVtbl = &root_vtbl;
    provider->root.owner = provider;
    provider->invoke.lpVtbl = &invoke_vtbl;
    provider->invoke.owner = provider;
    provider->range.lpVtbl = &range_vtbl;
    provider->range.owner = provider;
    provider->refs = 1;
    provider->slot = slot;
}

static LRESULT CALLBACK wnd_proc(HWND window, UINT msg, WPARAM wparam, LPARAM lparam) {
    if (msg == WM_GETOBJECT && (DWORD)lparam == (DWORD)UiaRootObjectId) {
        return UiaReturnRawElementProvider(window, wparam, lparam, (IRawElementProviderSimple *)&window_provider.simple);
    }
    if (msg == WM_KEYDOWN && node_count > 0) {
        if (wparam == VK_TAB) {
            int next = focus_slot < 0 ? 0 : (focus_slot + 1) % node_count;
            focus_slot = next;
            push_action(nodes[next].index, nodes[next].generation, 3, 0);
            return 0;
        }
        if ((wparam == VK_RETURN || wparam == VK_SPACE) && focus_slot >= 0 && nodes[focus_slot].role == ROLE_BUTTON) {
            push_action(nodes[focus_slot].index, nodes[focus_slot].generation, 1, 0);
            return 0;
        }
        if ((wparam == VK_LEFT || wparam == VK_RIGHT) && focus_slot >= 0 && nodes[focus_slot].role == ROLE_SLIDER) {
            double next = nodes[focus_slot].value + (wparam == VK_RIGHT ? 5.0 : -5.0);
            if (next < 0) next = 0;
            if (next > 100) next = 100;
            nodes[focus_slot].value = next;
            push_action(nodes[focus_slot].index, nodes[focus_slot].generation, 2, next);
            return 0;
        }
    }
    return DefWindowProcW(window, msg, wparam, lparam);
}

int zengy_a11y_start(void) {
    if (started) return 0;
    HRESULT hr = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    if (FAILED(hr) && hr != RPC_E_CHANGED_MODE) return -1;
    com_ready = SUCCEEDED(hr);
    WNDCLASSW cls;
    memset(&cls, 0, sizeof(cls));
    cls.lpfnWndProc = wnd_proc;
    cls.hInstance = GetModuleHandleW(NULL);
    cls.lpszClassName = L"ZengyA11yWindow";
    cls.hbrBackground = (HBRUSH)(COLOR_WINDOW + 1);
    RegisterClassW(&cls);
    hwnd = CreateWindowExW(0, L"ZengyA11yWindow", L"zengy", WS_OVERLAPPEDWINDOW | WS_VISIBLE, 80, 80, 360, 220, NULL, NULL, cls.hInstance, NULL);
    if (!hwnd) return -1;
    init_provider(&window_provider, -1);
    ShowWindow(hwnd, SW_SHOW);
    UpdateWindow(hwnd);
    SetForegroundWindow(hwnd);
    started = 1;
    return 0;
}

void zengy_a11y_pump(void) {
    MSG msg;
    while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
}

void zengy_a11y_publish(const ZengyA11yNode *incoming, int count) {
    if (count > ZENGY_A11Y_MAX) count = ZENGY_A11Y_MAX;
    node_count = count;
    for (int i = 0; i < count; i++) {
        nodes[i] = incoming[i];
        nodes[i].name[ZENGY_A11Y_NAME - 1] = 0;
        init_provider(&child_providers[i], i);
        if (nodes[i].focused) focus_slot = i;
    }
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
    if (hwnd) {
        UiaReturnRawElementProvider(hwnd, 0, 0, NULL);
        DestroyWindow(hwnd);
        hwnd = NULL;
    }
    node_count = 0;
    focus_slot = -1;
    started = 0;
    if (com_ready) CoUninitialize();
    com_ready = 0;
}
