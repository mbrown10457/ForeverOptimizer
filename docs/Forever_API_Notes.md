# Forever client API notes (build 1.60.1.70707)

Source: the client's own `Blizzard_APIDocumentationGenerated` files for the installed build, fetched by
file ID from wago.tools on 2026-11-02 (643 of 686 documentation files exist in this build). Names only
are indexed in `forever_api_index.txt`. Everything below is from documentation, not from running the
client; `/fo verify` confirms behaviour on launch day.

## What the install told us

- Product `wowf`, version `1.60.1.70707`, installed to `/Applications/World of Warcraft/_forever_`.
- The graphics log identifies the binary as "World of Warcraft Retail ARM64 1.60.1.70707": the modern
  engine, so modern namespaced APIs, not the 1.12-era globals.
- The build key in `.build.info` matches the wago.tools build the item, spell and talent seeds came from.

## Answers to the verify list

| Question | Answer from the docs |
|---|---|
| Auction house API | Retail `C_AuctionHouse`: `ReplicateItems`, browse/commodity searches, `GetReplicateItemInfo`, events `REPLICATE_ITEM_LIST_UPDATE`, `AUCTION_HOUSE_BROWSE_RESULTS_UPDATED`, `COMMODITY_SEARCH_RESULTS_UPDATED`. The Classic AH constants file is absent. Our scanner's retail path applies. |
| Quest waypoints | `C_QuestLog.GetNextWaypoint`, `GetNextWaypointForMap`, `GetQuestsOnMap`, `IsQuestFlaggedCompleted`, `GetQuestObjectives` all present. |
| Item stats and info | `C_Item.GetItemStats`, `GetItemInfo`, `GetItemInfoInstant`, `GetItemCount`, `RequestLoadItemDataByID` present. |
| Map | `C_Map.GetPlayerMapPosition`, `GetBestMapForUnit`, `GetMapWorldSize`, `SetUserWaypoint`, `CanSetUserWaypointOnMap` present. |
| Trade skills | Retail `C_TradeSkillUI`: `GetRecipeInfo`, `GetRecipeSchematic`, `GetBaseProfessionInfo`, `GetChildProfessionInfos`. |
| Nameplates | `NAME_PLATE_UNIT_ADDED` / `REMOVED` present (C_NamePlateManager) and **not** flagged restricted. `C_NamePlate.GetNamePlateForUnit` present. Respawn confirmation can work. |
| Combat log | `COMBAT_LOG_EVENT_UNFILTERED` and `COMBAT_LOG_EVENT` exist but carry `HasRestrictions = true`, identical to mainline 12.1.5. `C_CombatLog.IsCombatLogRestricted()` reports the live state. Whether the restriction is active in Forever's open world is a server/ruleset decision the docs cannot show. The adapter registers in a pcall and reports both. |
| Secret values | The secret-value system is present: `C_Secrets.HasSecretRestrictions`, `ShouldUnitHealthMaxBeSecret`, `ShouldUnitPowerBeSecret`, and `UnitHealth`, `UnitHealthPercent`, `UnitHealthMissing` are marked as returning secrets. Every number already passes through `U.Num`. |
| Restricted events | Only seven events carry `HasRestrictions`: the four combat-log events, `MINIMAP_PING`, `UNIT_PING_PIN_ADDED`, `UNIT_PING_PIN_REMOVED`. Every event the addon relies on (XP gain chat, loot, spellcast, merchant, trainer, bank, trade skill, taxi, quest accepted/turned in, pet, bags, XP, money, zone, death) is unrestricted. |
| Addon restrictions | `C_RestrictedActions.IsAddOnRestrictionActive`, `GetAddOnRestrictionState`, event `ADDON_RESTRICTION_STATE_CHANGED`. |
| Pet happiness | Present, namespaced: `C_PetInfo.GetPetHappiness` (happiness, damage %, loyalty rate), `GetPetLoyalty`, `GetPetTrainingPoints`, `GetPetFoodTypes`. Hunter module reads either form. |
| Talents | Classic-style trees. `C_SpecializationInfo.GetTalentInfo({ specializationIndex, talentIndex })` returns `{ name, tier, column, rank, maxRank, spellID }`. A `CamelotCombat` trait config type exists. Retail `C_ClassTalents` loadout functions are also documented but describe the retail tree system. Rotation module tries the namespaced form, then the legacy globals. |
| Skill lines | `C_SkillInfo.GetNumSkillLines`, `GetSkillLineInfo`, `GetSkillLineInfoByID`. |
| Reputation | `C_Reputation.GetNumFactions`, `GetFactionDataByIndex`, `GetWatchedFactionData`. |
| Game rules | `C_GameRules.GetForeverExperiencePreset()` returns `Classic` (0) or `Enhanced` (1): Forever ships two experience presets. `IsHardcoreActive`, `IsSelfFoundAllowed`, `AccountHasSDEnabled` also exist. Worth printing in `/fo verify`. |
| Engraving / runes | No `C_Engraving` documentation in this build, although rune abilities exist in the spell table as "Engrave <slot> - <ability>". Rune state is read from the spellbook, not an engraving API. |

