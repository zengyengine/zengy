//! Headless public SDK facade (`@import("zengy")` in headless builds).

/// Core engine and ECS types.
pub const core = @import("engine");
/// Async compute, I/O work, typed task handles, and parallel query iteration.
pub const tasks = core.tasks;
/// Backend-neutral platform capabilities.
pub const platform = struct {
    /// Window capability contract.
    pub const window = @import("window");
    /// Input actions and mappings.
    pub const input = @import("input");
    /// Input haptics contract.
    pub const haptics = @import("input_haptics");
};
/// Renderer systems and backend-neutral GPU contracts.
pub const renderer = struct {
    /// GPU contract and resource types.
    pub const gpu = @import("graphics");
    /// Camera components and systems.
    pub const camera = @import("camera");
    /// 2D rendering extraction.
    pub const render_2d = @import("render_2d");
    /// 3D scene rendering.
    pub const render_3d = @import("render_3d");
    /// WESL/WGSL shader assets and modular linker.
    pub const shaders = render_3d.shaders;
    /// Extensible 3D material descriptors and contracts.
    pub const materials = render_3d.materials;
    /// Prism render orchestration.
    pub const prism = @import("prism");
    /// Helios indirect lighting.
    pub const helios = @import("helios");
    /// Geometry primitives.
    pub const geometry = @import("shapes");
    /// Debug gizmos.
    pub const gizmos = @import("gizmos");
    /// Text rendering support.
    pub const text = @import("text");
};
/// Scene graph and prefab functionality.
pub const scene = struct {
    /// Scene graph, transforms, and snapshots.
    pub const graph = @import("scene");
    /// glTF metadata, editable placements, validation, and transform history.
    pub const authoring = graph.authoring;
    /// Prefab authoring and instantiation.
    pub const prefab = @import("prefab");
};
/// Asset loading and resource management.
pub const assets = @import("assets");
/// Backend-neutral navigation mesh and path query contracts.
pub const navigation = @import("navigation");
/// Physics capability contracts.
pub const physics = @import("physics");
/// Backend-neutral audio contracts.
pub const audio = @import("audio");
/// UI tree, widgets, and Plume toolkit.
pub const ui = struct {
    /// UI capability contracts.
    pub const core = @import("ui_core");
    /// Standard widgets.
    pub const widgets = @import("ui_widgets");
    /// Plume toolkit.
    pub const plume = @import("ui_plume");
};
// Exported here, not from `engine`: the bridge imports `scene`, `graphics` and `ui_core`, which all import `engine`.
/// Composition-to-UI bridge: declarative component templates whose props are fed by reflected composition values.
/// `register` and `mount` create UI, `refresh` follows the source revision, `dropSource` detaches the source
/// before it is deinitialized, and `unmount` removes the UI. The bridge borrows the `UiTree`, the registry and the
/// source, and treats the anchor entity as data only.
pub const ui_composition = @import("ui_composition");
/// Static and dynamic extension APIs.
pub const plugins = struct {
    /// Core module, service, resource, and lifecycle contracts.
    pub const core = @import("engine");
};
/// Scripting host and language providers.
pub const scripting = struct {
    /// Language host contracts.
    pub const host = @import("scripting_host");
};
/// Diagnostics and structured logging.
pub const diagnostics = struct {
    /// Structured logging.
    pub const logging = @import("log");
    /// Runtime development diagnostics.
    pub const tools = @import("dev_tools");
    /// Optional plugin that records frames and publishes engine metrics.
    pub const observability = @import("observability");
};
/// Serialization formats.
pub const serialization = struct {
    /// JSON adapters.
    pub const json = @import("json_format");
    /// TOML adapters.
    pub const toml = @import("toml_format");
    /// Save-game slots, region snapshots, and user settings persistence.
    pub const persistence = @import("persistence");
};
/// Interaction systems.
pub const interaction = struct {
    /// Pointer picking and hit testing.
    pub const picking = @import("picking");
};
/// Test driver and visual capture utilities.
pub const testing = @import("testing");
/// Startup profiles and module composition.
pub const bootstrap = @import("bootstrap_runtime");

/// Application type for custom compositions.
pub const App = core.App;
/// Application configuration.
pub const AppConfig = core.AppConfig;
/// ECS world type.
pub const World = core.World;
/// Shared visibility gate for entities staged before atomic region activation.
pub const VisibilityGate = core.VisibilityGate;
/// Marker component that hides an entity from default queries.
pub const Disabled = core.Disabled;
/// Entity handle type.
pub const EntityHandle = core.EntityHandle;
/// Scheduler system context.
pub const SystemContext = core.SystemContext;
/// Bounded async task pool type.
pub const TaskPool = core.TaskPool;
pub const ReflectValue = core.ReflectValue;
pub const Clock = core.Clock;
pub const ClockRegistry = core.ClockRegistry;
/// Run condition combinators and common conditions for `run_if`.
pub const conditions = core.conditions;
pub const curves = core.curves;
pub const spatial = core.spatial;
pub const animation = core.animation;
pub const AnimationClip = core.AnimationClip;
pub const AnimationPlayer = core.AnimationPlayer;
pub const Skeleton = core.Skeleton;
pub const Transform = core.Transform;

test "integrated headless facade preserves core type identity" {
    const std = @import("std");
    try std.testing.expect(App == core.App);
    try std.testing.expect(World == core.World);
    try std.testing.expect(EntityHandle == core.EntityHandle);
    try std.testing.expect(TaskPool == core.TaskPool);
    try std.testing.expect(serialization.persistence.Store == @import("persistence").Store);
}
