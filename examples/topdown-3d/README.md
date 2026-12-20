# 3D Top-Down Survival Game Example (`examples/topdown-3d`)

A complete, modular 3D isometric/top-down survival game built on `@import("zengy")`. It demonstrates one clean way to organize a larger Zig game by separating **data definitions** (`JSON` + `TOML`), **pure headless gameplay modules** (`src/sim/`), and the **3D presentation shell** (`src/main.zig`).

## Code Organization

```text
topdown-3d/
├── build.zig                    # Targets: `run`, `test`, `smoke`, `headless`, `dist`
├── build.zig.zon                # Declares the `zengy` SDK dependency
├── data/                        # External content (no Zig recompilation needed to edit)
│   ├── items.json               # Item catalog parsed with Zig's native `std.json`
│   ├── recipes.toml             # Crafting recipes parsed with `toml_format.TomlService`
│   └── worlds/
│       ├── outpost.toml         # Daytime sector layout, loot, walls, and hostiles
│       └── night_sector.toml    # Nighttime sector layout
├── scripts/
│   └── rules.rules              # Optional rule overrides loaded via `ScriptingHost`
└── src/
    ├── sim/                     # Pure headless simulation (imports `engine`, zero GPU/window)
    │   ├── data_loader.zig      # Ready-to-reuse JSON + TOML loaders
    │   ├── survival.zig         # WorldClock (day/night cycle), hunger, thirst, bleeding
    │   ├── inventory.zig        # Backpack weight/slots, item consumption, crafting, slot ops
    │   └── world.zig            # Wall collisions, dash noise events, AI, loot, drops, extraction
    ├── ui/                      # Retained 2D HUD & backpack UI (`ui_core`, `ui_widgets`, `ui_plume`)
    │   └── hud_ui.zig           # Survival bars, clickable hotbar, and drag-and-drop inventory grid
    ├── tests.zig                # Headless UI test root importing `src/ui/hud_ui.zig`
    └── main.zig                 # 3D camera, wall occlusion fade, 2D/3D UI composition, input loop
```

### Key Architectural Takeaways

1. **Both JSON and TOML are ready to use**: `src/sim/data_loader.zig` shows `std.json.parseFromSlice` for structured item catalogs (`data/items.json`) alongside `toml_format.TomlService` for human-edited maps and recipes (`data/worlds/*.toml`, `data/recipes.toml`).
2. **Mechanics vs. Content**: `src/sim/inventory.zig` implements generic crafting and consumption rules once, while the actual items and recipes live in `data/`.
3. **Headless-First Testing**: Every module inside `src/sim/` and `src/ui/` has unit tests that run in milliseconds via `zig build test` without opening a window or GPU context.
4. **2D Plume UI + World-Space Drag-and-Drop**: `src/ui/hud_ui.zig` layers a Survival HUD pane (HP/Hunger/Thirst/Stamina bars), a clickable bottom hotbar (`WidgetManager`), and a toggleable 12-slot Backpack Inventory (`ui_core.drag_drop.DragDropState`) over the 3D scene—supporting dragging items between slots to move/swap/merge stacks, dragging consumables directly onto the **3D survivor** to use them, and dragging any item onto **anywhere else on the 3D screen** to drop a pickup onto the ground under the cursor.

## Commands

Run from this directory:

```sh
zig build test
zig build headless
zig build smoke
zig build run
zig build run -- data/worlds/night_sector.toml
zig build dist
```

Or from the repository root:

```sh
zig build run-topdown-3d -Dzengy-profile=desktop
zig build run-topdown-3d -Dzengy-profile=desktop -- data/worlds/night_sector.toml
zig build test-topdown-3d
```

Controls:
- **Move / Dash**: `WASD` or Arrow keys to move, `Space` to dash (emits a noise pulse that alerts hostiles).
- **Quick Actions / UI Hotbar**: `E` to eat/drink, `H` to heal with a bandage/medkit, `C` to craft a bandage from 2 scrap cloth, `V` to toggle isometric/perspective camera, `I` to toggle the Backpack panel, `R` to reset, `Esc` to cancel an active drag or quit.
- **Drag-and-Drop Inventory**: Click and drag any backpack slot onto another slot (move/swap/merge), directly onto the **survivor in 3D** (consumes food, drink, or medical items), or **anywhere else over the 3D map** (drops 1 unit onto the floor at that spot).
