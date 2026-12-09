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
/// Typed system parameters (`Res`, `ResMut`, `Query`, `Commands`) for `App.addTypedSystem`.
pub const system_params = @import("core/system_params.zig");
/// Read-only schedule graph inspection; see `App.scheduleSnapshot`.
pub const schedule_inspect = @import("core/schedule_inspect.zig");
/// Copied schedule graph and counters of one stage, returned by `App.scheduleSnapshot`.
pub const ScheduleSnapshot = schedule_inspect.ScheduleSnapshot;
pub const commands = @import("core/commands.zig");
pub const events = @import("core/events.zig");
pub const observers = @import("core/observers.zig");
pub const tasks = @import("core/tasks.zig");
pub const resources = @import("core/resources.zig");
pub const service_registry = @import("core/service_registry.zig");
pub const module_registry = @import("core/module_registry.zig");
pub const reflection = @import("core/reflection.zig");
pub const diagnostics = @import("core/diagnostics.zig");
pub const time = @import("core/time.zig");
pub const curves = @import("core/curves.zig");
pub const spatial = @import("core/spatial.zig");
pub const animation = @import("core/animation.zig");
pub const abi = @import("core/abi.zig");

pub const App = app.App;
pub const AppConfig = app.AppConfig;
pub const AppState = app.AppState;

pub const World = world.World;
/// Shared visibility gate for entities staged before atomic region activation.
pub const VisibilityGate = world.VisibilityGate;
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
