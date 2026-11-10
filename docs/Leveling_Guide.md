# Leveling guide and direction arrow

`/fo guide` is the leveling guide window: what to do next, with the arrow at the top of the screen pointing at it. It has two sources of steps. The **live route** (the default when QuestieDB is installed, added 2026-11-09) builds the next steps from the quests you actually have and the ones on offer where you stand. The **preset routes** (`/fo guide use <n>`) are hand-written step-by-step routes in the style of Wisp or RestedXP: accept this quest, do it, turn it in, go here, set your hearth, train, reach a level.

## The live route

Every quest log change rebuilds the plan (`Quest/LevelPlanner.lua`):

1. **Candidates.** Every quest you could accept on this map (QuestieDB's givers, your level window) is scored by expected xp per minute. The reward is the client's own number when the quest is in your log, else what a character of yours earned from it before, else a rough vanilla curve by quest level (about 4L²+20L to level 20, then ~170 more per level, shown with a `~`). It fades the way the game fades it as the quest turns gray (80/60/40/20 % at six to nine levels over, 10 % from ten). Against that: running from the giver to the nearest objective spot and on to the finisher at about 7 yards a second, the kills it will take at your measured pace, 15 seconds per object, a minute of talking. The kills come from the quest's objectives: the count is what a character of yours had to do when one of them held the quest (the quest tracker's record), else the first number in the matching line of QuestieDB's objectives text ("Bring 12 Bloodscalp Ears to Nimboya"), else 8; a drop objective is divided by the rate QuestEfficiency saw for it on any character (items per kill, from five kills) or a coin flip when nothing is known, so 12 ears at 40 % is 30 kills. `/fo guide why` prints that arithmetic under each candidate, marking the source: seen (a measured rate), log, text or default. Group, dungeon and raid quests are left out, as are gray ones and quests worth less than a tenth of the best on offer per minute; the planner takes up to twelve pickups at a time (`/fo guide pickups <n>`).
2. **The loop.** The quest router (`/fo route`) orders the chosen pickups together with your log's objective patches and turn-ins: nearest first under the rules that objectives come before their turn-in and pickups before their objectives, then 2-opt. Pickups and turn-ins at the same NPC are one step.
3. **Elsewhere.** Turn-ins on other maps follow the loop, grouped by NPC, and the arrow points across maps at them.
4. **Leaving.** When the map has nothing left, quests that lead away (objectives or finisher on another map) are picked up last, then a `Go to <zone>` step names the map with the most xp on offer for your level, counting nearer maps for more (a zone half an hour away is worth half, on foot or by flight; see Flights). `/fo guide zones` shows that ranking any time.

**Chains.** A turn-in that unlocks a follow-up is worth the follow-up too. For every quest in your log and every candidate, the planner finds what the turn-in would make available: the quest's `nextInChain` and every quest in the zone band whose prerequisites name it (one of its `preQuestSingle`, or a `preQuestGroup` whose other members you have already done), kept only when it would pass the availability check with the quest treated as completed (level, race, class, exclusive, not done or in your log) and does not pass it today. When the follow-up's giver is the finisher, or any of its givers stands within a hundred yards of the turn-in on the same map, its faded reward is counted into the turn-in step's value and the step's detail line says "then: Chained continues here" (or "then: X from Y nearby"); `/fo guide why` on that step prints how much of the value is the chain. Candidates get the same look-ahead at their finisher, so a quest that starts a chain is preferred over a one-off of the same reward and `/fo guide why` marks it "+ chain". The ordering needs nothing from the router: once the turn-in is done the replan sees the follow-up as a pickup at zero yards, the nearest stop, so you take it before walking away. Follow-ups are cached per quest and recomputed on accept, turn-in and level up.

