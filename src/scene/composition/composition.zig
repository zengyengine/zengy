//! Scene composition (A06): one canonical intermediate representation for scenes, built from Zig
//! code today and from ZSN text later. Every source produces a `Definition`, which is validated
//! against a `Catalog`, fingerprinted, and lowered into a World with `load` (or `instantiate`).
//!
//! ```zig
//! var builder = try composition.Builder.init(allocator, "Enemy");
//! defer builder.deinit();
//! const root = try builder.entity("enemy", null);
//! try builder.component(root, Health{ .current = 100, .maximum = 100 });
//! var definition = try builder.finish();
//! defer definition.deinit();
//! var instance = try composition.load(allocator, .{
//!     .world = &world,
//!     .relations = &relations,
//!     .catalog = &catalog,
//!     .asset_scope = &scope, // needed only when a node instances a template
//! }, &definition);
//! defer instance.deinit();
//! ```
//!
//! Ownership: `Builder.finish` and `variant` return a `Definition` that owns its memory; `deinit`
//! releases it. `loadAndPrepare` owns a canonical definition without changing the World; `commitPrepared`
//! consumes it on success and returns a live `SceneInstance`. `load` remains the immediate convenience path.
//! An instance owns its definition copy and entity bookkeeping; `instance.deinit` releases that bookkeeping only,
//! while `instance.despawn` / `despawnInstance` removes its entities. The World, relation registry and asset scope
//! must outlive every prepared value and instance that borrows them.
//!
//! Textual ZSN input is parsed by `zsn` (A06.4) into the same `Definition` as the builder.
//!
//! Live patching: `SceneInstance.apply` runs a batch of `Patch` operations against the instance and
//! returns an `Undo` that reverts the batch. A batch is validated before the World changes. A failed
//! batch changes nothing, and the revision increases only on success.
//!
//! Reload (A06.5): `zsn_loader.register` makes `.zsn` files loadable through an `AssetService`, and
//! `SceneInstance.reload` moves a live instance to a new authored definition of the same scene. The reload keeps
//! local overrides, reports the conflicts it keeps, and fails without a change when it cannot apply the new definition.
//!
//! Automatic reload: `SceneWatcher` (`auto_reload.zig`) polls the asset service for changed files and reloads every
//! watched instance whose `.zsn` scene, or a document it includes, changed. The same override and conflict rules apply.

const std = @import("std");
const definition = @import("definition.zig");
const builder_mod = @import("builder.zig");
const patch_mod = @import("patch.zig");
const binding = @import("binding.zig");
const validate = @import("validate.zig");
const instance = @import("instance.zig");
const reload_mod = @import("reload.zig");

/// Canonical scene definition: nodes, components, relations, URIs, and the scene name.
pub const Definition = definition.Definition;
/// Stable authored id of a node, unique within one definition.
pub const NodeId = definition.NodeId;
/// One scene node with its hierarchy parent, reflected components and optional template use.
pub const Node = definition.Node;
/// One reflected component value on a node.
pub const Component = definition.Component;
/// One directed relation edge between two nodes.
pub const Relation = definition.Relation;
/// Namespaced, versioned identity of a component or relation kind.
pub const TypeRef = definition.TypeRef;
/// Instancing of a template as the entity of one node, with its asset slots.
pub const TemplateUse = definition.TemplateUse;
/// One named asset slot of a template, bound to a URI. Same shape as the A05 binding table entry.
pub const SlotBinding = definition.SlotBinding;
/// Asset or template URI, checked with `assets.reference.AssetRef`.
pub const AssetReference = definition.AssetReference;
/// Borrowed structural view of a definition.
pub const Structure = definition.Structure;
/// Canonical 256-bit digest of a definition.
pub const Fingerprint = definition.Fingerprint;
/// Every explicit failure of composition validation, building, patching and lowering.
pub const Error = definition.Error;
/// Maximum length of a node id, in bytes.
pub const max_node_id_len = definition.max_node_id_len;
/// Returns whether a string is a legal node id.
pub const isValidNodeId = definition.isValidNodeId;

/// Code-first builder that produces a canonical `Definition`.
pub const Builder = builder_mod.Builder;
/// Builder-local handle to a node. Valid only for the builder that issued it.
pub const NodeRef = builder_mod.NodeRef;
/// Options for `Builder.relation`.
pub const RelationOptions = builder_mod.RelationOptions;

/// One granular change applied by `variant` or `SceneInstance.apply`.
pub const Patch = patch_mod.Patch;
/// Input of `variant`.
pub const VariantOptions = patch_mod.VariantOptions;
/// Patches that revert one applied batch. Owned by the caller; released with `deinit`.
pub const Undo = patch_mod.Undo;
/// Identifies one relation edge by kind and ordered endpoints, for `Patch.remove_relation`.
pub const RelationKey = patch_mod.RelationKey;

/// Set of component, relation and template kinds a scene may name.
pub const Catalog = binding.Catalog;
/// Binding of one native component type. Build it with `componentBinding`.
pub const ComponentBinding = binding.ComponentBinding;
/// Binding of one relationship kind. Build it with `relationBinding`.
pub const RelationBinding = binding.RelationBinding;
/// Binding of one A05 asset template that nodes may instance by URI. Build it with `templateBinding`.
pub const TemplateBinding = binding.TemplateBinding;
/// Builds the binding of a native component type `T`.
pub const componentBinding = binding.componentBinding;
/// Builds the binding of a relationship type `T` under an IR identity.
pub const relationBinding = binding.relationBinding;
/// Builds the binding of an `AssetTemplate(T)` value under a scene URI.
pub const templateBinding = binding.templateBinding;

