//! Minimal community module that requires the gameplay package at runtime and compile time.

const engine = @import("engine");
const gameplay = @import("arch_gameplay");

/// Re-exported gameplay component proves this package compiles against the consumer's shared module.
pub const Health = gameplay.Health;

fn build(_: *anyopaque) !void {}

/// Returns a module whose capability requirement is resolved by the consumer's ModuleRegistry.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "arch.navigation",
            .version = "0.1.0",
            .provides_capabilities = &.{"arch.navigation/1"},
            .required_capabilities = &.{"arch.gameplay/1"},
        },
        .build = build,
    };
}
