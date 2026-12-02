# GatherRoutes

WoW addon for **World of Warcraft: Forever** that computes the best gathering route through known nodes and draws it in game. It builds on **GatherMate2** (GM2), which supplies the node data. Mining comes first; herbs come later.

## Environment
- Client folder: `D:\World of Warcraft\_forever_\`. Addons live in `Interface\AddOns\`.
- Neighbor addons: `GatherMate2` (core), `GatherMate2_Data` (imported node data), `TomTom` (has a waypoint/arrow API; optional integration), `EllesmereUIMinimap` (replaces the minimap look, so test minimap overlays with it).
- No build step. Edit the Lua, then `/reload` in game. Restart the client after adding new files or TOC changes if they aren't picked up.
- Debugging: `/dump <expr>`, `/run print(...)`, `/dump select(4, GetBuildInfo())` for the interface number.
- In-game commands: `/groutes` (route info), `/groutes build`, `/groutes ores`, `/groutes filter skill|all|custom`, `/groutes ore <name|id>`, `/groutes map`, `/groutes width <1-10>`, `/groutes minimap`, `/groutes mmwidth <1-10>`, `/groutes arrow`, `/groutes skip|reverse|sync`, `/groutes config`.
- No Lua interpreter here: before committing, run `python -I tools/check_lua.py` and `python -I tools/free_names.py` (see Offline checks below).
- The user reports in-game errors with the **ForeverBugs** addon (stack traces with file:line).
- Offline solver test: `python -I tools/test_tour.py "<path to>/GatherMate2_Data/forever/MiningData.lua"`. It's a **line-for-line Python port of `Tour.lua`** (there's no Lua interpreter on this machine), so keep the two in sync when changing the algorithm. It checks results against brute force and prints per-zone gains and distance-eval counts.

## Hard rules
- **Never edit `GatherMate2` or `GatherMate2_Data`.** They are third-party and updates overwrite them. Use only their public functions and messages.
- Lua 5.1 plus `bit`. No `goto`, `//`, bitwise operators, `require`, `io` or `os`.
- Ace3 libs are not embedded here. We use GM2's copies via `LibStub` (GM2 is a `## Dependencies:` entry, so it loads first).
- Keep per-frame (`OnUpdate`) minimap work cheap: cache the route and its yard coordinates; don't rebuild every frame.

## GatherMate2 integration reference
All in `..\GatherMate2\GatherMate2.lua` unless noted.
- Handle: `LibStub("AceAddon-3.0"):GetAddon("GatherMate2")` or `_G.GatherMate2`.
- DB type names: `"Mining"`, `"Herb Gathering"`, `"Fishing"`, `"Extract Gas"`, `"Treasure"`, `"Archaeology"`, `"Logging"`.
- `GatherMate:GetNodesForZone(zone, nodeType, ignoreFilter)` iterates `coord, nodeID` (line 527). Pass `ignoreFilter = true` to get everything; otherwise it respects the user's GM2 filter.
- `GatherMate:FindNearbyNode(zone, x, y, nodeType, radiusYards, ignoreFilter)` iterates nodes within a radius (line 497).
- `GatherMate:DecodeLoc(coord)` returns `x, y`; `EncodeLoc(x, y)` goes the other way. Coord = `floor(x*1e4+0.5)*1e6 + floor(y*1e4+0.5)*100`; x/y are 0..1 fractions of the zone map (lines 673-688).
- `GatherMate:GetNameForNode(nodeType, nodeID)` / `GetIDForNode(nodeType, name)`.
- `GatherMate:MapLocalize(zone)` gives the zone name.
- `GatherMate.HBD` is HereBeDragons-2.0:
  - `HBD:GetPlayerZone()` gives the uiMapID; `HBD:GetPlayerZonePosition()` gives `x, y, zone`.
  - `HBD:GetZoneSize(zone)` gives the zone width/height **in yards**. Multiply map deltas by these for true distances; maps aren't square.
  - `HBD:GetPlayerWorldPosition()` gives world coords, as used by GM2's minimap code.
