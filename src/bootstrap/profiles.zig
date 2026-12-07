//! Supported startup profiles for the integrated SDK.

/// Describes the application capabilities selected for an SDK build.
pub const Profile = enum {
    /// Deterministic simulation without SDL3 or a GPU backend.
    headless,
    /// Native desktop startup using SDL3 and wgpu-native.
    desktop,
};

/// Anti-aliasing mode selected as the default for desktop render views.
pub const AntiAliasing = enum { none, fxaa, taa };

/// Default quality options applied to Prism views created by the desktop renderer.
pub const RenderingOptions = struct {
    /// Anti-aliasing strategy requested for newly created render views.
    anti_aliasing: AntiAliasing = .fxaa,
    /// Requested render scale relative to the output dimensions.
    resolution_scale: f32 = 1.0,
    /// Whether unsupported settings may resolve to a supported fallback.
    allow_fallback: bool = true,
};

/// Selects optional desktop rendering subsystems. Headless builds accept the shape for API
/// compatibility, but cannot initialize the selected desktop features.
pub const RendererConfig = struct {
    /// Register UI widgets and the Plume toolkit on the shared UI tree and draw pipeline.
    ui: bool = true,
    /// Register the optional Helios indirect-lighting service.
    helios: bool = false,
    /// Register editor-oriented gizmos, shapes, diagnostics, and picking helpers.
    editor_tools: bool = false,
};
