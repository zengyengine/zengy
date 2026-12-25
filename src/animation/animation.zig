//! Agnostic ECS Animation Domain (`official.animation`, `engine.animation/1`).
//!
//! Provides `TargetId`-addressed `AnimationClip`s, `AnimationPlayer` / `AnimationTarget`
//! ECS components, multi-clip weighted blending, and `.frame` / `.fixed` playback clocks.

pub const clip = @import("clip.zig");
pub const player = @import("player.zig");
pub const systems = @import("systems.zig");
pub const mod = @import("module.zig");
pub const parameters = @import("parameters.zig");
pub const pose = @import("pose.zig");
pub const blend_space = @import("blend_space.zig");
pub const state_machine = @import("state_machine.zig");
pub const layers = @import("layers.zig");
pub const root_motion = @import("root_motion.zig");
pub const attachments = @import("attachments.zig");
pub const ik = @import("ik.zig");
pub const assets = @import("assets.zig");
pub const assets_pkg = @import("assets");

pub const MODULE_OWNER_ID = mod.MODULE_OWNER_ID;
pub const module = mod.module;

pub const TargetId = clip.TargetId;
pub const targetIdFromPath = clip.targetIdFromPath;
pub const targetIdFromName = clip.targetIdFromName;
pub const Interpolation = clip.Interpolation;
pub const TrackPath = clip.TrackPath;
pub const Curve = clip.Curve;
pub const Track = clip.Track;
pub const ClipEvent = clip.ClipEvent;
pub const TargetSample = clip.TargetSample;
pub const AnimationClip = clip.AnimationClip;

pub const PlaybackMode = player.PlaybackMode;
pub const AnimationClock = player.AnimationClock;
pub const ActiveAnimation = player.ActiveAnimation;
pub const AnimationPlayer = player.AnimationPlayer;
pub const AnimationTarget = player.AnimationTarget;
/// How an `AnimationPlayer` combines active clip weights (relative or accumulated on the rest pose).
pub const AnimationBlendMode = player.AnimationBlendMode;
/// Rest local pose of an animated node, used by `AnimationBlendMode.from_rest` players.
pub const AnimationRestPose = player.AnimationRestPose;
pub const MorphWeights = player.MorphWeights;
pub const AnimationTransitions = player.AnimationTransitions;
pub const AnimationMask = player.AnimationMask;
pub const AnimationGraphNode = player.AnimationGraphNode;
pub const AnimationGraph = player.AnimationGraph;

pub const AnimationService = systems.AnimationService;
pub const LoadedControllerAsset = systems.LoadedControllerAsset;
pub const AnimationEventPayload = systems.AnimationEventPayload;
pub const GraphStateTransitionEventPayload = systems.GraphStateTransitionEventPayload;
pub const GraphClipMarkerEventPayload = systems.GraphClipMarkerEventPayload;
pub const GraphSignalEventPayload = systems.GraphSignalEventPayload;
pub const evaluateGraphNode = systems.evaluateGraphNode;
pub const registerWithAssetService = systems.registerWithAssetService;
/// Registers the graph node implementations used by the built-in animation module.
pub const registerBuiltinGraphNodes = systems.registerBuiltinGraphNodes;
/// Registers a custom graph node owned by the active plugin in `app` with automatic unload revocation.
pub const registerPluginGraphNode = systems.registerPluginGraphNode;
pub const animatorAdvanceSystem = systems.animatorAdvanceSystem;
pub const animatorApplySystem = systems.animatorApplySystem;
pub const SetAdvance = systems.SetAdvance;
pub const SetApply = systems.SetApply;

pub const ParamType = parameters.ParamType;
pub const ParamValue = parameters.ParamValue;
pub const ParameterDef = parameters.ParameterDef;
pub const ParameterSet = parameters.ParameterSet;

pub const BonePose = pose.BonePose;
pub const slerpShortestPath = pose.slerpShortestPath;
pub const blendPose = pose.blendPose;
pub const addPose = pose.addPose;
pub const PoseBuffer = pose.PoseBuffer;

pub const Sample1D = blend_space.Sample1D;
pub const BlendResult1D = blend_space.BlendResult1D;
pub const BlendSpace1D = blend_space.BlendSpace1D;
pub const Sample2D = blend_space.Sample2D;
pub const WeightedClip = blend_space.WeightedClip;
pub const BlendResult2D = blend_space.BlendResult2D;
pub const BlendSpace2D = blend_space.BlendSpace2D;

pub const ConditionOp = state_machine.ConditionOp;
pub const ConditionMode = state_machine.ConditionMode;
pub const TransitionCondition = state_machine.TransitionCondition;
pub const TransitionMode = state_machine.TransitionMode;
pub const StateTransition = state_machine.StateTransition;
pub const StateKind = state_machine.StateKind;
pub const AnimationState = state_machine.AnimationState;
pub const AnimationStateMachine = state_machine.AnimationStateMachine;
pub const EventInterval = state_machine.EventInterval;
pub const StepResult = state_machine.StepResult;
pub const StateMachineRuntime = state_machine.StateMachineRuntime;