- Mining node IDs: `..\GatherMate2\Constants.lua` around line 185 (201 Copper Vein, 202 Tin, 203 Iron, 204 Silver, 205 Gold, 206 Mithril, 208 Truesilver, 214 Small Thorium, 215 Rich Thorium, 217 Dark Iron …). `GatherMate.rareNodes` maps rare spawns that share a spawn point with common ones.
- Profession/skill detection: GM2 uses `GetProfessions()` + `GetProfessionInfo()` (`Display.lua:311-320`).
- AceEvent messages: `GatherMate2NodeAdded (zone, nodeType, coord, name)`, `GatherMate2NodeDeleted (zone, nodeType, coord, name)`, `GatherMate2Cleanup`, `GatherMate2ConfigChanged` (display settings only; we ignore it).
  - **Import message mismatch:** GatherMate2_Data sends `GatherMateData2Import`, but GM2's Display listens for `GatherMate2DataImport`. We register both.
- **Gathering a known node** (`Collector.lua:244-275` → `AddNodeChecked`) deletes the old point within `cleanupRange` (15 yd for Mining) and re-adds it at the player's position, so a NodeDeleted + NodeAdded pair fires on nearly every gather.
- Zones: GM2 remaps some zones via `GatherMate.phasing[zone]`. Use `GR:GetCurrentZone()`, which applies it, rather than raw `HBD:GetPlayerZone()`.
- Display patterns to copy (`..\GatherMate2\Display.lua`):
  - World map: `WorldMapFrame:AddDataProvider(provider)` (line 253); remove it on disable (line 299).
  - Minimap placement with rotation, minimap shape and zoom handling: lines 482-556; player position updates around lines 600-660.
- Imported data: `..\GatherMate2_Data\forever\MiningData.lua` defines `GatherMateData2MineDB[zone][coord] = nodeID`. GM2's importer merges it into the user's DB, so read GM2's DB, not this table. Forever zones use classic-era uiMapIDs (for example 1411 Durotar).

## Architecture
TOC load order: `Tour.lua`, `Loops.lua`, `GatherRoutes.lua`, `Stats.lua`, `Route.lua`, then display modules (`WorldMap.lua`/`.xml`, `Minimap.lua`, `Arrow.lua`, `Config.lua`). Files share the addon namespace (`local ADDON_NAME, ns = ...`) and `_G.GatherRoutes` (`GR`).

### Farm loops (v0.2, 2026-12-02)
Why: the first version visited every spawn point in the zone. Compared with method.gg's hand-made Forever routes, that was 50–100% worse in expected ores/min. GM2 data are spawn **points**, only ~1 in 4 of which is live at a time. Method's routes are smooth 5–10 minute rings through dense pockets.
- `Loops.lua` (pure, ported line-for-line in `tools/test_loops.py`):
  - **Stops:** spawn points within 25 yd are merged into one stop (`MergeStops`). Stop value `v` = 1 − Π(1 − p_member).
  - **Growth (`Plan`):** grow rings from up to 60 seed stops by cheapest insertion per expected node. Keep the best value-per-yard snapshot whose length is within [lmin, lmax].
  - **Refine:** polish each ring with `Tour.Solve`, then *straighten*. A ring stop becomes a **side node** when the yards saved exceed its expected detour (v·2·distance to the new segment) plus the detour change of side nodes already hanging off the merged segments. Those side nodes must stay within `corridor`, which makes each step strictly improving; this was enforced after the test caught a regression.
  - **Side nodes:** `AssignPickups` adds every non-ring stop within `corridor` yards as a side node.
  - **Score:** rate = value / ((ring + Σv·2·detour)/speed + value·gather) × 60.
  - **Choice:** the top 3 by rate with ≤30% overlap are offered.
  - **Whole zone:** `WholeZone` puts every stop on the ring (zone mode).