## Constants that name the flavour

`LevelConstsExposed_Camelot`, `QuestLogConstsMainlineCamelot`, `PetConsts_Camelot`, `LootConsts_Camelot`
and `TraitConfigType.CamelotCombat` exist: "Camelot" is the internal name for Forever, which is why the
install script also accepts a `_camelot_` folder.

## Still only answerable in game

- Whether `C_CombatLog.IsCombatLogRestricted()` is false in the open world.
- Whether health and power read as secrets outside instances.
- Whether the world-map data-provider API accepts our XML pin template (Blizzard_MapCanvas ships in every client, so it very likely does).
- Whether QuestieDB's Forever data loads under the client's game-type selection.

## Live client findings, launch night (2026-11-04, build 1.60.1.70790)

From `/fo verify` and the error stacks on a level 1 Troll priest, Normal ruleset.

| Area | Finding | What the addon does |
|---|---|---|
| Damage meter | `C_DamageMeter` (the 12.x built-in meter) is in the API index without restriction flags, `Blizzard_DamageMeter` loads for the camelot game type, and the client wrote `Cache/DamageMeter.bin`. Its getters are `SecretWhenInCombat` in the documentation: numbers out of combat, secrets during it. | `Core/DamageMeter.lua` reads the newest fight and the overall session after combat ends; the meter and combat stats take their amounts from it (v0.19.4). |
| Combat log | `CombatLogGetCurrentEventInfo` does not exist. Registering `COMBAT_LOG_EVENT_UNFILTERED` is an `ADDON_ACTION_FORBIDDEN` (reported as `UNKNOWN()`) and shows the "blocked from an action only available to the Blizzard UI" dialog. `C_CombatLog.IsCombatLogRestricted()` is true. | Never registers the event without the API (v0.11.7). `Core/CombatFeed.lua` synthesises the combat events from `UNIT_COMBAT` (v0.12.0): meter, combat stats and rotation measurements are estimates. |
| Secret values | `C_Secrets.HasSecretRestrictions()` is true. `UnitHealth("player")` is secret even out of combat; `UnitXP` is not. In combat `C_UnitAuras.GetAuraDataByIndex` raises "Auras cannot be accessed when secret while tainted". | Buff scans skip combat and keep the last list (v0.11.3, v0.11.4). Fight-cost tracking in MobDatabase gets nil health and records nothing. |
| Restrictions | `C_RestrictedActions.IsAddOnRestrictionActive(type)` needs an `Enum.AddOnRestrictionType`: ChallengeMode, Chat, Combat, Encounter, Map, PvPMatch, all false out of combat. | Verify queries every type (v0.11.2). |
| Map canvas | `MapCanvasMixin:AcquirePin` asserts a pin template has no OnEnter/OnLeave and wires the mixin's OnMouseEnter/OnMouseLeave itself; it also calls `CheckMouseButtonPassthrough`, which calls the protected `SetPassThroughButtons`. `ScrollContainer:GetCurrentLayerIndex()` errors (`ipairs` on nil zoom levels) before the map has been shown once. | Template has no OnEnter/OnLeave; both pin mixins override the passthrough step to a no-op; the reveal code guards every canvas call (v0.11.5, v0.11.6). |
| Talents | No classic `GetTalentInfo`/`GetNumTalentTabs` and no retail `GetSpecialization` global. `C_SpecializationInfo.GetTalentInfo`, `GetSpecialization` and `GetSpecializationInfo` exist, as do `C_Traits` and `C_ClassTalents`. | Rotation and the profile build summary read `C_SpecializationInfo.GetTalentInfo({ specializationIndex, talentIndex })`; unverified until a character reaches 10. |
| Merchant | `GetMerchantItemInfo` is gone; `C_MerchantFrame.GetItemInfo(i)` returns a table. | Vendor prices come from the table; the count and item links fall back to probing and the item cache (v0.11.8). |
| Skills, pets | `C_SkillInfo.GetSkillLineInfo` and `C_PetInfo.GetPetHappiness` / `GetPetFoodTypes` exist; the classic globals do not. | Already used first; verify names them (v0.11.8). |
| Chat strings | `COMBAT_XP_GAIN1` is nil. | XP tracker uses `COMBAT_XP_GAIN` or the fixed pattern. |
| Experience preset | `C_GameRules.GetForeverExperiencePreset()` = 1 (Enhanced), hardcore false. | Informational. |
| Diagnostics | `ADDON_ACTION_BLOCKED` / `ADDON_ACTION_FORBIDDEN` fire synchronously, so `debugstack` inside the handler names the call site. `SET taintLog "1"` produced no `Logs/taint.log`. | The addon records both events and escaped Lua errors with stacks; `/fo errors <n>` prints them (v0.11.1). |

Reference for the map canvas: github.com/Gethe/wow-ui-source, `live` branch, `Interface/AddOns/Blizzard_MapCanvas/`.
