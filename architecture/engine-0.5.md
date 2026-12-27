# Engine additions in 0.5

ECS, scheduler, scene, camera, 2D, texture and UI features added in 0.5 that applications can use.
Each section names the tests that cover it.

## Batches and change detection

`World.despawnMany` and `World.despawnAll(spec)` remove a list of entities, or every entity that matches a query, and
plan the batch once. `Commands.despawnMany` and `CommandBuffer.despawnAll` are the deferred forms. Leaving a state
despawns its scoped entities this way.

A tracked component pool keeps the latest tick at which one of its components was added or changed. A query with an
`.added` or `.changed` term returns at once when nothing in the pool happened since the system last ran.

Components can exclude each other. All types that declare the same marker belong to one group, and adding one removes
the member that the entity already has:

```zig
const Movement = struct {};
const Walking = struct { pub const exclusive_group = Movement; };
const Flying = struct { pub const exclusive_group = Movement; };
```

Two members in one spawn or one bundle fail with `error.ExclusiveComponentConflict`.
Tests: `src/core/tests/world_batch_tests.zig`.

## System failures

A system that returns an error stops the frame, as before, and the failure is now written to the diagnostics with the
schedule and the system. `SystemContext.addErrorContext` and `SystemContext.fail` attach text to it.
`AppConfig.system_error_handler` decides what happens next: `.propagate`, `.skip` for this run, or `.disable` for good.
`SystemErrorHandler.log_and_skip` and `.log_and_disable` are ready to use. A Zig panic cannot be caught.

`AppConfig.system_order_seed` runs systems without an ordering constraint in a random order that the seed repeats. Use
it in tests to find constraints that are missing. Tests: `src/core/tests/system_failure_tests.zig`.

## Scene readiness

`announceReady` of a composition or glTF `SceneInstance` gives each spawned entity the `scene.Ready` component and
triggers `scene.EntityReady`, children before their parents. Tests: `src/scene/tests/ready_tests.zig`.

## Orbit camera

`camera.OrbitCamera` turns, pans and zooms a camera around a point, for perspective and orthographic projections. The
wheel keeps the point under the pointer in place. `frame` fits a sphere into the view, and `look` selects one of the
standard views. Press `3` in `visual-camera` to try it. Tests: `src/renderer/camera/tests/camera_tests.zig`.

## 2D materials

`Sprite` has `material_id`, `material_params` and `material_tint`. `Renderer2D.registerMaterialExtension` makes a
material out of a WGSL function that receives the color of the default material:

```wgsl
fn extend_fragment(color: vec4<f32>, in: VsOut) -> vec4<f32> {
    return vec4<f32>(color.rgb * material.tint.rgb, color.a);
}
```

`material.params` and `material.tint` hold the values of the sprite. An optional
`extend_vertex(in: VsIn) -> vec2<f32>` moves the vertices. `visual-2d` shows a striped sprite.
Tests: `src/renderer/render_2d/tests/render_2d_tests.zig` and the GPU suite.

## Compressed textures

`TextureFormat` has the BC, ETC2 and ASTC formats. A device samples them only with the matching feature, which
`Features.supportsTexture` tells.

- `graphics.createTextureFromImage` uploads a KTX2, DDS, PNG or JPEG file. KTX2 levels can be stored plain or with
  Zstandard or zlib. KTX2 and DDS files can hold arrays, cube maps and volumes.
- Basis Universal files (ETC1S and UASTC) become BC1 or BC7 when the device has BC, else RGBA8. They are decoded on the
  CPU while loading. `texture_data.parse` takes the target as an option.
- `graphics.texture_data.compress` builds a BC1, BC3, BC4, BC5 or BC7 texture with its mips from RGBA8 pixels. Color
  mips are averaged in linear light, and mips of normal maps stay normalized. `encodeKtx2` writes the result.
- `graphics.texture_processor.processor` does this when assets are cooked.
- glTF textures can use KTX2 and DDS images. The PNG or JPEG image of a texture wins when it has both.

A device without the format gets a decompressed copy, which `graphics.block_codec` makes for every compressed
`TextureFormat`. BC6H becomes `rgba16_float` and the others RGBA8. Volumes are always decompressed.

A cube map, array or volume works in custom materials and compute passes: set `BindingDesc.texture_dimension` to match
the WGSL type. Sprites, UI images and the built-in material slots take 2D textures and show their fallback for the
others. HDR colors in ASTC, UASTC HDR, Basis Universal video and incomplete cube maps are not read.
The caller picks the color space with `srgb`: true for color, false for data.
Tests: `src/renderer/gpu/texture_data.zig`, `block_codec.zig`, `basis.zig`, `tests/texture_processor_tests.zig` and the
GPU suite, which compares the CPU decoders with the device.

## Assets as entities

`assets.entities.install(app)` gives each loaded asset an entity with an `AssetEntity` component: handle, version, load
state, GPU state and type. Systems query it, filter it with `.added` and `.changed`, and attach their own components.
The entity follows reloads and is despawned when the asset is unloaded. `AssetEntities.entityOf` finds it by handle.

Handles do not change, and the service still owns the assets: despawning the entity unloads nothing. The mirror is opt-in.
`AssetService.iterator` and `infoOf` give the same data without a World.
Tests: `src/assets/tests/asset_entity_tests.zig`.

## UI

- `SizeSpec` has `em`, a multiple of the font size of the node, and `rem`, a multiple of `UiTree.root_font_px`.
  `UiStyle.font_size_rem` sizes a font the same way. `UiTree.setRootFontSize` changes the base. Theme files accept
  `"2em"` and `"1.5rem"`.
- `PositionMode.fixed` places a node in the viewport. The node keeps its parent, which passes on visibility and
  opacity, but not scrolling, transform or clipping.
- `corner_radii_y` makes corners elliptical. The border of a rounded box now keeps the width of each side; before, the
  widest side set the width of every corner.
- Rich text draws textures with `[image=ID]` or `[image=ID WIDTHxHEIGHT]`, and holds child nodes with `[node=id]` when
  their position is `.in_text`. A line grows to its highest item. With `text_overflow = .wrap`, lines
  also break between words, and next to images, icons and nodes.
- `overlays.setMenuContent` builds the entries of a Plume menu each time it opens and drops them after it closes.
  `PopupContent` does the same for any popover.

Tests: `src/ui/tests/ui_framework_tests.zig` and `src/ui/plume/tests/plume_regression_tests.zig`.

## Migration

- A `switch` over `SizeSpec`, `PositionMode`, `RichTextSpan` or `TextureFormat` must handle the new values.
- A renderer that binds a texture as `texture_2d` must use `TextureStore.get2d`, since `get` also returns the new shapes.
- `TextureFormat.bytesPerTexel` is 0 for block formats. Use `bytesPerBlock`, `rowBytes` or `imageByteSize`.
- A label or button with rich text of several lines now grows to the height of its text when its height is automatic.