- `Stats.lua`: learning and rates.
  - **Per cell (200×200 per zone):** visits/finds give p = (f + p0·4)/(v + 4). p0 is learned globally (prior 0.25, weight 10).
  - **What's recorded:** mined → found; detection empty → not found for every member; detection saw a node and you moved on → found. Debounced 90 s per stop.
  - **Clocks:** the session clock pauses after 45 s idle. Time and ores are also credited per loop signature (zone:lengthClass:rough centre) for a measured ores/min.
  - **Re-planning is explicit** (`GR:Replan()` bumps `planEpoch` in the cache key), so routes don't shift mid-loop.
- `Route.lua`:
  - **Route shape:** `{mode, allStops, candidates, loopIndex, stops, pickups, length, rate, seconds, opts}`.
  - **Display modules** use `route.stops` (ring, travel order) and `route.pickups` (`{stop, detour, seg}`; seg j = between ring stops j and j+1).
  - **Selection:** `GR:SelectLoop(zone, i)` / `GR:CycleLoop(±1)`, remembered in `profile.loopChoice[zone]`.
  - **Reconcile** works per spawn point inside stops: moved members are patched in place, new points join the nearest stop or become a new stop, and empty stops are dropped. Then side nodes are reassigned and candidates re-scored, with no re-plan.
- **Settings in the cache key:** routeMode (`loop`/`zone`), loopLength (short 3–5 / medium 6–10 / long 10–16 min), travelSpeed (planning yd/s), gatherTime and corridor. Changing any of them rebuilds the route.
- **Panel:** shows "Loop k/n · ~x ores/min · you y", the session ores/min, `<`/`>` loop buttons, and a "side node N yd" hint for side nodes on the current leg. The arrow only follows ring stops. Mining a side node is recorded but doesn't move the arrow.
- **Maps:** the selected loop has a dark casing (`lineOutline`) and gaps at nodes (`nodeGap`; lines stop ~7–8 px short so ore icons stay visible). The other candidates are drawn faint with number labels; side nodes are small squares.
  - **Default colours** are teal (route) and magenta (current leg). The user reported orange/yellow lines hiding the gold ore icon.
- **Results (offline, classic zone sizes, 60% mount):** best medium loops are +20–60% expected ores/min over whole-zone, and short loops up to +90% (Durotar 1.42 → 2.71). The planner picks dense pockets including starter areas and caves. Method avoids some of those for crowding and elites, which the data can't see, so the user chooses among the 3.

### Modules
- `Tour.lua` (**done**): pure solver, `ns.Tour.Solve(X, Y, checkpoint)` → `order, length`. Nearest-neighbor, then 2-opt + Or-opt (segments of 1-3) until neither improves. `checkpoint()` is called every 256 inner iterations so the caller can yield.
- `GatherRoutes.lua` (**done**): addon object, AceDB `GatherRoutesDB`, slash commands, compartment launcher.
- `Route.lua` (**done**; see Farm loops above):
  - Builds run in a coroutine with a 6 ms/frame budget and fire the AceEvent message `GatherRoutes_RouteUpdated (zone, route)`. **Display modules should listen for this message.**
  - The cache key (`GR:CurrentKey()`) covers nodeType, filter, allowed ore IDs, route settings and planEpoch, so a skill-up that unlocks an ore rebuilds the route.
  - `ORE_SKILL` holds **classic** Mining requirements per GM2 node ID, unverified on Forever. 4201 Heavy Thorium is set to 300, a best guess from Forever's "Smelt Heavy Thorium" being orange at 300 (CraftersJournal data).
  - Skill comes from `GetProfessions`/`GetProfessionInfo` with skillLine 186.
  - Helpers: `GR:GetClosestRouteIndex(route, x, y)` and `GR:GetMiningSkill()`.
  - Benchmarks (Python port; zones treated as 1000 yd): about 20% shorter than greedy. The largest Forever zone (1413, 329 nodes) needs ~3.8M distance evals. If WoW builds feel slow, add K-nearest neighbor lists to 2-opt.
