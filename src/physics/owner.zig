//! Owner id shared by every registration and component value that the physics module writes.
//!
//! It lives in its own file so the module wiring and the ECS systems can both name it without an import cycle.

/// Owner ID used when registering physics services, components, and systems. The same id is stamped on
/// `scene.incremental.PresentationTransform3D` values that physics writes, so unloading the module releases
/// them together with its other registrations.
pub const MODULE_OWNER_ID: u64 = 2012;