**Training and the hearth.** Vanilla trainers have new ranks every even level. When your even level is above the level you last trained at and a trainer of your class (QuestieDB's NPC `subName`, "Hunter Trainer") stands on this map within 400 yards of a stop of the loop (of you, when the loop is empty), a `Train at <npc>` step goes in right after the stop nearest to the trainer, so you train as you pass by; its detail says which level's spells. Closing a trainer window records the level for this character (another class's trainer, when the database can tell, does not count) and the step is gone; Skip parks it like any other. When the route leaves for another map, the `Go to <zone>` step or a first step that is a turn-in elsewhere, and your bind location (`GetBindLocation`) names neither that map nor the inn's subzone, a `Set hearth at <innkeeper> in <place>` step follows the zone step (or the turn-in), pointing at the innkeeper nearest to where the plan goes on that map; its detail says where your hearth is now. Binding after the step was shown answers it. Trainers and innkeepers come from an index of QuestieDB's NPC flags and sub-names built once per session.

**Flights.** The zone ranking's distance is a travel time, not a straight line. For every map it looks at the nearest giver by straight line, then at the two ways to it: on foot at the running pace, or by flight when both this map and that one have a flight master (QuestieDB's NPC flag, in the same per-session index as the trainers): the walk to the nearest local flight master, the flight, the walk from the destination's flight master to the giver. The flight's length is what the flight timer (`/fo flight`) measured between the two places when it has that pair in either direction (a flight master's place is the area it stands in, matched against the taxi nodes' short names, "Crossroads" for "Crossroads, The Barrens"), else the straight-line distance between the two flight masters at 16 yards a second plus 30 seconds of boarding, so a flight you have not taken yet still counts, and one across the sea counts once timed. The smaller of the two is the row's travel time, which is what the ranking discounts by (a zone half an hour away is worth half), and `/fo guide zones` prints it ("12 min by flight from Crossroads", "8 min on foot"). When the flight wins, a `Fly to <zone>` step pointing at the local flight master goes in before the `Go to <zone>` step, its detail saying how long the flight is and whether that is timed or estimated, and how far on foot after landing; the zone step still points at the giver on arrival and the hearth step follows it as before. `/fo guide why` on the fly step compares the two ways.

**Leaving early.** The zone suggestion does not wait for the map to run dry. On every replan the planner compares what is left here per minute with what the best other zone would pay after the travel. Here: the xp of the loop's turn-ins on this map (the log's rewards with their chains) and the value of the chosen pickups, over the loop's yards at the running pace, the pickups' estimated minutes and the time QuestEfficiency has measured for the log's open kill and drop objectives (`/fo drops`; unmeasured objectives count nothing), a minute at least. There: the zone's xp on offer over its travel time (on foot or by flight, as above) plus its quests at the median estimated minutes of this map's candidates (six when there are none), since nothing is known about those quests' objectives yet. When the other zone has at least three quests and pays 1.5 times what is left here, a `Nothing here beats <zone>` step goes in first, its detail saying the xp on offer, the travel and both rates ("~9,000 xp on offer, 6 min away by flight; here pays ~60 xp/min, there ~190"); the Fly, `Go to <zone>` and Set-hearth steps follow it as they would on a dry map, and the loop and everything else stay listed after them. The step points at the flight master when the flight wins, else at the zone's nearest giver, and its arrow reads "Leave for: <zone>". Skip parks the suggestion together with its travel steps for ten minutes, so the loop's first step is current again; Back brings them back. The suggestion does not flap: once shown by the full margin it stays for five minutes of replans while the zone still pays more than here at all, and `/fo guide plan` marks it "kept from the last plan". `/fo guide why` on the step prints both rates with their parts and the bar; `/fo guide leave <factor>` sets the bar (1.5 by default, never below 1), `/fo guide leave off` keeps the zone step for dry maps only. A current loop step stays current when the suggestion appears mid-plan (the arrow does not jump); the suggestion shows as the next step and becomes current when the step you are on is done or on `/fo guide sync`.

The window shows the current step, what it pays and how far it is, then the next three. **Skip** parks a step for ten minutes (it comes back if still needed), **Back** unparks the last one. The arrow holds an objective patch as "here:" once you reach it and moves on when the objectives tick off; at an NPC it keeps pointing until the quest log changes. **Replan** (`/fo guide sync`) rebuilds from scratch, `/fo guide plan` prints every step with what was left out and why, `/fo guide why` prints every candidate's level, reward, estimated minutes and verdict. The numbered stops of the loop show on the world map like the router's. Progress needs nothing saved: the plan is a function of your log, your flags and where you stand.

Without QuestieDB the live route still orders your quest log; pickups and zone suggestions need the database. The reward estimate and the kill counts for quests not yet in your log are coarse by design, and the router's limits apply: patches come from spawn data, not live mobs.

## Using a preset route

- `/fo guide list` shows every route (the live route is entry 0), `/fo guide use <n>` picks one by hand, `/fo guide auto` returns to the live route. Without QuestieDB the guide picks a preset for your faction and race on login when one fits your level.
- Quest steps complete themselves from your quest log: accepting moves to the objectives, finishing them moves to the turn-in, turning in moves on. Travel steps complete when the arrow arrives. Train, hearth and note steps complete when you do them (training is detected when you close a trainer at the right level, the hearth from your bind location) or when you press Skip.
- Steps for another class are hidden. A step you cannot do yet says why ("needs level 6", "not in your log") and waits for Skip rather than guessing.
- Buttons: Back, Skip, Arrow (re-point), Hide. Same buttons on the HUD's Guide tab. Key bindings: "Toggle leveling guide window" and "Leveling guide: skip step".
- `/fo guide goto <n>` jumps to a step, `/fo guide reset` starts the route over, `/fo guide arrow off` keeps the window but leaves the arrow to `/fo next` and `/fo route`.
- Progress is saved per character.