- `WorldMap.lua` + `WorldMap.xml` (**done, untested in game**):
  - A `MapCanvasDataProviderMixin` provider acquires one overlay pin (template `GatherRoutesWorldMapOverlayTemplate`, mouse disabled) sized to the whole canvas. Segments are `CreateLine` regions anchored from its TOPLEFT at `x*W, -y*H`.
  - Overrides `ApplyCurrentScale`/`ApplyCurrentPosition` so global pin scale can't misalign the overlay.
  - Thickness is `mapLineWidth / map:GetCanvasScale()`, updated on canvas scale changes.
  - Frame level is `PIN_FRAME_LEVEL_DIG_SITES` if the level manager defines it (below GM2's `AREA_POI` node pins), otherwise `AREA_POI`.
  - Draws the route for the **viewed** map (phasing applied), not just the player's zone.
- **Module messaging:** AceEvent keeps one handler per message per object, so modules must not `RegisterMessage("GatherRoutes_RouteUpdated")` themselves. Use `GR:AddRouteListener(fn(zone, route))`. Init order in `OnEnable`: `InitRoutes()` first, then display modules.
- Build queue: a request for a different zone while one is solving gets queued (not cancelled). Same zone with a stale filter restarts.
- `Minimap.lua` (**done, untested in game**):
  - An overlay frame on `Minimap` (frame level +2; GM2 pins are at +5) holds `CreateLine` segments anchored from CENTER.
  - Uses GM2's placement maths: offset = playerWorld − nodeWorld (`HBD:GetWorldCoordinatesFromZone`), rotated by `GetPlayerFacing()` when the `rotateMinimap` CVar is on, then divided by `C_Minimap.GetViewRadius()`. Screen offset = `(nx*halfW, -ny*halfH)`.
  - Segments are clipped to the minimap outline: Liang–Barsky to the unit square, split at the axes, and pieces in round quadrants clipped to the unit circle. The shape comes from `GetMinimapShape()`; EllesmereUIMinimap defines it.
  - Redraws only when position, facing, zoom, size, shape or route change.
  - Reads `GR.routes[zone]` directly. Don't call `GR:GetRoute()` per frame: it does skill/filter work and can queue builds.
  - `tools/test_clip.py` ports the clipping to Python and checks all 14 shapes against sampling.
- `Arrow.lua` (**in game since 2026-12-02**: the user reported the arrow stayed on empty nodes, which led to detection + dynamic advancing). User decisions: **built-in arrow only (no TomTom)**, **auto-advance + Skip key**, **auto-detect empty nodes and move on**.
  - Target `GR.target = {zone, index, dir (±1), coord, x, y, reached, wx, wy, winst, minDist, minTime, absentSince, state, seen}`.
  - `GR:SyncTarget()` picks the nearest stop. Its `dir` makes the next stop the neighbour **farther** from the player.
  - **Mined:** Route.lua's NodeAdded handler calls `GR:OnNodeGathered(zone, coord)`.
    - The stop **nearest** the mined spot counts as mined. The target wins near-ties (`TIE_SLACK` 3 yd).
    - The arrow continues from that stop, skipping following stops within 5 yd: the same spawn point recorded for two ore types. Forever data has exact duplicates (zone 1413).
    - Mining a node ahead of or behind the target makes the arrow follow you.
  - `GR:EvaluateAdvance` runs at 20 Hz. All its constants are at the top of Arrow.lua.
    1. **Detection** (`detectNodes`, default on): within `DETECT_RANGE` 9 yd of the spot, nothing soft-targeted for `ABSENT_DELAY` 1 s means the node is empty, so skip.
       - A soft-targeted mining object means "present" (sticky per target via `t.seen`, so it can't flicker at the range edge).
       - "Present" only cancels the empty-skip and holds rule 3's "toward next" while you're at the spot. Soft-interact says *a* node is near, not which one.
    2. **Jump ahead:** target never reached, `dist > arrive`, no longer approaching it (min distance not improved for 1.5 s, or 3 yd back out), and within 5 yd of one of the next 3 stops.
    3. **Passed:** reached, then 10 yd beyond the arrival distance, or at least as close to the following stop (`<=`, so same-spot duplicates pass too).
    4. **Catch up:** never reached and 15 yd back out from the closest approach: jump to the nearest of the next 10 stops if it's closer than the target.
    - Each rule exists because the simulation found a failure without it: dense clusters, a route that revisits the same spot, a zig-zag leg brushing past a later stop, and the arrow lagging behind a free-roaming player. See git history and `tools/test_arrow.py`.
  - **Detection internals:**
    - `PLAYER_SOFT_INTERACT_CHANGED(oldGUID, newGUID)`. Angleur uses it on Forever.
    - The object ID is the 6th `-` field of a `GameObject-…` GUID. A secret GUID is treated as unknown, never as empty.
    - Mining object IDs: a classic seed list `MINING_OBJECTS`, plus `db.global.learnedObjects`. An ID is learned when a node is mined within 6 s of a GameObject being soft-targeted.
    - Needs CVars `SoftTargetInteract=3`, `SoftTargetInteractRange>=15` and `SoftTargetInteractArc=2`. `GR:ApplyDetectionCVars()` sets them and saves the originals in `db.global.savedCVars`; turning detection off restores them.
  - Controls: `SkipTarget(±1)` (Skip / Back), `ReverseDirection` (flips `dir` and heads back to the stop you came from) and `SyncTarget`. They're available as buttons, slash commands (`skip`, `back`, `reverse`, `sync`) and `Bindings.xml` keybinds.
  - After a route update, the target is re-found by coord. Failing that, the nearest stop to its old position.
  - The panel is `GatherRoutesArrowFrame` (BackdropTemplate, movable, `arrowPos`/`arrowLocked`/`arrowScale` in the profile). It shows the arrow, the ore icon (`GatherMate.nodeTextures`) and name, "N yd · stop k / n", and Sync/Rev/Skip buttons.
  - Updates run at 20 Hz on its own driver frame, which also detects zone changes. The HBD `PlayerZoneChanged` callback is owned by Route.lua: one handler per object.
  - Arrow rotation = `atan2(-dx, -dy) − GetPlayerFacing()` with `dx,dy = player − node` (world). `tools/test_arrow.py` checks that this matches GM2's rotating-minimap placement.
  - The arrow uses atlas `Navigation-Tracked-Arrow` if `C_Texture.GetAtlasInfo` has it, otherwise 3 `CreateLine`s. It turns green within the arrival distance. Facing nil or secret hides the arrow but keeps the distance.
  - `GR:GetCurrentLeg(zone)` → (prev, target) indices. Minimap.lua and WorldMap.lua draw that segment in `highlightColor` at 1.8× width. Target changes call `GR:RefreshMinimapHighlight()` / `GR:RedrawWorldMapOverlay()`.
- `Config.lua` (**done, untested in game**). User decision: **Game Settings page nested under GatherMate2**.
  - Registers `"GatherRoutes"` with GM2's AceConfigRegistry/Dialog, then `pcall(acd.AddToBlizOptions, acd, "GatherRoutes", "Routes", "GatherMate 2")`. The parent name must match `GatherMate2\Config.lua:1239-1240`. If that fails, it registers a top-level page.
  - The 2nd return value (subcategory ID) is stored for `GR:OpenConfig()` → `Settings.OpenToCategory`, with `acd:Open` as the fallback. GM2's `Config:RegisterModule` discards the ID, so it isn't used.
  - Sections: route summary, Route (filter select, per-ore multiselect with skill levels, rebuild), Arrow (show, lock, scale, arrival distance, reset position, current-leg color), World map and Minimap (show, color, width).
  - `GR:NotifyConfig()` refreshes the open page. It runs after slash commands and route updates.
  - Defines the `BINDING_HEADER_GATHERROUTES` / `BINDING_NAME_GATHERROUTES_*` globals used by `Bindings.xml`.
- The addon compartment click opens settings.
- Offline checks:
  - `python -I tools/check_lua.py`: block depth and per-line paren balance.
  - `python -I tools/free_names.py`: identifiers each file reads without declaring them. Review it after refactors: a removed local still referenced shows up here. This exact bug (`arrive` in Arrow.lua) reached the user's game once.
  - `python tools/test_loops.py <MiningData.lua> [--png DIR]`: farm-loop planner port. Checks the length window, overlap, the corridor, that straightening never hurts, loops vs whole zone, and the learning shift. The PNGs need Pillow, installed in the user site, so run it **without** `-I` for renders.
  - **Comparing with hand-made routes:** method.gg's Forever mining guide images were used as the benchmark (Durotar "Razor Hill lap", Elwynn "Goldshire lap", Hinterlands central valley, Hyjal 4 pockets).
  - `tools/test_arrow.py <MiningData.lua>`: arrow angle, plus a 20 Hz real-time walking simulation of `SyncTarget`/`OnNodeGathered`/`EvaluateAdvance`. It runs on all Forever zones in 5 scenarios: mine, walk, sight, detect, jump. **Keep it line-for-line in sync with Arrow.lua.**
- **The user runs the working copy live** (the addon folder *is* the repo). Anything saved is in game on their next `/reload`, so don't leave half-edited Lua on disk longer than necessary.
- **CraftersJournal** (installed, by Bruno) has Forever data generated from the client DB2. Its `Data/Mining.lua` holds smelting skill levels; Forever adds Azerothium (smelt 275) and Heavy Thorium (smelt 300). It reads Auctionator prices via `Auctionator.API.v1.GetAuctionPriceByItemID(caller, itemID)`, a possible basis for value-weighted routes. Its `GetProfessionSkill` uses `GetProfessions`/`GetProfessionInfo` like ours.

Roadmap: ~~route builder~~, ~~world map lines~~, ~~minimap lines~~, ~~next-node arrow~~, ~~settings page~~ (all in game; the user playtested), ~~farm loops + learning~~ (v0.2, untested in game). Next ideas:
- Learn the real ridden path to replace straight lines that cross mountains.
- Value-weighted routes from Auctionator prices (see CraftersJournal).
- Herbs.

## WoW Forever dev notes
Source: https://wowforeverguides.com/addons/developers (also `/pitfalls`, `/patterns`, `/api-cheatsheet`; `/code-templates` and the `/forever-beacon` sample addon are not yet read). It's a fan site and many claims date from the beta, so check them in game.
- Forever runs the **Mainline (retail) API family**, not Classic. `## Interface: 16001`.
- The internal game type is `camelot`, which counts as `mainline` for TOC load gating (GM2 uses `## AllowLoadGameType: mainline` and per-file `[AllowLoadGameType camelot, forever][ExcludeLoadGameType standard]`). For per-client TOCs, use the `_Forever.toc` suffix, not `_Camelot.toc`.
- Runtime detection: `WOW_PROJECT_CAMELOT ~= nil and WOW_PROJECT_ID == WOW_PROJECT_CAMELOT` (ID 18).
- Gone: bare `GetSpellInfo` and `GetItemInfo` (use `C_Spell.GetSpellInfo` and `C_Item.GetItemInfo`, which return nil until cached), `InterfaceOptions_*` (use the `Settings` API), the combat log, and `PlaySoundFile` on .ogg files (use `PlaySound(SOUNDKIT.X)`).
- **Secret values**: some unit APIs return values that error in math or comparisons. Guard with `type(issecretvalue)=="function" and issecretvalue(v)`. Check that player position is not secret before relying on it for the arrow.
- `C_Map.SetUserWaypoint(UiMapPoint.CreateFromCoordinates(map, x, y))` is fine. Do **not** call `C_SuperTrack.SetSuperTrackedUserWaypoint` (protected).
- Launcher: use the addon compartment (`## AddonCompartmentFunc`, a global function), not a Classic minimap-icon library.
- `SetTexCoord(left, right, top, bottom)` takes 0-1 fractions. This matters for arrow sprite sheets.
- `C_AddOns.GetAddOnMetadata` throws on a missing addon name, so guard it.
- AceDB once broke on Forever (nil `regionKey` from an unknown `GetCurrentRegion()`). GM2's copy works today, but suspect it first if saved variables fail.
- SavedVariables load at `ADDON_LOADED`. AceDB's `OnInitialize` handles that, so don't touch the DB at file scope.

## Version control
Local git repo in this folder; nothing is pushed anywhere.
