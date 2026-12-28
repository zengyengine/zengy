//! Public Zig SDK entrypoint (`@import("engine")`).
//!
//! This module re-exports the minimal headless core contracts:
//! - Application lifecycle (`App`, `AppConfig`, `AppState`)
//! - ECS facade (`World`, `WorldId`, `EntityHandle`, `EntityGuid`, `ComponentTypeId`)
//! - Deterministic stage scheduler (`Stage`, `SystemContext`, `SystemDescriptor`)
//! - Deferred command barrier (`CommandBuffer`)
//! - Bounded event bus (`EventBus`, `EventEnvelope`)
//! - Typed resource storage (`ResourceRegistry`)
//! - Capability/provider service discovery (`ServiceRegistry`, `ServiceDescriptor`)
//! - Topological module lifecycle (`ModuleRegistry`, `ModuleDescriptor`, `Module`)
//! - Runtime reflection schemas (`TypeRegistry`, `ComponentSchema`, `FieldDescriptor`)
//! - Structured diagnostics (`Diagnostics`, `LogLevel`)
//! - Metrics and span profiling (`MetricsRegistry`, `Profiler`)
//! - Runtime introspection of reflected types (`App.introspection`)
//! - Versioned C ABI host (`abi`)
//!
//! Architectural invariant: `src/core/` never imports optional packages (window, graphics,
//! UI, scripting, assets, or editor). All optional capabilities depend on this SDK.

pub const app = @import("core/app.zig");
pub const world = @import("core/world.zig");
pub const relationships = @import("core/relationships.zig");
/// Type-derived scheduler access identifiers for components and resources.
pub const access = @import("core/access.zig");
pub const scheduler = @import("core/scheduler.zig");
/// Run condition combinators (`all`, `any`, `not`, `xor`) and common conditions for `SystemDescriptor.run_if`.
pub const conditions = @import("core/schedule/conditions.zig");
/// Typed system parameters (`Res`, `ResMut`, `Query`, `Commands`) for `App.addTypedSystem`.
pub const system_params = @import("core/system_params.zig");
/// Read-only schedule graph inspection; see `App.scheduleSnapshot`.
pub const schedule_inspect = @import("core/schedule_inspect.zig");
/// Copied schedule graph and counters of one stage, returned by `App.scheduleSnapshot`.
pub const ScheduleSnapshot = schedule_inspect.ScheduleSnapshot;
/// Custom schedule identity and registry: ids, descriptors and ordering edges (A04).
pub const schedule_registry = @import("core/schedule/registry.zig");
/// Compiled frame plan of automatic schedules (A04).
pub const schedule_plan = @import("core/schedule/plan.zig");
/// Stable in-process schedule identifier. Stage values map to reserved ids; see `App.registerSchedule`.
pub const ScheduleId = schedule_registry.ScheduleId;
/// Registration request for a custom schedule passed to `App.registerSchedule`.
pub const ScheduleDescriptor = schedule_registry.ScheduleDescriptor;
/// `manual` (runs through `App.runSchedule`) or `automatic` (placed in the frame plan).
pub const ScheduleExecution = schedule_registry.ScheduleExecution;
/// `frame` (once per frame) or `fixed` (once per fixed tick) timing of an automatic schedule.
pub const ScheduleDomain = schedule_registry.ScheduleDomain;
/// Compiled order of the frame pipeline; see `Scheduler.framePlan`.
pub const SchedulePlan = schedule_plan.SchedulePlan;
/// Options of `App.runSchedule`, mainly the delta time of a manual run.
pub const ScheduleRunOptions = app.ScheduleRunOptions;
/// Counts returned by owner-scoped schedule removal (`Scheduler.removeSchedulesByOwner`).
pub const ScheduleOwnerRemoval = scheduler.OwnerRemoval;
/// Minimal isolated child containers owned by an `App` (A04.3). See `App.createSubApp`.
pub const sub_app = @import("core/sub_app.zig");
/// Stable handle of a child `SubApp`; stale after `App.removeSubApp`.
pub const SubAppId = sub_app.SubAppId;
/// Configuration passed to `App.createSubApp`.
pub const SubAppOptions = sub_app.SubAppOptions;
/// Execution policy of a child `SubApp`, fixed at creation: `manual` (host ticks) or `fixed_with_parent` (parent fixed steps).
pub const SubAppRunMode = sub_app.SubAppRunMode;
/// Read-only parent view handed to a `SubAppExtractor`.
pub const SubAppParentView = sub_app.ParentView;
/// Copies parent data into a child through staged commands; see `App.setSubAppExtractor`.
pub const SubAppExtractor = sub_app.Extractor;
/// One isolated child container with its own world, resources and scheduler.
pub const SubApp = sub_app.SubApp;
/// Stable handle to read-only metadata a child `SubApp` may attach; stale after `App.removeSharedMetadata`.
pub const SubAppSharedMetadataId = sub_app.SharedMetadataId;
/// How a leased parent resource reaches its child: `read_only_snapshot` or `handoff`. See `App.leaseResourceToSubApp`.
pub const SubAppSyncPolicy = sub_app.SubAppSyncPolicy;
/// Stable handle to a resource lease that a parent holds for a child; stale after `App.releaseSubAppLease`.
pub const SubAppLeaseId = sub_app.SubAppLeaseId;
pub const commands = @import("core/commands.zig");
pub const events = @import("core/events.zig");
pub const observers = @import("core/observers.zig");
pub const tasks = @import("core/tasks.zig");
pub const resources = @import("core/resources.zig");
pub const service_registry = @import("core/service_registry.zig");
pub const module_registry = @import("core/module_registry.zig");
pub const reflection = @import("core/reflection.zig");
pub const diagnostics = @import("core/diagnostics.zig");
/// Named runtime metrics with bounded history, and an allocator wrapper that counts memory.
pub const metrics = @import("core/metrics.zig");
/// Span recording, the scheduler and frame probe, and trace export.
pub const profiling = @import("core/profiling.zig");
/// Reflected components and resources by name, for inspectors and remote tools.
pub const introspection = @import("core/introspection.zig");
pub const time = @import("core/time.zig");
pub const curves = @import("core/curves.zig");
pub const spatial = @import("core/spatial.zig");
pub const animation = @import("core/animation.zig");
pub const abi = @import("core/abi.zig");
/// Allocate an owner for a dynamically loaded runtime integration.
pub const allocateRuntimeOwner = @import("core/runtime_owner.zig").allocate;