pub const LayerBlendMode = layers.LayerBlendMode;
pub const AnimationLayer = layers.AnimationLayer;

pub const RootMotionDelta = root_motion.RootMotionDelta;
pub const RootMotionExtractor = root_motion.RootMotionExtractor;

pub const BoneAttachment = attachments.BoneAttachment;
pub const syncBoneAttachmentsSystem = attachments.syncBoneAttachmentsSystem;

pub const LookAtConstraint = ik.LookAtConstraint;
pub const solveLookAt = ik.solveLookAt;
pub const TwoBoneIKResult = ik.TwoBoneIKResult;
pub const TwoBoneIK = ik.TwoBoneIK;
pub const solveTwoBone = ik.solveTwoBone;
pub const IKRig = ik.IKRig;
pub const LookAtConstraintComponent = ik.LookAtConstraintComponent;
pub const TwoBoneIKConstraint = ik.TwoBoneIKConstraint;
pub const applyIKSystem = ik.applyIKSystem;

pub const ControllerValidationError = assets.ControllerValidationError;
pub const AnimationControllerAsset = assets.AnimationControllerAsset;
pub const Animator = assets.Animator;
/// Stable handle of a per-Animator graph instance registered with `AnimationService`.
pub const GraphHandle = systems.GraphHandle;
/// Why an Animator's graph was skipped; returned by `AnimationService.graphFailure`.
pub const GraphFailure = systems.GraphFailure;

// Extensible animation graph framework (A08): graph asset, registry, compiler, evaluator and instance.
/// Shared pin, parameter and limit types of the animation graph framework.
pub const graph = @import("graph/graph.zig");
/// Graph asset description and its builder.
pub const graph_asset = @import("graph/asset.zig");
/// Node descriptors and the node type registry.
pub const node_registry = @import("graph/node_registry.zig");
/// Graph validation and compilation into a deterministic plan.
pub const graph_compiler = @import("graph/compiler.zig");
/// Plan evaluator with reusable slot storage.
pub const graph_evaluator = @import("graph/evaluator.zig");
/// Per-instance graph state with clip asset leases.
pub const graph_instance = @import("graph/instance.zig");
/// Built-in node types.
pub const graph_builtins = @import("graph/builtins.zig");

/// Immutable graph description; owns its memory and is freed with `deinit`.
pub const AnimationGraphAsset = graph_asset.AnimationGraphAsset;
/// Builds an `AnimationGraphAsset` from nodes, edges and an output name.
pub const GraphBuilder = graph_asset.GraphBuilder;
/// Declares one node type: identity, pins, parameters and evaluate callback.
pub const NodeDescriptor = node_registry.NodeDescriptor;
/// Shared revocation token for graph callbacks from an unloadable owner generation.
pub const NodeLifetime = node_registry.NodeLifetime;
/// Registry of node types keyed by `NodeDescriptor.id`.
pub const NodeRegistry = node_registry.NodeRegistry;
/// Flat, owned evaluation plan produced by `compileGraph`.
pub const CompiledPlan = graph_compiler.CompiledPlan;
/// Validates an asset against a registry and produces a `CompiledPlan`.
pub const compileGraph = graph_compiler.compileGraph;
/// Evaluates a `CompiledPlan` over reusable slot storage.
pub const GraphEvaluator = graph_evaluator.Evaluator;
/// Runtime state of one compiled graph, holding clip asset leases.
pub const GraphInstance = graph_instance.GraphInstance;
/// Graph and `Animator` bridge: borrowed Animator pose source and caller-owned output pose (A08.3).
pub const graph_animator = @import("graph/animator.zig");
/// Returns an `Animator`'s pose as a borrowed graph input; valid until the next Animator advance.
pub const animatorPoseSource = graph_animator.animatorPoseSource;
/// Writes a graph pose result into one bone of a caller-owned `PoseBuffer`.
pub const writeGraphBonePose = graph_animator.writeBonePose;
/// Evaluates a `GraphInstance` for an Animator pose and writes the result into one bone of a caller-owned output pose.
pub const evaluateGraphForAnimator = graph_animator.evaluateForAnimator;
/// Evaluates a skeleton-pose `GraphInstance` for an Animator pose and overwrites every bone of a caller-owned output pose.
pub const evaluateGraphSkeletonForAnimator = graph_animator.evaluateSkeletonForAnimator;
/// Evaluates a skeleton graph between Animator advance and apply, replacing the existing Animator runtime pose.
pub const evaluateGraphIntoAnimator = graph_animator.evaluateGraphIntoAnimator;
/// Creates a caller-owned output pose with the same bones as an Animator pose.
pub const initGraphOutputPose = graph_animator.initOutputPose;
/// Canonical text encoding of graph assets (A08.4): `write` and `read` are pure functions over bytes.
pub const graph_format = @import("graph/format.zig");
