//! Scene composition (A06): one canonical intermediate representation for scenes, built from Zig
//! code today and from ZSN text later. Every source produces a `Definition`, which is validated
//! against a `Catalog`, fingerprinted, and lowered into a World with `instantiate`.
//!
//! ```zig
//! var builder = try composition.Builder.init(allocator, "Enemy");
//! defer builder.deinit();
//! const root = try builder.entity("enemy", null);
//! try builder.component(root, Health{ .current = 100, .maximum = 100 });
//! var definition = try builder.finish();
//! defer definition.deinit();
//! var instance = try composition.instantiate(allocator, &world, &relations, &catalog, &definition);
//! defer instance.deinit();
//! ```
//!
//! Ownership: `Builder.finish` and `variant` return a `Definition` that owns its memory; `deinit`
//! releases it. `instantiate` returns a `SceneInstance` that owns only bookkeeping. Its entities
//! stay in the World until `SceneInstance.despawn`. The World and the relation registry must
//! outlive every instance. Lowering is single-threaded and must run on the World's owner thread.
//!
//! Textual ZSN input is parsed by `zsn` (A06.4) into the same `Definition`. Loading, template
//! instancing and live patch are not implemented yet (A06.5). `Definition.template_refs` is recorded
//! and fingerprinted, but lowering rejects it with `error.UnresolvedTemplate`.

const std = @import("std");
const definition = @import("definition.zig");
const builder_mod = @import("builder.zig");
const patch_mod = @import("patch.zig");
const binding = @import("binding.zig");
const validate = @import("validate.zig");
const instance = @import("instance.zig");

/// Canonical scene definition: nodes, components, relations, URIs, and the scene name.
pub const Definition = definition.Definition;
/// Stable authored id of a node, unique within one definition.
pub const NodeId = definition.NodeId;
/// One scene node with its hierarchy parent and reflected components.
pub const Node = definition.Node;
/// One reflected component value on a node.
pub const Component = definition.Component;
/// One directed relation edge between two nodes.
pub const Relation = definition.Relation;
/// Namespaced, versioned identity of a component or relation kind.
pub const TypeRef = definition.TypeRef;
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

/// One granular change applied by `variant`.
pub const Patch = patch_mod.Patch;
/// Input of `variant`.
pub const VariantOptions = patch_mod.VariantOptions;

/// Set of component and relation kinds a scene may name.
pub const Catalog = binding.Catalog;
/// Binding of one native component type. Build it with `componentBinding`.
pub const ComponentBinding = binding.ComponentBinding;
/// Binding of one relationship kind. Build it with `relationBinding`.
pub const RelationBinding = binding.RelationBinding;
/// Builds the binding of a native component type `T`.
pub const componentBinding = binding.componentBinding;
/// Builds the binding of a relationship type `T` under an IR identity.
pub const relationBinding = binding.relationBinding;

/// Optional detail for a failed validation.
pub const Diagnostic = validate.Diagnostic;
/// Entities created by one `instantiate` call, addressable by authored id.
pub const SceneInstance = instance.SceneInstance;
/// Textual ZSN parser (A06.4): `zsn.parse` returns the same canonical `Definition` as `Builder.finish`.
pub const zsn = @import("zsn.zig");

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

/// Returns a new definition: `base` with `options.patches` applied in order. `base` is unchanged,
/// and the caller owns the result. Errors: patch errors, structural errors, `OutOfMemory`.
pub fn variant(allocator: std.mem.Allocator, base: *const Definition, options: VariantOptions) Error!Definition {
    return patch_mod.variant(allocator, base, options);
}

/// Returns a copy of `base` with every component value in canonical form (absent defaults filled).
/// Use it before comparing a hand-written or parsed definition with a builder's output by fingerprint.
/// Errors: `UnknownComponentType`, `InvalidComponentValue`, structural errors, `OutOfMemory`.
pub fn canonicalize(allocator: std.mem.Allocator, base: *const Definition, catalog: *const Catalog) Error!Definition {
    return patch_mod.canonicalize(allocator, base, catalog);
}

/// Lowers a definition into `world`, spawning its nodes and connecting its relations. On any error
/// the World's entity count is restored. The result owns bookkeeping only (see `SceneInstance`).
pub const instantiate = instance.instantiate;