pub const App = app.App;
pub const AppConfig = app.AppConfig;
/// Work that runs before every frame, outside the schedule.
pub const FrameBoundaryHook = app.FrameBoundaryHook;
pub const AppState = app.AppState;

pub const World = world.World;
/// Read-only runtime query; see `World.dynamicQuery`.
pub const DynamicQuery = world.DynamicQuery;
/// Shared visibility gate for entities staged before atomic region activation.
pub const VisibilityGate = world.VisibilityGate;
/// Marker component that hides an entity from default queries; see `World.registerDisablingComponent`.
pub const Disabled = world.Disabled;
pub const WorldId = world.WorldId;
pub const EntityHandle = world.EntityHandle;
pub const EntityGuid = world.EntityGuid;
pub const ComponentTypeId = world.ComponentTypeId;
pub const RelationshipSet = relationships.RelationshipSet;

// Generic entity cloning (A03.3): plan, rules, result and the external-reference policy shared with relationships.
pub const entity_clone = @import("core/entity_clone.zig");
pub const EntityClonePlan = entity_clone.EntityClonePlan;
pub const CloneResult = entity_clone.CloneResult;
pub const ComponentClone = entity_clone.ComponentClone;
pub const ComponentRule = entity_clone.ComponentRule;
pub const EntityRemap = relationships.EntityRemap;
pub const ExternalRefPolicy = relationships.ExternalRefPolicy;

pub const Stage = scheduler.Stage;
pub const SystemContext = scheduler.SystemContext;
pub const SystemDescriptor = scheduler.SystemDescriptor;
pub const RunConditionFn = scheduler.RunConditionFn;
/// Decides what a system error does to the frame; see `AppConfig.system_error_handler`.
pub const SystemErrorHandler = scheduler.SystemErrorHandler;
pub const SystemErrorAction = scheduler.SystemErrorAction;
pub const SystemFailure = scheduler.SystemFailure;
pub const Time = time.Time;
pub const Clock = time.Clock;
pub const ClockRegistry = time.ClockRegistry;
pub const Timer = time.Timer;
pub const TimerMode = time.TimerMode;
pub const Stopwatch = time.Stopwatch;
pub const Ease = curves.Ease;
pub const AnimationClip = animation.AnimationClip;
pub const AnimationPlayer = animation.AnimationPlayer;
pub const Skeleton = animation.Skeleton;
pub const Transform = animation.Transform;

pub const CommandBuffer = commands.CommandBuffer;
pub const DelayedCommands = commands.DelayedCommands;
/// Clock selected by `DelayedCommands.clock` for time delays.
pub const DelayClock = commands.DelayClock;
pub const EventBus = events.EventBus;
pub const EventEnvelope = events.EventEnvelope;
pub const ObserverRegistry = observers.ObserverRegistry;
pub const ObserverContext = observers.ObserverContext;
pub const ObserverRuntimeContext = observers.ObserverRuntimeContext;
pub const ObserverId = observers.ObserverId;
pub const ObserverFn = observers.ObserverFn;
pub const MessageQueue = observers.MessageQueue;
pub const MessageOverflowPolicy = observers.MessageOverflowPolicy;
pub const MessageReaderStart = observers.MessageReaderStart;
pub const MessagePublishResult = observers.MessagePublishResult;
pub const TaskPool = tasks.TaskPool;
pub const TaskHandle = tasks.TaskHandle;
pub const TaskGroup = tasks.TaskGroup;
pub const TaskClass = tasks.TaskClass;
pub const TaskPriority = tasks.TaskPriority;
pub const TaskState = tasks.TaskState;
pub const CancellationToken = tasks.CancellationToken;
pub const ResourceRegistry = resources.ResourceRegistry;
pub const ServiceRegistry = service_registry.ServiceRegistry;
pub const ServiceDescriptor = service_registry.ServiceDescriptor;
pub const ModuleRegistry = module_registry.ModuleRegistry;
pub const ModuleDescriptor = module_registry.ModuleDescriptor;
pub const Module = module_registry.Module;
pub const TypeRegistry = reflection.TypeRegistry;
pub const ComponentSchema = reflection.ComponentSchema;
pub const FieldDescriptor = reflection.FieldDescriptor;
pub const ReflectValue = reflection.ReflectValue;
pub const Diagnostics = diagnostics.Diagnostics;
pub const LogLevel = diagnostics.LogLevel;
/// Store of named metrics that the engine, packages and plugins publish to; see `App.ensureMetrics`.
pub const MetricsRegistry = metrics.MetricsRegistry;
/// Stable handle of a registered metric.
pub const MetricId = metrics.MetricId;
/// Registration request of a metric.
pub const MetricDescriptor = metrics.MetricDescriptor;
/// Allocator wrapper that counts live bytes, peak bytes and operations.
pub const TrackingAllocator = metrics.TrackingAllocator;
/// Ring of recorded frames and spans.
pub const Profiler = profiling.Profiler;
/// Observer of frames, schedules and systems, installed in `Scheduler.probe`.
pub const Probe = profiling.Probe;