/// Optional detail for a failed validation.
pub const Diagnostic = validate.Diagnostic;
/// A lowered composition: its live definition, the entity of each node and the revision.
pub const SceneInstance = instance.SceneInstance;
/// A validated canonical definition awaiting the transactional World mutation performed by `commitPrepared`.
pub const PreparedScene = instance.PreparedScene;
/// Textual ZSN parser (A06.4): `zsn.parse` returns the same canonical `Definition` as `Builder.finish`.
pub const zsn = @import("zsn.zig");
/// Canonical ZSN writer (A06.4): `zsn_writer.writeAlloc` and `zsn_writer.writeBuffer` print a `Definition`
/// as ZSN version 1 text that `zsn.parse` reads back to the same fingerprint.
pub const zsn_writer = @import("zsn_writer.zig");
/// Everything a load or a patch takes from the caller: World, relation registry, catalog and asset scope.
pub const LoadContext = instance.LoadContext;
/// Options of `SceneInstance.apply`, such as the expected revision.
pub const ApplyOptions = instance.ApplyOptions;

/// Checks a definition's structure and its kinds, values and cardinalities against `catalog`.
/// The definition is not modified. Errors: every error in `Error`.
pub fn validateDefinition(
    allocator: std.mem.Allocator,
    def: *const Definition,
    catalog: *const Catalog,
    diagnostic: ?*Diagnostic,
) Error!void {
    return validate.checkDefinition(allocator, def.structure(), catalog, diagnostic);
}

/// Returns a new canonical definition: `base` with `options.patches` applied in order, and every component
/// value normalized through `options.catalog`, so its fingerprint equals that of the same scene parsed from
/// its ZSN text. `base` is unchanged, and the caller owns the result. Errors: patch errors, structural errors,
/// `InvalidComponentValue`, `OutOfMemory`.
pub fn variant(allocator: std.mem.Allocator, base: *const Definition, options: VariantOptions) Error!Definition {
    return patch_mod.variant(allocator, base, options);
}

/// Returns a copy of `base` with every component value in canonical form (absent defaults filled).
/// Use it before comparing a hand-written or parsed definition with a builder's output by fingerprint.
/// Errors: `UnknownComponentType`, `InvalidComponentValue`, structural errors, `OutOfMemory`.
pub fn canonicalize(allocator: std.mem.Allocator, base: *const Definition, catalog: *const Catalog) Error!Definition {
    return patch_mod.canonicalize(allocator, base, catalog);
}

/// Lowers a definition into the World described by `ctx`, spawning its nodes, instancing its templates and
/// connecting its relations. On any error the World's entity count and every lease are restored. The result
/// owns bookkeeping only (see `SceneInstance`).
pub const load = instance.load;

/// Validates and canonicalizes a definition without changing the World. Asset/template resolution and lease
/// acquisition occur when the returned `PreparedScene` is passed to `commitPrepared`.
pub const loadAndPrepare = instance.loadAndPrepare;
/// Transactionally lowers a `PreparedScene` and consumes it on success. On failure it remains available to retry.
pub const commitPrepared = instance.commitPrepared;
/// Despawns all entities and relation edges tracked by a `SceneInstance`; its bookkeeping remains caller-owned.
pub const despawnInstance = instance.despawnInstance;

/// Test seam of the rollback contract: `fail_step` makes the next rollback fail at a journal index, which must report
/// `error.RollbackFailed`. Exists only in test builds (see `scene.composition.instance`).
pub const test_rollback_seam = instance.test_rollback_seam;

/// Lowers a definition into `world` without an asset scope. A definition with a template node fails with
/// `error.UnresolvedTemplate`. Otherwise the same guarantees as `load`.
pub const instantiate = instance.instantiate;

/// Asset loader that makes `.zsn` files loadable through an `AssetService` (A06.5). See `zsn_loader.register`.
pub const zsn_loader = @import("zsn_loader.zig");
/// Reloads watched scene instances when their `.zsn` file or an included document changes (A06.5).
pub const SceneWatcher = auto_reload.SceneWatcher;
/// Options of `SceneWatcher.poll`.
pub const SceneWatchPollOptions = auto_reload.PollOptions;
/// What one `SceneWatcher.poll` did.
pub const SceneWatchPollResult = auto_reload.PollResult;
/// How `SceneWatcher.poll` checks asset sources before it looks at the watched scenes.
pub const SceneWatchSourcePolling = auto_reload.SourcePolling;
/// Automatic reload module; see `SceneWatcher`.
pub const auto_reload = @import("auto_reload.zig");
/// What a reload does with nodes that the new authored definition removes (A06.5).
pub const ReloadRemovePolicy = reload_mod.RemovePolicy;
/// Options of `SceneInstance.reload` (A06.5).
pub const ReloadOptions = reload_mod.Options;
/// Diagnoses of one reload: the changes it kept instead of applying (A06.5). Owns its strings; release it with `deinit`.
pub const ReloadReport = reload_mod.Report;
/// One change that a reload kept or refused, as stored in a `ReloadReport` (A06.5).
pub const ReloadConflict = reload_mod.Conflict;
/// Kind of a change that a reload kept or refused (A06.5).
pub const ReloadConflictKind = reload_mod.ConflictKind;
