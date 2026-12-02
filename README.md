# GatherRoutes

A **World of Warcraft: Forever** addon that turns your [GatherMate2](https://www.curseforge.com/wow/addons/gathermate2) node database into an efficient mining loop. It draws the loop on the world map and minimap, and a next-node arrow walks you around it.

> **Status: early / in development.**
> - The world map route has been confirmed working in game.
> - The minimap lines, arrow panel and settings page are new and not yet verified in game.
> - Mining only for now; herbs are planned.

## Features
- **Farm loops:** the planner finds the loops that give the most expected ores per minute.
  - **Why not every node:** GatherMate2's data lists spawn *points*, and only some of them hold a node at any time. So a route through every point in the zone wastes most of its riding.
  - **What you get:** the three best non-overlapping loops of the length you pick (short 3–5, medium 6–10 or long 10–16 minutes). Nearby spawn points become "side nodes" you only detour to when a node is up.
  - **Results:** on Forever's mining data, the best loop is typically 20–90% better than a whole-zone route.
  - **Choosing:** the loops are numbered on the world map. You pick, because crowding, elites and terrain aren't in the data.
- **Learns from your runs:** every node you mine, and every spot detection finds empty, is recorded per spawn location. Re-planning uses your own hit rates, so loops drift toward spots that actually produce for you. The panel shows your ores/min for the session and for each loop.
- **Whole-zone mode:** one route through every spawn point, if you prefer it. The solver uses nearest-neighbour, 2-opt and Or-opt; everything runs over several frames, so big zones don't stutter.
- **Readable lines:**
  - The route is teal and the current leg magenta, colours no ore icon uses.
  - Lines have a dark outline and stop short of each node, so icons are never hidden.
- **Ore filter:**
  - every ore your Mining skill can gather (default),
  - all ores, or
  - a custom list (e.g. Mithril only).
- **World map:** the loop drawn under GatherMate2's node icons for whichever zone you're viewing.
- **Minimap:** the loop clipped to your minimap's shape, including square and mixed-corner skins. It follows the "rotate minimap" setting.
- **Arrow panel:**
  - Shows the direction and distance to the next node, with the ore's name and icon.
  - Has Skip, Reverse and Sync buttons, and keybinds for them.
  - Your current leg is highlighted on both maps.
- **Empty-node detection:** when you get close to a spot (about 9 yd), the game's soft-target interact checks whether a mining node is there. If nothing is, the arrow moves on within a second. The panel shows "node here" or "checking...". This uses close-range detection only, since addons can't see world objects at a distance.
- **Dynamic advancing:** the arrow moves on when you
  - mine the node, or any node on the route (it continues from the one you mined),
  - walk past a spot,
  - ride on after seeing a spot is empty from a distance, or
  - farm your own way and stand on a later node.
- **Stable while farming:** gathering updates the route in place, so the loop doesn't reshuffle under you.

## Requirements
- World of Warcraft: Forever client (Interface 16001)
- [GatherMate2](https://www.curseforge.com/wow/addons/gathermate2) (required). GatherMate2_Data is recommended for pre-filled node data: import it from GatherMate2's settings.

## Install
1. Download or clone this repository into `World of Warcraft\_forever_\Interface\AddOns\GatherRoutes`. The folder must be named `GatherRoutes`.
2. Restart the game client and enable **GatherRoutes** in the AddOns list.

## Usage
| Command | What it does |
|---|---|
| `/groutes` | Every loop for your zone, with estimated and measured ores/min |
| `/groutes loop next` / `prev` / `1`-`3` | Switch farm loop (also a keybind) |
| `/groutes mode loop\|zone` | Best farm loops, or one route through every spawn point |
| `/groutes length short\|medium\|long` | Farm loop length |
| `/groutes speed foot\|60\|100` | Travel speed used for planning |
| `/groutes stats` | What has been learned, and this session's ores/min |
| `/groutes replan` | Re-plan with the latest learned data |
| `/groutes config` | Open the settings page (Options → AddOns → GatherMate 2 → Routes) |
| `/groutes ores` | Ores in this zone and whether the filter includes them |
| `/groutes filter skill\|all\|custom` | Choose which ores to route |
| `/groutes ore <name or id>` | Toggle an ore in the custom list |
| `/groutes skip` / `back` / `reverse` / `sync` | Arrow controls (also bindable under Key Bindings → AddOns) |
| `/groutes detect` | Toggle empty-node detection |
| `/groutes arrow` / `map` / `minimap` | Show or hide each display |
| `/groutes build` | Force a full rebuild |

## Notes
- Mining skill requirements use the classic values; they may differ on Forever.
- **Empty-node detection changes three game settings:** `SoftTargetInteract` to 3, `SoftTargetInteractRange` to at least 15, and `SoftTargetInteractArc` to 2. You'll see soft-target interact icons on nearby objects while it's on. Turning detection off in settings, or with `/groutes detect`, restores your previous values. Uninstalling the addon doesn't restore them, so turn detection off first.
- Mining object IDs are learned as you mine, so detection gets more reliable over time. If it ever moves on from a node that's really there, press Back.

## Development
- No build step; Lua 5.1 as used by the WoW client. The Ace3 libraries come from GatherMate2.
- `tools/` holds offline checks (Python 3) that mirror the Lua logic:
  - `test_tour.py` (solver)
  - `test_loops.py` (farm-loop planner, optional PNG renders with Pillow)
  - `test_clip.py` (minimap clipping)
  - `test_arrow.py` (arrow direction and a walking simulation)
  - `check_lua.py` (structure check)
  - `free_names.py` (undeclared-variable review)
- `test_tour.py` and `test_arrow.py` take the path to `GatherMate2_Data/forever/MiningData.lua`.
- `CLAUDE.md` documents the GatherMate2 integration points and the WoW Forever API notes.

## Credits
- Built on [GatherMate2](https://www.curseforge.com/wow/addons/gathermate2) by kagaro, Xinhuan and Nevcairiel, using its public API. GatherRoutes contains no GatherMate2 code.
- The minimap placement maths and the minimap shape table follow GatherMate2's approach.

## License
[MIT](LICENSE)
