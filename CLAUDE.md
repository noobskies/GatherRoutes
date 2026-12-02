# GatherRoutes

WoW addon for **World of Warcraft: Forever** that computes the best gathering route through known nodes and draws it in game. It builds on **GatherMate2** (GM2), which supplies the node data. Mining comes first; herbs come later.

## Environment
- Client folder: `D:\World of Warcraft\_forever_\`. Addons live in `Interface\AddOns\`.
- Neighbor addons: `GatherMate2` (core), `GatherMate2_Data` (imported node data), `TomTom` (has a waypoint/arrow API; optional integration), `EllesmereUIMinimap` (replaces the minimap look, so test minimap overlays with it).
- No build step. Edit the Lua, then `/reload` in game. Restart the client after adding new files or TOC changes if they aren't picked up.
- Debugging: `/dump <expr>`, `/run print(...)`, `/dump select(4, GetBuildInfo())` for the interface number.
- Test command: `/groutes` (or `/gatherroutes`) prints the GM2 node count for the current zone.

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
- AceEvent messages to rebuild routes on: `GatherMate2NodeAdded (zone, nodeType, coord, name)`, `GatherMate2NodeDeleted (zone, nodeType, coord, name)`, `GatherMate2Cleanup`, `GatherMate2DataImport`, `GatherMate2ConfigChanged`.
- Display patterns to copy (`..\GatherMate2\Display.lua`):
  - World map: `WorldMapFrame:AddDataProvider(provider)` (line 253); remove it on disable (line 299).
  - Minimap placement with rotation, minimap shape and zoom handling: lines 482-556; player position updates around lines 600-660.
- Imported data: `..\GatherMate2_Data\forever\MiningData.lua` defines `GatherMateData2MineDB[zone][coord] = nodeID`. GM2's importer merges it into the user's DB, so read GM2's DB, not this table. Forever zones use classic-era uiMapIDs (for example 1411 Durotar).

## Planned architecture (v1)
- `GatherRoutes.lua`: addon object, AceDB (`GatherRoutesDB`), slash command, compartment launcher. **Exists.**
- `Route.lua`: collect the zone's nodes (filter by ore type or skill), convert to yards, build a closed loop with nearest-neighbor then 2-opt, and cache per zone + filter. Invalidate on GM2 messages.
- `WorldMap.lua`: map data provider that draws route segments (`CreateLine` on the map canvas) and numbered stops.
- `Minimap.lua`: draws the segments near the player on the minimap, reusing GM2's rotation and shape math.
- `Arrow.lua`: next node on the route (direction + distance), advancing when the node is gathered (`GatherMate2NodeAdded` near it) or passed. Optionally hand off to TomTom's arrow, or `C_Map.SetUserWaypoint`.
- `Config.lua`: ore filter, colors, line width, toggles. Use AceConfig (from GM2) or the `Settings` API.

Roadmap: route builder, then world map lines, minimap lines, next-node arrow, options, then herbs.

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