## The arrow

A TomTom-style arrow with yards left. Green when you are heading at it, yellow when off to a side, red when it is behind you. Right-click clears it; drag moves it; `/fo arrow lock` pins it. Arrival radius is 15 yards (`/fo arrow arrive <yards>`).

Targets come from the guide, from `/fo next` and `/fo route` (which also set the client's own map waypoint when the client allows it), or by hand: `/fo arrow 52 43 Razor Hill` points at 52,43 on the current map.

Bearings use the client's world-space conversion when it exists, so a target on another map still points the right way; without it the arrow uses the current map's world size and only works on the same map.

## Routes

| Route | Faction | Races | Levels | Steps |
|---|---|---|---|---|
| Orc & Troll 1-20 | Horde | Orc, Troll | 1 to 20 | 438 |
| Tauren 1-20 | Horde | Tauren | 1 to 20 | 408 |

Orc & Troll 1-20: Valley of Trials, Razor Hill, Sen'jin and the Echo Isles, the northern Durotar loop, Orgrimmar at 10 with the class quests (hunter pet, warlock Voidwalker, shaman fire totem, priest Hex of Weakness), the Skull Rock loop at 11 with the warrior's Path of Defense, then the Barrens from Far Watch and the Crossroads through Ratchet, the Sludge Fen, Regthar's bunker and Camp Taurajo.

Tauren 1-20: Red Cloud Mesa, Bloodhoof Village with the well-cleansing and Rite of Vision chains, the eastern and northern loops (Venture Co., Red Rocks, the Wildmane well), Thunder Bluff at 10 with the class quests (hunter tames, druid Bear Form through Moonglade, shaman Call of Earth earlier on the mesa), the Barrens from Camp Taurajo to the Crossroads with Devrak's free flight back to Thunder Bluff, the warrior and shaman detour to Far Watch and Durotar, then the same Barrens section as the Orc route.

Both routes share the Barrens from the Crossroads quest board to Camp Taurajo (`scripts/routes/barrens-crossroads-12-20.inc`, spliced in with `INCLUDE`). The druid's Cure Poison chain sits there at 14, and the level 20 notes point warriors, priests and druids at their next class quest. It takes the Forever-only quests (IDs above 90000) where they sit on the way; their objective text comes from your log since nobody has mapped them yet. Group quests (Zalazane, Counterattack, Northwatch) are marked so a solo player skips them.

The step order is a first draft written from the quest database, not from a measured run. Expect to reorder a few things; `/fo guide goto` and Skip get you past anything wrong, and the route file is easy to fix.

## Adding or fixing a route

Routes are text files in `scripts/routes/`, one step per line:

```
ROUTE orc-troll-1-20 | Orc & Troll 1-20 | Horde | Orc,Troll | 1 | 20
A 4641 | Kaltunk stands right where you spawn.          accept quest 4641, with a note
C 788  | Mottled Boars all over the valley floor.        complete its objectives
T 788                                                     turn it in
@HUNTER A 3087                                            hunter only (@-WARLOCK = everyone but warlocks)
@HUNTER,Troll A 3082                                      hunter and Troll only (a race token limits a step to that race)
INCLUDE barrens-crossroads-12-20.inc                      splice a shared file in here
GOTO Razor Hill | 1411 52.0 43.5 | Follow the road north.
HEARTH Razor Hill | 1411 51.5 41.6
@HUNTER TRAIN 6 | Thotar | 1411 51.9 43.5 | Arcane Shot, Hunter's Mark.
LEVEL 6 | Encroachment needs level 6.
NOTE Buy a bag.
```

`scripts/build_routes.py <QuestieDB_Forever.toc>` turns them into `ForeverOptimizer/Data/Routes.lua`, looking up every quest's title, giver, finisher and first objective position in QuestieDB so the guide works for people who do not install QuestieDB. With QuestieDB installed the guide prefers its live nearest-spawn data, and your own recorded quest positions win over both. `lua test/validate_data.lua` checks every step (known kinds, class tags, coordinates on accept, turn-in and travel steps, turn-ins without an accept).

Coordinates are `map x y` with the uiMap id (Durotar 1411, Orgrimmar 1454, Mulgore 1412, Thunder Bluff 1456, the Barrens 1413, Moonglade 1450) and 0 to 100 map percentages.

Class quest IDs differ by race in the starting zones (Orc hunters read Etched Parchment, Troll hunters Etched Tablet), so those steps carry both a class and a race tag. Steps with no race tag show to every race on the route.
