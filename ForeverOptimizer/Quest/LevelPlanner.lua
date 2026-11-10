local ADDON, FO = ...
local U = FO.Util
local print = FO:Printer("Quest")

-- ===========================================================================
-- Live leveling planner: the guide's steps built from what is actually on
-- offer, not a preset route.
--
--   candidates  every quest you could accept on this map (QuestieDB), scored
--               by expected xp per minute: the reward (the log's own number,
--               what a character of yours earned from it before, else a level
--               estimate), faded as the quest turns gray, against the running
--               from giver to objectives to finisher and the kills it needs
--   loop        the quest router orders the chosen pickups with your log's
--               objective patches and turn-ins: nearest first, then 2-opt
--   border      givers on neighbouring maps within nearYards of you compete in
--               the same ranking; the chosen ones are pickup steps after the loop
--   chains     a turn-in that unlocks a follow-up at the same NPC (or within a
--               hundred yards) is worth the follow-up too: "then: X continues here"
--   training    a new even level with your class trainer near the loop puts a
--               Train step after the stop nearest to the trainer
--   elsewhere   turn-ins on other maps follow the loop
--   leaving     when the map has nothing left, quests that lead away are
--               picked up last, then the next zone: the map with the most xp
--               on offer for your level, nearer maps counting for more; a
--               flight counts when it beats walking (Fly step first); when
--               your hearth is not there, set it at the zone's inn on arrival
--   leaving early  when another zone pays half again what is left here per
--               minute after the travel, a Leave step says so first and the
--               zone's steps follow it; what remains here stays listed
--   grinding    when the best mob you have killed here pays more per minute
--               than the quests by the same margin (or the map is dry and the
--               next zone is far), a Grind step says so with the xp per hour
--
-- The plan is rebuilt on every quest log change, map change and /fo guide sync.
-- Without QuestieDB it still routes the quest log; pickups and zones need it.
-- ===========================================================================
local LP = FO:NewModule("Quest.LevelPlanner", {
    account = "planner",
    defaults = { settings = { maxPickups = 12, minShare = 0.1, parkMinutes = 10, zoneBelow = 5, zoneAbove = 3, leaveMargin = 1.5, nearYards = 1500, grindMinutes = 15 }, chars = {} },
})
FO.Planner = LP
LP.plan = nil          -- { steps, mapID, at, cands, loop, offMap, dry, zone, leave, grind, xp, total }
LP.parked = {}         -- step key -> GetTime() when skipped
LP.skipOrder = {}      -- keys in the order they were skipped (for Back)
LP.zoneCache = nil
LP.chains = nil        -- { band, by = { [qid] = { quest ids it gates } }, byQuest = { [qid] = follow-ups } }
LP.hearthShown = nil   -- { mapID, bind } the hearth step last planned, so HEARTHSTONE_BOUND knows what it answered
LP.leaveMemo = nil     -- { mapID, dest, at } the last leave step shown by the full margin, for the hysteresis

local RUN = 7 * 60     -- yards per minute on foot

local function Level() return U.Num(UnitLevel and UnitLevel("player")) or FO.Player.level or 1 end

local function Yards(mapID, x1, y1, x2, y2)
    return U.YardsBetween(mapID, x1, y1, x2, y2) or math.sqrt((x1 - x2) ^ 2 + (y1 - y2) ^ 2) * 3000
end

-- The subzone an NPC stands in when the client can name its area, else the map
local function Place(row)
    local name
    if row.zoneID and row.zoneID > 0 and C_Map and C_Map.GetAreaInfo then
        local ok, r = pcall(C_Map.GetAreaInfo, row.zoneID)
        name = ok and U.Str(r) or nil
    end
    return name or U.MapName(row.mapID)
end

-- ---------------------------------------------------------------------------
-- Value: reward xp and the gray fade
-- ---------------------------------------------------------------------------
-- Reward xp: the client's number while the quest is in your log, else what a character of yours
-- earned from it before, else a rough vanilla curve by quest level (about 4L²+20L to level 20,
-- then ~170 more per level). Returns xp, source ("log" | "seen" | "est").
function LP:RewardXP(qid, questLevel)
    if GetQuestLogRewardXP then
        local ok, xp = pcall(GetQuestLogRewardXP, qid)
        xp = ok and U.Num(xp) or nil
        if xp and xp > 0 then return xp, "log" end
    end
    local QT = FO:GetModule("Quest.QuestTracker")
    local rec = QT and QT.db.quests[qid]
    if rec and rec.rewardXP and rec.rewardXP > 0 then return rec.rewardXP, "seen" end
    local L = questLevel or (rec and rec.level) or 0
    if L <= 0 then return nil, "unknown" end
    local est = L <= 20 and (4 * L * L + 20 * L) or (2000 + 170 * (L - 20))
    return est, "est"
end

-- Vanilla's fade: full xp up to five levels over the quest, then 80/60/40/20 %, 10 % from ten over.
local FADE = { [6] = 0.8, [7] = 0.6, [8] = 0.4, [9] = 0.2 }
function LP:Fade(questLevel, level)
    if not questLevel or questLevel <= 0 then return 1 end
    local d = (level or Level()) - questLevel
    if d <= 5 then return 1 end
    return FADE[d] or 0.1
end

-- ---------------------------------------------------------------------------
-- Chains: what a turn-in unlocks
-- ---------------------------------------------------------------------------
-- A follow-up is a quest that becomes available once this one is turned in: its nextInChain, or a
-- quest in the zone band whose prerequisites name it (preSingle, or preGroup with the rest of the
-- group already done), and that then passes Available with this quest treated as completed (level,
-- race, class, exclusive, not done or in the log) but does not pass it today. The reverse index is
-- built once per band (it changes with the level and the scan cache); the follow-ups are cached per
-- quest and dropped on accept, turn-in and level up.
local CHAIN_YARDS = 100

local function Chains(self)
    local QDB = FO.QuestDB
    local s = self.db.settings
    local band = QDB:InBand(Level(), s.zoneBelow, s.zoneAbove, false)
    local c = self.chains
    if c and c.band == band then return c end
    local by = {}
    local function gate(pid, fid) pid = math.abs(pid) local l = by[pid] if not l then l = {} by[pid] = l end l[#l + 1] = fid end
    for _, fid in ipairs(band) do
        local f = QDB:Quest(fid)
        if f then
            for _, pid in ipairs(f.preSingle or {}) do gate(pid, fid) end
            for _, pid in ipairs(f.preGroup or {}) do gate(pid, fid) end
        end
    end
    c = { band = band, by = by, byQuest = {} }
    self.chains = c
    return c
end

-- rows = { { id, name, level, xp (faded), q }, ... }
function LP:FollowUps(qid)
    local QDB = FO.QuestDB
    if not (QDB and QDB.available and qid) then return {} end
    local c = Chains(self)
    local rows = c.byQuest[qid]
    if rows then return rows end
    rows = {}
    c.byQuest[qid] = rows
    local q = QDB:Quest(qid)
    if not q then return rows end
    local level, inLog, done, seen = Level(), QDB:InLogSet(), { [qid] = true }, { [qid] = true }
    local ids = {}
    if q.nextInChain ~= 0 then ids[#ids + 1] = q.nextInChain end
    for _, fid in ipairs(c.by[qid] or {}) do ids[#ids + 1] = fid end
    for _, fid in ipairs(ids) do
        local f = not seen[fid] and QDB:Quest(fid)
        seen[fid] = true
        if f and not QDB:Available(f, level, inLog) and QDB:Available(f, level, inLog, done) then
            local xp = self:RewardXP(fid, f.level)
            rows[#rows + 1] = { id = fid, name = f.name, level = f.level, xp = (xp or 0) * self:Fade(f.level, level), q = f }
        end
    end
    return rows
end

-- The follow-ups of qid that continue at a turn-in: given by one of its finishers (same), or by a
-- starter within CHAIN_YARDS of the stop on its map. rows = { { id, name, xp, giver, same }, ... }
function LP:ChainAt(qid, mapID, x, y)
    local QDB = FO.QuestDB
    local out = {}
    local q = QDB and QDB.available and QDB:Quest(qid)
    if not q then return out end
    local finishers = {}
    for _, npcID in ipairs(q.finishedBy[1] or {}) do finishers[npcID] = true end
    for _, f in ipairs(self:FollowUps(qid)) do
        local same, giver = false, nil
        for _, npcID in ipairs(f.q.startedBy[1] or {}) do
            if finishers[npcID] then same, giver = true, QDB:NpcName(npcID) break end
        end
        if not same and mapID and x and y then
            for _, st in ipairs(QDB:Starters(f.id, mapID)) do
                if Yards(mapID, x, y, st.x, st.y) <= CHAIN_YARDS then giver = st.label break end
            end
        end
        if same or giver then out[#out + 1] = { id = f.id, name = f.name, xp = f.xp, giver = giver, same = same } end
    end
    return out
end

-- Hang the follow-ups that continue at a turn-in step on it: step.chain, their xp into step.xp
function LP:AddChain(step)
    local chain, seen, xp = {}, {}, 0
    for qid in pairs(step.quests or {}) do
        for _, f in ipairs(self:ChainAt(qid, step.mapID, step.x, step.y)) do
            if not seen[f.id] then seen[f.id] = true chain[#chain + 1] = f xp = xp + f.xp end
        end
    end
    if #chain == 0 then return end
    table.sort(chain, function(a, b) return a.name < b.name end)
    step.chain, step.chainXP = chain, xp
    step.xp = (step.xp or 0) + xp
end

local function ChainText(f)
    local xp = f.xp > 0 and string.format(" (~%.0f xp)", f.xp) or ""
    if f.same then return "then: " .. f.name .. " continues here" .. xp end
    return "then: " .. f.name .. " from " .. (f.giver or "?") .. " nearby" .. xp
end

-- ---------------------------------------------------------------------------
-- Objectives of a candidate: how many, and for drops at what rate
-- ---------------------------------------------------------------------------
-- The count comes from a character's log when one of yours had the quest (QuestTracker's req),
-- else from the first number in the matching line of QuestieDB's objectivesText, else a default.
-- The drop rate is what QuestEfficiency saw for the objective on any character (items per kill,
-- from five kills), else a coin flip. Expected kills: the count for a creature, count / rate for a drop.
-- rows = { { label, kind = "kill"|"drop"|"object", count, rate (drops), kills, seconds (objects),
--            source = "seen" (history rate) | "log" (recorded req) | "text" | "default" }, ... }
local DEFAULT_COUNT = { kill = 8, drop = 8, object = 6 }
local DEFAULT_RATE = 0.5
local OBJECT_SECONDS = 15

local function FirstInt(s) local n = type(s) == "string" and s:match("%d+") return n and tonumber(n) end
local function Mentions(text, name) return type(text) == "string" and type(name) == "string" and name ~= "" and text:lower():find(name:lower(), 1, true) ~= nil end

function LP:Objectives(qid, q)
    local QDB, QT, QE = FO.QuestDB, FO:GetModule("Quest.QuestTracker"), FO:GetModule("Quest.QuestEfficiency")
    local obj = q and q.objectives or {}
    local rows = {}
    for _, row in ipairs(obj[1] or {}) do
        local id = U.Num(row[1])
        rows[#rows + 1] = { kind = "kill", label = U.Str(row[2]) or (id and QDB and QDB:NpcName(id)) or ("npc " .. tostring(id)) }
    end
    for _, row in ipairs(obj[2] or {}) do
        local id = U.Num(row[1])
        rows[#rows + 1] = { kind = "object", label = U.Str(row[2]) or (id and QDB and QDB:ObjectName(id)) or ("object " .. tostring(id)) }
    end
    for _, row in ipairs(obj[3] or {}) do
        local id = U.Num(row[1])
        rows[#rows + 1] = { kind = "drop", label = U.Str(row[2]) or (id and U.ItemName(id)) or ("item " .. tostring(id)) }
    end
    if #rows == 0 then return rows end
    -- counts: the recorded log by name, by position when the shapes line up; then the text the same way
    local rec = QT and QT.db.quests[qid]
    local logged, nLogged = rec and rec.objectives or {}, 0
    for _ in pairs(logged) do nLogged = nLogged + 1 end
    local lines = q.objectivesText or {}
    local anyCount
    for _, line in ipairs(lines) do anyCount = anyCount or FirstInt(line) end
    for i, o in ipairs(rows) do
        for idx, lo in pairs(logged) do
            if (lo.req or 0) > 0 and Mentions(lo.text, o.label) then o.count, o.source, o.idx = lo.req, "log", idx break end
        end
        if not o.count and nLogged == #rows and logged[i] and (logged[i].req or 0) > 0 then o.count, o.source, o.idx = logged[i].req, "log", i end
        if not o.count then
            for _, line in ipairs(lines) do
                local n = FirstInt(line)
                if n and Mentions(line, o.label) then o.count, o.source = n, "text" break end
            end
        end
        if not o.count and #lines == #rows and FirstInt(lines[i]) then o.count, o.source = FirstInt(lines[i]), "text" end
        if not o.count and anyCount then o.count, o.source = anyCount, "text" end
        if not o.count then o.count, o.source = DEFAULT_COUNT[o.kind], "default" end
    end
    -- rates for drops: history by name, else by the recorded log index
    local hist = QE and QE.db and QE.db.history or {}
    local prefix = tostring(qid) .. "/"
    for _, o in ipairs(rows) do
        if o.kind == "drop" then
            local h
            for key, seen in pairs(hist) do
                if key:sub(1, #prefix) == prefix and (seen.kills or 0) >= 5 and Mentions(seen.text, o.label) then h = seen break end
            end
            if not h and o.idx then local r2 = hist[prefix .. o.idx] if r2 and (r2.kills or 0) >= 5 then h = r2 end end
            local rate = h and (h.items or 0) / h.kills or nil
            if rate and rate > 0 then o.rate, o.source = math.min(1, rate), "seen" else o.rate = DEFAULT_RATE end
            o.kills = o.count / o.rate
        elseif o.kind == "kill" then
            o.kills = o.count
        else
            o.seconds = o.count * OBJECT_SECONDS
        end
    end
    return rows
end

-- One line of arithmetic for the kill and drop objectives, nil when there are none
function LP:ObjectiveText(rows)
    local parts = {}
    for _, o in ipairs(rows or {}) do
        if o.kind == "drop" then parts[#parts + 1] = string.format("%s: %.0f at %.0f %% = %.0f kills (%s)", o.label, o.count, o.rate * 100, o.kills, o.source)
        elseif o.kind == "kill" then parts[#parts + 1] = string.format("%s: %.0f kills (%s)", o.label, o.count, o.source) end
    end
    return #parts > 0 and table.concat(parts, ", ") or nil
end

-- ---------------------------------------------------------------------------
-- Candidates: quests you could pick up here, scored
-- ---------------------------------------------------------------------------
-- cand = { id, name, level, giver, x, y, dist, xp, src, fade, minutes, yards, objs, kills, chain, chainXP, value, score,
--          why (dropped) | elsewhere (map name), map (a neighbouring map when the giver is over the border; dist is then
--          world yards from you) }. value is the faded reward plus what the chain continues with at the finisher.
function LP:Score(r, mapID, px, py, level)
    local QDB, RP = FO.QuestDB, FO.Router
    local q = r.q
    local c = { id = r.id, name = r.name, level = q.level, giver = r.giver, x = r.x, y = r.y, dist = r.dist or 0, q = q }
    c.xp, c.src = self:RewardXP(r.id, q.level)
    c.fade = self:Fade(q.level, level)
    local gk = RP and RP.GroupKind and RP:GroupKind(r.id, q)
    if gk then c.why = gk .. " quest" end
    -- where the work is: nearest objective point from the giver, then the finisher
    local yards = c.dist
    local lx, ly = r.x, r.y
    local obj = q.objectives or {}
    local nObj = #(obj[1] or {}) + #(obj[2] or {}) + #(obj[3] or {}) + ((type(q.triggerEnd) == "table") and 1 or 0)
    local here = QDB:ObjectiveTargets(r.id, mapID)
    if nObj > 0 then
        if #here == 0 then
            local any = QDB:ObjectiveTargets(r.id)[1]
            c.elsewhere = any and U.MapName(any.mapID) or "somewhere unmapped"
        else
            local best, bd
            for _, t in ipairs(here) do local d = Yards(mapID, lx, ly, t.x, t.y) if not bd or d < bd then best, bd = t, d end end
            yards = yards + bd
            lx, ly = best.x, best.y
        end
    end
    local fin = QDB:Finishers(r.id, mapID)
    if #fin > 0 then
        local bf, bd
        for _, f in ipairs(fin) do local d = Yards(mapID, lx, ly, f.x, f.y) if not bd or d < bd then bf, bd = f, d end end
        yards = yards + bd
        c.chain = self:ChainAt(r.id, mapID, bf.x, bf.y)
    elseif nObj == 0 then
        local any = QDB:Finishers(r.id)[1]
        c.elsewhere = c.elsewhere or (any and U.MapName(any.mapID)) or "somewhere unmapped"
    end
    -- kills at the measured pace: the count for creatures, count / drop rate for items; objects 15 s each
    local XT = FO:GetModule("Grinding.XPTracker")
    local gap = XT and XT.InterKillGap and XT:InterKillGap() or nil
    gap = gap or 20
    c.objs = self:Objectives(r.id, q)
    local kills, seconds = 0, 0
    for _, o in ipairs(c.objs) do
        if o.kills then kills = kills + o.kills else seconds = seconds + (o.seconds or 0) end
    end
    c.kills = kills
    seconds = seconds + kills * gap
    c.yards = yards
    c.minutes = 1 + yards / RUN + seconds / 60
    c.chainXP = 0
    for _, f in ipairs(c.chain or {}) do c.chainXP = c.chainXP + f.xp end
    c.value = (c.xp or 0) * c.fade + c.chainXP
    c.score = c.value / c.minutes
    if not c.why and c.fade <= 0.2 then c.why = "gray" end
    if not c.why and (c.xp or 0) == 0 then c.why = "no reward known" end
    return c
end

-- The candidates here and over the border, best score first
function LP:Candidates(mapID, px, py)
    local QDB = FO.QuestDB
    if not (QDB and QDB.available and mapID) then return {} end
    local level = Level()
    local out, here = {}, {}
    for _, r in ipairs(QDB:AvailableOnMap(mapID, px, py)) do out[#out + 1] = self:Score(r, mapID, px, py, level) here[r.id] = true end
    for _, c in ipairs(self:BorderCandidates(mapID, px, py, here)) do out[#out + 1] = c end
    table.sort(out, function(a, b) return a.score > b.score end)
    return out
end

-- ---------------------------------------------------------------------------
-- Over the border: givers on neighbouring maps
-- ---------------------------------------------------------------------------
-- A neighbouring map is any other map with quests on offer for your level (the zone ranking's rows,
-- cached five minutes) whose nearest giver stands within nearYards of you by the client's world-space
-- conversion (nil across continents, so never a neighbour). Its givers within that radius are scored
-- like the ones here, against their own map (objectives and finisher looked up there), with the walk
-- from you to the giver as the first leg; c.map names the map and c.dist is the world distance. The
-- router never sees them: the chosen ones become pickup steps of the planner's own after the loop.
-- /fo guide near <yards|off> sets the radius.
function LP:Neighbours(mapID, px, py)
    local near = self.db.settings.nearYards or 0
    if near <= 0 or not (mapID and px and py) then return {} end
    local out = {}
    for _, row in ipairs(self:Zones()) do
        if row.mapID ~= mapID and row.n > 0 and row.x then
            local d = U.WorldYards(mapID, px, py, row.mapID, row.x, row.y)
            if d and d <= near then out[#out + 1] = row.mapID end
        end
    end
    return out
end

-- skip = { [qid] = true }: quests already offered on this map (a giver on both maps counts here)
function LP:BorderCandidates(mapID, px, py, skip)
    local QDB = FO.QuestDB
    if not (QDB and QDB.available) then return {} end
    local near = self.db.settings.nearYards or 0
    local level = Level()
    local out = {}
    for _, m in ipairs(self:Neighbours(mapID, px, py)) do
        for _, r in ipairs(QDB:AvailableOnMap(m, nil)) do
            local d = not (skip and skip[r.id]) and U.WorldYards(mapID, px, py, m, r.x, r.y) or nil
            if d and d <= near then
                local c = self:Score({ q = r.q, id = r.id, name = r.name, level = r.level, x = r.x, y = r.y, giver = r.giver, kind = r.kind, dist = d }, m, nil, nil, level)
                c.map = m
                out[#out + 1] = c
            end
        end
    end
    return out
end

-- ---------------------------------------------------------------------------
-- Travel: on foot or by flight
-- ---------------------------------------------------------------------------
-- A flight master's place is the area it stands in (Place); the flight timer keeps its routes by the
-- taxi nodes' short names ("Crossroads" for "Crossroads, The Barrens"), so the two are matched
-- case-insensitively, substring either way. Flight seconds for a pair of flight masters: the learned
-- duration (either direction) when the timer has one, else the world distance between them at FLY
-- plus boarding; nil when the client cannot place both on one continent and nothing was learned.
local FLY = 16         -- yards per second in the air
local BOARD = 30       -- seconds from the click to the lift-off

local function PlaceMatches(a, b)
    a, b = type(a) == "string" and a:lower() or "", type(b) == "string" and b:lower() or ""
    if a == "" or b == "" then return false end
    return a == b or a:find(b, 1, true) ~= nil or b:find(a, 1, true) ~= nil
end

local function FmPlace(fm)
    if not fm.place then fm.place = Place(fm) end
    return fm.place
end

-- Seconds the flight timer learned between two places, and the route's own names; nil when unknown
function LP:LearnedFlight(fromPlace, toPlace)
    local FT = FO.FlightTimer
    local routes = FT and FT.db and FT.db.routes
    if not routes then return nil end
    local est = FT:Estimate(fromPlace, toPlace)
    if est then return est, fromPlace, toPlace end
    for _, r in pairs(routes) do
        if (r.n or 0) > 0 then
            if PlaceMatches(r.from, fromPlace) and PlaceMatches(r.to, toPlace) then return r.total / r.n, r.from, r.to end
            if PlaceMatches(r.to, fromPlace) and PlaceMatches(r.from, toPlace) then return r.total / r.n, r.to, r.from end
        end
    end
    return nil
end

-- Seconds between two flight masters. Returns seconds, learned (bool), from, to; nil when unknown.
function LP:FlightSeconds(fm, dest)
    local from, to = FmPlace(fm), FmPlace(dest)
    local learned, rf, rt = self:LearnedFlight(from, to)
    if learned then return learned, true, rf or from, rt or to end
    local yards = U.WorldYards(fm.mapID, fm.x, fm.y, dest.mapID, dest.x, dest.y)
    if not yards then return nil end
    return yards / FLY + BOARD, false, from, to
end

-- How to get from the player to a point on a map: the walk (yards / RUN, nil across continents) against
-- the best flight when both maps have a flight master: the walk to the local one, the flight and the walk
-- from the destination's to the point. Returns a travel row:
--   { via = "walk" | "flight", minutes (nil when neither is known), yards, walk (minutes on foot),
--     fm = { id, x, y, name, mapID, place } (the local flight master), flight = { from, to, seconds, learned, after (minutes on foot after landing) } }
function LP:Travel(pmap, px, py, mapID, x, y)
    local QDB = FO.QuestDB
    local yards = U.WorldYards(pmap, px, py, mapID, x, y)
    local t = { via = "walk", yards = yards, walk = yards and yards / RUN or nil }
    t.minutes = t.walk
    if not (QDB and QDB.available and pmap and px and mapID and x) then return t end
    local dests = QDB:FlightMasters(mapID)
    if #dests == 0 then return t end
    local best
    for _, fm in ipairs(QDB:FlightMasters(pmap)) do
        local toFm = Yards(pmap, px, py, fm.x, fm.y) / RUN
        for _, d in ipairs(dests) do
            if d.id ~= fm.id then
                local seconds, learned, from, to = self:FlightSeconds(fm, d)
                if seconds then
                    local after = Yards(mapID, d.x, d.y, x, y) / RUN
                    local minutes = toFm + seconds / 60 + after
                    if not best or minutes < best.minutes then
                        best = { minutes = minutes, fm = { id = fm.id, x = fm.x, y = fm.y, name = fm.name, mapID = fm.mapID, place = from },
                                 flight = { from = from, to = to, seconds = seconds, learned = learned, after = after, dest = d.name } }
                    end
                end
            end
        end
    end
    if best and (not t.walk or best.minutes < t.walk) then
        t.via, t.minutes, t.fm, t.flight = "flight", best.minutes, best.fm, best.flight
    end
    return t
end

-- "12 min by flight from Crossroads" | "8 min on foot" | "far"
function LP:TravelText(t)
    if t.via == "flight" and t.minutes then return string.format("%.0f min by flight from %s", t.minutes, t.flight.from) end
    if t.minutes then return string.format("%.0f min on foot", t.minutes) end
    return "far"
end

-- ---------------------------------------------------------------------------
-- Zones: where to go when this map is done
-- ---------------------------------------------------------------------------
-- rows = { { mapID, name, n, xp, x, y, giver, yards, minutes, via, walk, fm, flight, score, here }, ... } best first:
-- the nearest giver by straight line, then the travel to it. Cached five minutes per level.
function LP:Zones(force)
    local QDB = FO.QuestDB
    if not (QDB and QDB.available) then return {} end
    local level = Level()
    local z = self.zoneCache
    if z and z.level == level and not force and GetTime() - z.at < 300 then return z.rows end
    local s = self.db.settings
    local inLog = QDB:InLogSet()
    local pmap, px, py = U.PlayerPosition()
    local byMap = {}
    for _, qid in ipairs(QDB:InBand(level, s.zoneBelow, s.zoneAbove, false)) do
        local q = QDB:Quest(qid)
        if q and QDB:Available(q, level, inLog) then
            local xp = self:RewardXP(qid, q.level)
            local value = (xp or 0) * self:Fade(q.level, level)
            local seen = {}
            for _, st in ipairs(QDB:Starters(qid)) do
                if not seen[st.mapID] then
                    seen[st.mapID] = true
                    local row = byMap[st.mapID]
                    if not row then row = { mapID = st.mapID, name = U.MapName(st.mapID), n = 0, xp = 0 } byMap[st.mapID] = row end
                    row.n = row.n + 1
                    row.xp = row.xp + value
                    local d = pmap and px and U.WorldYards(pmap, px, py, st.mapID, st.x, st.y) or nil
                    if not row.giver or (d and (not row.yards or d < row.yards)) then row.x, row.y, row.giver, row.yards = st.x, st.y, st.label, d end
                end
            end
        end
    end
    local rows = {}
    for _, row in pairs(byMap) do
        local t = self:Travel(pmap, px, py, row.mapID, row.x, row.y)
        row.yards, row.minutes, row.via, row.walk, row.fm, row.flight = t.yards, t.minutes, t.via, t.walk, t.fm, t.flight
        -- a zone half an hour away is worth half
        row.score = row.xp / (1 + (row.minutes or 30) / 30)
        row.here = row.mapID == pmap
        rows[#rows + 1] = row
    end
    table.sort(rows, function(a, b) if a.score ~= b.score then return a.score > b.score end return a.n > b.n end)
    self.zoneCache = { level = level, at = GetTime(), rows = rows }
    return rows
end

function LP:NextZone()
    local pmap = U.PlayerPosition()
    for _, row in ipairs(self:Zones()) do
        if row.mapID ~= pmap and row.n > 0 then return row end
    end
end

-- ---------------------------------------------------------------------------
-- Training and the hearth
-- ---------------------------------------------------------------------------
-- What the character has done is kept per character in the planner's account db: the level last
-- trained at (TRAINER_CLOSED) and the hearth step answered (HEARTHSTONE_BOUND). Nothing else is saved.
local TRAIN_YARDS = 400

function LP:CharState()
    local key = FO.charKey or U.CharKey()
    local c = self.db.chars[key]
    if not c then c = {} self.db.chars[key] = c end
    return c
end

-- Vanilla trainers teach new ranks every even level: the level your trainer has something for
local function TrainLevel(level) return level - level % 2 end

-- A Train step when the current even level is above the one last trained at and a trainer of your
-- class stands on this map within TRAIN_YARDS of a loop stop (of you, when the loop is empty).
-- Returns the step and the index of the stop it follows (0 for none).
function LP:TrainStep(mapID, stops, px, py)
    local QDB = FO.QuestDB
    if not (QDB and QDB.available) then return nil end
    local level = TrainLevel(Level())
    if level < 2 or level <= (self:CharState().trainedAt or 0) then return nil end
    local best, bestD, after
    for _, t in ipairs(QDB:Trainers(mapID, FO.Player.classLocal)) do
        if #stops == 0 then
            local d = px and Yards(mapID, px, py, t.x, t.y) or nil
            if d and d <= TRAIN_YARDS and (not bestD or d < bestD) then best, bestD, after = t, d, 0 end
        else
            for i, st in ipairs(stops) do
                local d = Yards(mapID, st.x, st.y, t.x, t.y)
                if d <= TRAIN_YARDS and (not bestD or d < bestD) then best, bestD, after = t, d, i end
            end
        end
    end
    if not best then return nil end
    return { kind = "train", key = "train:" .. level, npc = best.name, npcID = best.id, mapID = mapID, x = best.x, y = best.y, quests = {},
             short = best.name, label = "Train at " .. best.name, note = string.format("level %d spells", level), leg = bestD, level = level }, after
end

local function BindNames(bind, name)
    return bind ~= "" and type(name) == "string" and name ~= "" and bind:lower():find(name:lower(), 1, true) ~= nil
end

-- A Set hearth step for the map you are about to leave for (the zone step, else the first step when it
-- is a turn-in elsewhere): when your bind location names neither that map nor the inn's subzone, the
-- step has not been answered since it was shown, and an innkeeper stands there. Nearest inn to where
-- the plan goes on that map.
function LP:HearthStep(dest, dx, dy)
    local QDB = FO.QuestDB
    if not (QDB and QDB.available and dest) then return nil end
    local bind = U.Str(GetBindLocation and GetBindLocation()) or ""
    if BindNames(bind, U.MapName(dest)) then return nil end
    local best, bestD
    for _, inn in ipairs(QDB:Innkeepers(dest)) do
        local d = dx and Yards(dest, dx, dy, inn.x, inn.y) or 0
        if not bestD or d < bestD then best, bestD = inn, d end
    end
    if not best then return nil end
    local place = Place(best)
    if BindNames(bind, place) then return nil end
    local h = self:CharState().hearth
    if h and h.mapID == dest and h.was ~= bind then return nil end   -- answered: the bind changed after the step was shown
    self.hearthShown = { mapID = dest, bind = bind }
    return { kind = "hearth", key = "hearth:" .. dest, npc = best.name, npcID = best.id, mapID = dest, x = best.x, y = best.y, quests = {}, place = place,
             short = best.name .. " in " .. place, label = "Set hearth at " .. best.name,
             note = place .. " inn; your hearth is at " .. (bind ~= "" and bind or "nowhere") }
end

-- ---------------------------------------------------------------------------
-- Steps
-- ---------------------------------------------------------------------------
-- step = { kind = "pickup"|"do"|"turnin"|"away"|"fly"|"zone"|"train"|"hearth"|"leave"|"grind", key, mapID, x, y, short, label (with verb), leg,
--          quests = { [qid] = title }, note, xp, stop (router stop, on-map kinds),
--          chain = { { id, name, xp, giver, same }, ... } and chainXP on a turn-in that unlocks follow-ups here,
--          border = true on a pickup over the border (mapID is the neighbouring map, leg the world yards from you),
--          with = the leave step's key on the travel steps that go with it (Skip and Back move them together),
--          grind = the spot (GrindSpot) and toLevel on a grind step; its xp is what the next level needs }
local function SortedKeys(t) local k = {} for key in pairs(t or {}) do k[#k + 1] = tostring(key) end table.sort(k) return k end

local function StopKey(st)
    if st.kind == "objective" then return "do:" .. table.concat(SortedKeys(st.objs), ",") end
    return st.kind .. ":" .. table.concat(SortedKeys(st.quests), ",")
end

local VERB = { pickup = "Pick up", ["do"] = "Do", turnin = "Turn in", away = "Pick up", fly = "Fly to", zone = "Go to", train = "Train", hearth = "Set hearth", leave = "Leave for", grind = "Grind" }

function LP:StepFromStop(st)
    local step = { kind = st.kind == "objective" and "do" or st.kind, key = StopKey(st), mapID = st.mapID, x = st.x, y = st.y,
                   short = st.short, label = st.label, leg = st.leg, quests = st.quests, stop = st, npc = st.npc }
    if st.kind == "pickup" then
        local xp, n = 0, 0
        for qid in pairs(st.quests) do local v = self:RewardXP(qid, FO.QuestDB and FO.QuestDB:Quest(qid) and FO.QuestDB:Quest(qid).level) if v then xp = xp + v n = n + 1 end end
        step.xp = n > 0 and xp or nil
    elseif st.kind == "turnin" then
        local xp, n = 0, 0
        for qid in pairs(st.quests) do local v = self:RewardXP(qid) if v then xp = xp + v n = n + 1 end end
        step.xp = n > 0 and xp or nil
        self:AddChain(step)
    end
    return step
end

-- The steps that take you to a zone: the flight master first when the flight beats walking, then the
-- zone step pointing at the giver on arrival. Appended to `into`.
function LP:ZoneSteps(zone, mapID, px, py, level, into)
    if zone.via == "flight" then
        local fm, fl = zone.fm, zone.flight
        into[#into + 1] = { kind = "fly", key = "fly:" .. zone.mapID, mapID = mapID, x = fm.x, y = fm.y, npc = fm.name, npcID = fm.id, quests = {},
                            short = zone.name .. " from " .. fm.name, label = "Fly to " .. zone.name, dest = zone.name, zone = zone, leg = Yards(mapID, px, py, fm.x, fm.y),
                            note = string.format("flight ~%.0f min (%s), then ~%.0f min on foot", fl.seconds / 60, fl.learned and "learned" or "estimated", fl.after) }
    end
    into[#into + 1] = { kind = "zone", key = "zone:" .. zone.mapID, mapID = zone.mapID, x = zone.x, y = zone.y, quests = {},
                        short = zone.name, label = "Go to " .. zone.name, xp = zone.xp, zone = zone,
                        note = string.format("%d quests for level %d, ~%.0f xp; nearest giver %s%s", zone.n, level, zone.xp, zone.giver or "?",
                                             zone.yards and string.format(", %.0f yd", zone.yards) or "") }
end

-- ---------------------------------------------------------------------------
-- Leaving early: what is left here against the best other zone
-- ---------------------------------------------------------------------------
-- Here pays its turn-in steps on this map (the log's rewards and their chains, chosen pickups counted once,
-- as their value) over the loop's yards at the running pace, the chosen pickups' minutes and the time
-- QuestEfficiency has measured for the log's open kill and drop objectives; a minute at least. The other
-- zone pays its xp on offer over the travel there and its quests at the median minutes of this map's
-- candidates (six when there are none). The Leave step needs the zone to pay leaveMargin times what
-- here does (/fo guide leave, off never suggests) and three quests at least. Once shown by the full
-- margin it stays for five minutes while the zone still pays more than here, so the suggestion does not
-- flap between replans.
local LEAVE_QUESTS = 3
local LEAVE_HOLD = 300
local QUEST_MINUTES = 6

-- Returns xp per minute and { xp, minutes, walk, pickups, kills } (minutes by part)
function LP:HereRate(mapID, steps, cands, chosen, total)
    local xp, walk, pickups, kills = 0, total / RUN, 0, 0
    for _, st in ipairs(steps) do
        if st.kind == "turnin" and st.mapID == mapID then
            for qid in pairs(st.quests) do if not chosen[qid] then xp = xp + (self:RewardXP(qid) or 0) end end
            xp = xp + (st.chainXP or 0)
        end
    end
    for _, c in ipairs(cands) do if chosen[c.id] then xp = xp + c.value pickups = pickups + c.minutes end end
    local QE = FO:GetModule("Quest.QuestEfficiency")
    for _, est in ipairs(QE and QE.ActiveEstimates and QE:ActiveEstimates() or {}) do
        if est.expTime then kills = kills + est.expTime / 60 end
    end
    local minutes = math.max(1, walk + pickups + kills)
    return xp / minutes, { xp = xp, minutes = minutes, walk = walk, pickups = pickups, kills = kills }
end

-- Returns xp per minute after travel and { xp, minutes, travel, per (minutes a quest is assumed to take) }
function LP:ThereRate(zone, cands)
    local mins = {}
    for _, c in ipairs(cands) do mins[#mins + 1] = c.minutes end
    local per = U.Median(mins) or QUEST_MINUTES
    local travel = zone.minutes or 30
    local minutes = math.max(1, travel + zone.n * per)
    return zone.xp / minutes, { xp = zone.xp, minutes = minutes, travel = travel, per = per }
end

-- The Leave step and the zone it goes to when the best other zone beats what is left here, else nil.
-- Also returns the comparison for plan.leave: { here, there, ratio, margin, held, zone, hereBy, thereBy }.
function LP:LeaveEarly(mapID, px, py, steps, cands, chosen, total)
    local margin = self.db.settings.leaveMargin
    if not margin or margin <= 0 then self.leaveMemo = nil return nil end
    local zone = self:NextZone()
    if not (zone and zone.n >= LEAVE_QUESTS and zone.xp > 0) then return nil end
    local here, hereBy = self:HereRate(mapID, steps, cands, chosen, total)
    if here <= 0 then return nil end   -- nothing here can be valued, so nothing to compare
    local there, thereBy = self:ThereRate(zone, cands)
    local ratio = there / here
    local memo = self.leaveMemo
    local held = memo and memo.mapID == mapID and memo.dest == zone.mapID and GetTime() - memo.at < LEAVE_HOLD
    if ratio >= margin then self.leaveMemo = { mapID = mapID, dest = zone.mapID, at = GetTime() }
    elseif not (held and ratio >= 1) then return nil end
    local away = zone.minutes and string.format("%.0f min away %s", zone.minutes, zone.via == "flight" and "by flight" or "on foot") or "far away"
    local st = { kind = "leave", key = "leave:" .. zone.mapID, quests = {}, zone = zone, short = zone.name, label = "Nothing here beats " .. zone.name,
                 note = string.format("~%.0f xp on offer, %s; here pays ~%.0f xp/min, there ~%.0f", zone.xp, away, here, there) }
    if zone.via == "flight" then
        st.mapID, st.x, st.y, st.npc = mapID, zone.fm.x, zone.fm.y, zone.fm.name
        st.leg = Yards(mapID, px, py, st.x, st.y)
    else
        st.mapID, st.x, st.y, st.npc, st.leg = zone.mapID, zone.x, zone.y, zone.giver, zone.yards
    end
    return st, zone, { here = here, there = there, ratio = ratio, margin = margin, held = ratio < margin, zone = zone, hereBy = hereBy, thereBy = thereBy }
end

-- ---------------------------------------------------------------------------
-- Grinding: the fallback when no quest pays
-- ---------------------------------------------------------------------------
-- The grind spot comes from your own kills: a mob in the mob database with a recorded kill point on
-- this map (FarmingEfficiency's spawn points, else QuestieDB's spawns for a mob you killed elsewhere),
-- its level from GRIND_BELOW under yours to GRIND_ABOVE over, ranked by xp per second of fighting (xp
-- a kill over the measured time to kill), by xp a kill when no fight was timed. Its xp per hour is the
-- xp a kill over the gap between kills: the mob's own measured gap, else the median inter-kill gap of
-- this session, else the time to kill plus ten seconds, else GRIND_GAP.
-- A Grind step heads the plan when the spot pays leaveMargin times (GRIND_MARGIN when leaving early
-- is off) both the best pickup's xp per minute and what is left here, and more than the leave zone
-- would after travel when there is one; on a dry map it goes before the zone step when there is no
-- zone to go to, the zone pays less after the travel than the grind, or the zone is more than
-- grindMinutes away. /fo guide grind <minutes|off>; off never adds the step.
local GRIND_BELOW, GRIND_ABOVE = 4, 2
local GRIND_GAP = 20
local GRIND_MARGIN = 1.5

-- spot = { npcID, name, level, mapID, x, y (the nearest recorded point to you), xph, xpk, kills, ttk, xps, gap, gapSource,
--          yards, minutes (on foot) }, nil when nothing qualifies
function LP:GrindSpot(mapID, px, py, level)
    local MD, FE, XT, QDB = FO:GetModule("Grinding.MobDatabase"), FO:GetModule("Grinding.FarmingEfficiency"), FO:GetModule("Grinding.XPTracker"), FO.QuestDB
    if not (MD and MD.db and mapID) then return nil end
    level = level or Level()
    local hasDB = QDB and QDB.available
    local function nearest(points)
        local x, y, d
        for _, p in ipairs(points or {}) do
            if p[1] == mapID and p[2] and p[3] then
                local dd = px and Yards(mapID, px, py, p[2], p[3]) or 0
                if not d or dd < d then x, y, d = p[2], p[3], dd end
            end
        end
        return x, y, d
    end
    local best, bestM
    for id, m in pairs(MD.db.mobs) do
        if type(id) == "number" and (m.kills or 0) > 0 and (m.xp or 0) > 0 then
            local lv = U.Num(m.level)
            if not lv and hasDB then local lo, hi = QDB:NpcLevels(id) lv = hi or lo end
            if lv and lv >= level - GRIND_BELOW and lv <= level + GRIND_ABOVE then
                local sp = FE and FE.db and FE.db.spawns[id]
                local x, y, d = nearest(sp and sp.points)
                if not x and hasDB then x, y, d = nearest(QDB:NpcSpawns(id)) end
                if x then
                    local mt = MD:Metrics(id, m)
                    local better
                    if not best then better = true
                    elseif mt.xpPerSec and bestM.xpPerSec then better = mt.xpPerSec > bestM.xpPerSec
                    elseif mt.xpPerSec or bestM.xpPerSec then better = mt.xpPerSec ~= nil
                    else better = mt.xpk > bestM.xpk end
                    if better then
                        best = { npcID = id, name = m.name or (sp and sp.name) or (hasDB and QDB:NpcName(id)) or ("npc " .. id), level = lv, mapID = mapID, x = x, y = y,
                                 xpk = mt.xpk, kills = mt.kills, ttk = mt.ttk, xps = mt.xpPerSec, yards = d, minutes = d / RUN }
                        bestM = mt
                    end
                end
            end
        end
    end
    if not best then return nil end
    local gap, src = bestM.gap, "measured on this mob"
    if not gap then gap, src = XT and XT.InterKillGap and XT:InterKillGap() or nil, "your recent pace" end
    if not gap and best.ttk then gap, src = best.ttk + 10, "its kill time plus ten seconds" end
    if not gap then gap, src = GRIND_GAP, "assumed" end
    best.gap, best.gapSource = gap, src
    best.xph = 3600 * best.xpk / gap
    return best
end

-- The step for a spot; cmp is the comparison it was chosen by (plan.grind)
function LP:GrindStep(spot, level, cmp)
    local have, max = U.Num(UnitXP and UnitXP("player")), U.Num(UnitXPMax and UnitXPMax("player"))
    local need = have and max and max > have and (max - have) or nil
    local tail
    if cmp.why == "dry" then
        if cmp.zone then tail = string.format("nothing left to quest here, %s is %s", cmp.zone.name, cmp.zone.minutes and string.format("%.0f min away", cmp.zone.minutes) or "far")
        else tail = "nothing left to quest here and no zone to go to" end
    else
        tail = string.format("questing here pays ~%.0f xp/min", cmp.here or 0)
    end
    return { kind = "grind", key = "grind:" .. spot.npcID, mapID = spot.mapID, x = spot.x, y = spot.y, npc = spot.name, quests = {}, grind = spot, leg = spot.yards,
             short = string.format("%s (L%.0f)", spot.name, spot.level), label = string.format("Grind %s until level %.0f", spot.name, level + 1), toLevel = level + 1, xp = need,
             note = string.format("~%.0f xp/hr from your kills (%.0f kills), %.0f min away; %s", spot.xph, spot.kills, spot.minutes, tail) }
end

-- Whether to grind here. Returns the step and the comparison for plan.grind:
-- { spot, gpm (xp per minute), why = "beats" | "dry", margin, here, hereBy, best, zone, there (the zone's rate after travel) }.
-- leave is the leave-early comparison when a Leave step is on the table.
function LP:GrindEarly(mapID, px, py, level, steps, cands, chosen, total, best, dry, zone, leave)
    local s = self.db.settings
    local minutes = s.grindMinutes or 0
    if minutes <= 0 then return nil end
    local spot = self:GrindSpot(mapID, px, py, level)
    if not spot then return nil end
    local gpm = spot.xph / 60
    local cmp = { spot = spot, gpm = gpm, zone = zone, minutes = minutes }
    if dry then
        cmp.why = "dry"
        if zone and zone.xp > 0 then cmp.there = self:ThereRate(zone, cands) end
        if zone and zone.minutes and zone.minutes <= minutes and (cmp.there or 0) >= gpm then return nil end
    else
        local margin = (s.leaveMargin or 0) > 0 and s.leaveMargin or GRIND_MARGIN
        cmp.why, cmp.margin, cmp.best = "beats", margin, best or 0
        if gpm < margin * (best or 0) then return nil end   -- the cheap bar first; HereRate reads the drop trackers
        local here, hereBy = self:HereRate(mapID, steps, cands, chosen, total)
        cmp.here, cmp.hereBy = here, hereBy
        if gpm < margin * here then return nil end
        if leave then
            cmp.there = leave.there
            if leave.there >= gpm then return nil end
        end
    end
    return self:GrindStep(spot, level, cmp), cmp
end

-- Build the plan. Returns the plan, or nil and a reason.
function LP:Plan()
    local QDB, RP, QT = FO.QuestDB, FO.Router, FO:GetModule("Quest.QuestTracker")
    local mapID, px, py = U.PlayerPosition()
    if not (mapID and px) then return nil, "no position" end
    local s = self.db.settings
    local hasDB = QDB and QDB.available
    local level = Level()

    -- 1. candidates
    local cands = self:Candidates(mapID, px, py)
    local chosen, leaving, n = {}, {}, 0
    local best = cands[1] and cands[1].score or 0
    for _, c in ipairs(cands) do
        if not c.why then
            if c.elsewhere then if not c.map then leaving[#leaving + 1] = c end
            elseif n >= (s.maxPickups or 12) then c.why = "enough pickups already"
            elseif c.score < best * (s.minShare or 0.1) then c.why = "poor xp for the time"
            else chosen[c.id] = true n = n + 1 end
        end
    end

    -- 2. the loop on this map: log quests plus the chosen pickups
    local steps, loop, offMap, total = {}, nil, {}, 0
    if RP and RP.Plan then
        local plan, err, info = RP:Plan({ pickups = hasDB and n > 0, filter = chosen, detached = true })
        if plan then
            loop = plan
            offMap = plan.offMap or {}
            total = plan.total or 0
            for _, st in ipairs(plan.stops) do steps[#steps + 1] = self:StepFromStop(st) end
        elseif info then
            offMap = info.offMap or {}
        end
    end

    -- 3. a new even level with a trainer near the loop: train when you pass by
    local train, after = self:TrainStep(mapID, steps, px, py)
    if train then table.insert(steps, after + 1, train) end

    -- 3b. pickups over the border: the chosen candidates on neighbouring maps, one step per giver, nearest first
    local border, byGiver = {}, {}
    for _, c in ipairs(cands) do
        if c.map and chosen[c.id] then
            local key = "pickup:" .. c.map .. ":" .. (c.giver or "?")
            local st = byGiver[key]
            if not st then
                st = { kind = "pickup", key = key, mapID = c.map, x = c.x, y = c.y, npc = c.giver, quests = {}, titles = {}, border = true, leg = c.dist,
                       note = "over the border in " .. U.MapName(c.map) }
                byGiver[key] = st
                border[#border + 1] = st
            end
            st.quests[c.id] = c.name
            st.titles[#st.titles + 1] = c.name
            if c.xp then st.xp = (st.xp or 0) + c.xp end
            if c.dist < st.leg then st.leg, st.x, st.y = c.dist, c.x, c.y end
        end
    end
    table.sort(border, function(a, b) return a.leg < b.leg end)
    for _, st in ipairs(border) do
        table.sort(st.titles)
        st.short = table.concat(st.titles, ", ") .. " from " .. (st.npc or "?")
        st.label = "Pick up " .. st.short
        steps[#steps + 1] = st
    end

    -- 4. turn-ins elsewhere, grouped by map
    local away = {}
    for _, o in ipairs(offMap) do
        local rec = QT and QT.db.quests[o.qid]
        local f = rec and rec.turnin and rec.turnin.mapID and rec.turnin.x and { mapID = rec.turnin.mapID, x = rec.turnin.x, y = rec.turnin.y, label = rec.turnin.npcName }
        if not f and hasDB then f = QDB:Finishers(o.qid)[1] end
        if f then
            local key = "turnin:" .. f.mapID .. ":" .. (f.label or "?")
            local st = away[key]
            if not st then
                st = { kind = "turnin", key = key, mapID = f.mapID, x = f.x, y = f.y, npc = f.label, quests = {}, titles = {}, elsewhere = true }
                away[key] = st
                steps[#steps + 1] = st
            end
            st.quests[o.qid] = o.title
            st.titles[#st.titles + 1] = o.title
        end
    end
    for _, st in pairs(away) do
        table.sort(st.titles)
        st.short = table.concat(st.titles, ", ") .. " to " .. (st.npc or "?") .. " in " .. U.MapName(st.mapID)
        st.label = "Turn in " .. st.short
        local xp, nn = 0, 0
        for qid in pairs(st.quests) do local v = self:RewardXP(qid) if v then xp = xp + v nn = nn + 1 end end
        st.xp = nn > 0 and xp or nil
        self:AddChain(st)
    end

    -- 5. nothing left here: quests that lead away, a grind when the next zone is far or pays less, then the
    --    next zone. Something left, but another zone pays better per minute after the travel: say so first,
    --    the zone's steps with it, the rest after; a grind spot that pays better still takes the leave's place
    local dry = (not loop or #loop.stops == 0) and n == 0
    local zone, leave, grind, front = nil, nil, nil, {}
    if dry then
        if hasDB then
            table.sort(leaving, function(a, b) return a.dist < b.dist end)
            for _, c in ipairs(leaving) do
                steps[#steps + 1] = { kind = "away", key = "away:" .. c.id, mapID = mapID, x = c.x, y = c.y, npc = c.giver, quests = { [c.id] = c.name },
                                      short = c.name .. " from " .. (c.giver or "?"), label = "Pick up " .. c.name, xp = c.xp, note = "leads to " .. c.elsewhere, leg = c.dist }
            end
            zone = self:NextZone()
        end
        local g, gcmp = self:GrindEarly(mapID, px, py, level, steps, cands, chosen, total, best, true, zone)
        if g then steps[#steps + 1] = g grind = gcmp end
        if zone then self:ZoneSteps(zone, mapID, px, py, level, steps) end
    else
        local st, z, cmp
        if hasDB then st, z, cmp = self:LeaveEarly(mapID, px, py, steps, cands, chosen, total) end
        local g, gcmp = self:GrindEarly(mapID, px, py, level, steps, cands, chosen, total, best, false, z, cmp)
        if g and st and self:Parked(g.key) then
            -- the grind was skipped: the leave suggestion takes its place until it comes back
            gcmp.parked = true
            table.insert(steps, 1, g)
            g = nil
        end
        if g then
            grind = gcmp
            front[1] = g
        elseif st then
            zone, leave, grind = z, cmp, gcmp
            front[1] = st
            self:ZoneSteps(zone, mapID, px, py, level, front)
        end
    end

    -- 6. leaving for a map your hearth is not on: set it at the inn on arrival
    self.hearthShown = nil
    local first = steps[1]
    local hearth
    if zone then hearth = self:HearthStep(zone.mapID, zone.x, zone.y)
    elseif first and first.kind == "turnin" and first.elsewhere then hearth = self:HearthStep(first.mapID, first.x, first.y) end
    if hearth then
        if leave then front[#front + 1] = hearth
        else table.insert(steps, zone and #steps + 1 or 2, hearth) end
    end
    if front[1] then
        for i = 2, #front do front[i].with = front[1].key end
        for i = #front, 1, -1 do table.insert(steps, 1, front[i]) end
    end

    local xp = 0
    for _, st in ipairs(steps) do if st.kind == "turnin" and st.xp then xp = xp + st.xp end end
    for _, c in ipairs(cands) do if chosen[c.id] then xp = xp + c.value end end
    local plan = { steps = steps, mapID = mapID, px = px, py = py, at = GetTime(), cands = cands, chosen = chosen, loop = loop, offMap = offMap, dry = dry, zone = zone,
                   leave = leave, grind = grind, xp = xp, total = total, level = level, hasDB = hasDB }
    for i, st in ipairs(steps) do st.num = i end
    return plan
end

-- ---------------------------------------------------------------------------
-- Current step, skips, replanning
-- ---------------------------------------------------------------------------
local function Parked(self, key)
    local t = self.parked[key]
    if not t then return false end
    if GetTime() - t > (self.db.settings.parkMinutes or 10) * 60 then self.parked[key] = nil return false end
    return true
end
LP.Parked = Parked

-- The step to do now. The last one pointed at stays current while it is still in the plan, so a
-- replan while you walk does not flip the arrow between two stops of similar distance.
function LP:Current()
    local plan = self.plan
    if not plan then return nil end
    if self.currentKey then
        for _, st in ipairs(plan.steps) do if st.key == self.currentKey and not Parked(self, st.key) then return st end end
    end
    for _, st in ipairs(plan.steps) do
        if not Parked(self, st.key) then self.currentKey = st.key return st end
    end
    self.currentKey = nil
    return nil
end

-- Steps after the current one, in plan order, skipped ones left out
function LP:Upcoming(limit)
    local out, cur = {}, self:Current()
    if not self.plan then return out end
    for _, st in ipairs(self.plan.steps) do
        if st ~= cur and not Parked(self, st.key) then out[#out + 1] = st if limit and #out >= limit then break end end
    end
    return out
end

-- Rebuild the plan. Returns true when the current step changed. FO_GUIDE_PLANNED fires when the
-- list of steps differs from the last plan (the map overlay redraws on it).
function LP:Replan(reason)
    -- after a Reset nothing is current, and the old plan must not make its first step sticky again
    local before = self.currentKey and self:Current() or nil
    local plan, err = self:Plan()
    self.plan = plan
    self.err = err
    local after = self:Current()
    local changed = (before and before.key) ~= (after and after.key)
    local keys = {}
    for _, st in ipairs(plan and plan.steps or {}) do keys[#keys + 1] = st.key end
    local sig = (plan and plan.mapID or 0) .. "|" .. table.concat(keys, "|")
    if sig ~= self.lastSig then self.lastSig = sig FO:Fire("FO_GUIDE_PLANNED", plan) end
    return changed, after
end

-- The travel steps that go with a leave step (its zone, flight and hearth) park and return with it
local function WithKey(self, key, fn)
    for _, st in ipairs(self.plan and self.plan.steps or {}) do if st.with == key then fn(st.key) end end
end

function LP:Skip()
    local st = self:Current()
    if not st then return nil end
    local now = GetTime()
    self.parked[st.key] = now
    if st.kind == "leave" then WithKey(self, st.key, function(k) self.parked[k] = now end) end
    self.skipOrder[#self.skipOrder + 1] = st.key
    self.currentKey = nil
    return st
end

function LP:Back()
    local key = table.remove(self.skipOrder)
    if not key then return nil end
    self.parked[key] = nil
    WithKey(self, key, function(k) self.parked[k] = nil end)
    self.currentKey = key
    return self:Current()
end

function LP:Reset()
    self.parked, self.skipOrder, self.currentKey, self.zoneCache, self.chains = {}, {}, nil, nil, nil
    if FO.QuestDB and FO.QuestDB.InvalidateScan then FO.QuestDB:InvalidateScan() end
end

-- ---------------------------------------------------------------------------
-- Text
-- ---------------------------------------------------------------------------
local function Gold(plain, s) return plain and s or ("|cffffd100" .. s .. "|r") end

function LP:StepText(st, plain)
    local coords = st.x and string.format(" (%.1f, %.1f)", st.x * 100, st.y * 100) or ""
    if st.kind == "pickup" or st.kind == "away" then
        local titles = {}
        for _, t in pairs(st.quests) do titles[#titles + 1] = t end
        table.sort(titles)
        local what = #titles > 1 and string.format("%d quests", #titles) or (titles[1] or "?")
        return string.format("Pick up %s from %s%s%s", Gold(plain, what), st.npc or "?", st.border and (" in " .. U.MapName(st.mapID)) or "", coords)
    elseif st.kind == "do" then
        return "Do " .. Gold(plain, st.short or "?")
    elseif st.kind == "turnin" then
        local titles = {}
        for _, t in pairs(st.quests) do titles[#titles + 1] = t end
        table.sort(titles)
        local what = #titles > 1 and string.format("%d quests", #titles) or (titles[1] or "?")
        return string.format("Turn in %s to %s%s%s", Gold(plain, what), st.npc or "?", st.elsewhere and (" in " .. U.MapName(st.mapID)) or "", coords)
    elseif st.kind == "zone" then
        return "Go to " .. Gold(plain, st.short or "?")
    elseif st.kind == "fly" then
        return "Fly to " .. Gold(plain, st.dest or st.short or "?") .. " from " .. (st.npc or "?") .. coords
    elseif st.kind == "train" then
        return "Train at " .. Gold(plain, st.npc or "?") .. coords
    elseif st.kind == "hearth" then
        return "Set hearth at " .. Gold(plain, st.npc or "?") .. " in " .. (st.place or U.MapName(st.mapID)) .. coords
    elseif st.kind == "leave" then
        return "Nothing here beats " .. Gold(plain, st.short or "?")
    elseif st.kind == "grind" then
        return "Grind " .. Gold(plain, st.npc or "?") .. " until level " .. string.format("%.0f", st.toLevel or 0) .. coords
    end
    return st.label or "?"
end

-- Short label for the direction arrow
function LP:ArrowLabel(st)
    if st.kind == "pickup" or st.kind == "away" then return "Pick up: " .. (st.npc or "?")
    elseif st.kind == "turnin" then return "Turn in: " .. (st.npc or "?")
    elseif st.kind == "zone" then return "Go to: " .. (st.short or "?")
    elseif st.kind == "fly" then return "Fly: " .. (st.npc or "?")
    elseif st.kind == "train" then return "Train: " .. (st.npc or "?")
    elseif st.kind == "hearth" then return "Hearth: " .. ((st.npc or "?"):gsub("^Innkeeper ", ""))
    elseif st.kind == "leave" then return "Leave for: " .. (st.short or "?")
    elseif st.kind == "grind" then return "Grind: " .. (st.npc or "?") end
    return st.short or st.label or "?"
end

-- The second line under a step: what it pays, how far, what is in it
function LP:StepDetail(st)
    local parts = {}
    if st.xp then parts[#parts + 1] = string.format("~%.0f xp", st.xp) end
    if st.leg and st.leg > 0 then parts[#parts + 1] = string.format("%.0f yd", st.leg) end
    if (st.kind == "pickup" or st.kind == "turnin") and U.Count(st.quests) > 1 then
        local titles = {}
        for _, t in pairs(st.quests) do titles[#titles + 1] = t end
        table.sort(titles)
        parts[#parts + 1] = U.Trunc(table.concat(titles, ", "), 60)
    end
    if st.kind == "do" then
        local G = FO.Guide
        local lines = {}
        for qid in pairs(st.quests) do
            local p = G and G.Progress and G:Progress({ "C", qid })
            if p then lines[#lines + 1] = p end
        end
        if #lines > 0 then parts[#parts + 1] = U.Trunc(table.concat(lines, "; "), 70) end
    end
    for _, f in ipairs(st.chain or {}) do parts[#parts + 1] = ChainText(f) end
    if st.note then parts[#parts + 1] = st.note end
    return #parts > 0 and table.concat(parts, "  ") or nil
end

-- Lines for the guide window and the HUD Guide tab
function LP:Lines()
    local out = {}
    local plan = self.plan
    if not plan then
        out[1] = "|cffaaaaaaLive route|r  " .. (self.err or "no plan yet") .. ". /fo guide sync retries."
        return out
    end
    local cur = self:Current()
    local n = #plan.steps
    out[#out + 1] = string.format("|cffaaaaaaLive route, %s|r  %d steps, ~%.0f xp%s%s", U.MapName(plan.mapID), n, plan.xp or 0,
        plan.total > 0 and string.format(", %.0f yd", plan.total) or "", plan.hasDB and "" or "  |cffff8040no QuestieDB: log only|r")
    if not cur then
        out[#out + 1] = n > 0 and "Everything here is skipped. Back brings a step back." or (plan.dry and "Nothing on offer here and no zone to suggest. /fo guide zones." or "Nothing to do here yet.")
        return out
    end
    out[#out + 1] = self:StepText(cur)
    local d = self:StepDetail(cur)
    if d then out[#out + 1] = "|cffaaaaaa" .. d .. "|r" end
    for _, st in ipairs(self:Upcoming(3)) do out[#out + 1] = "|cff808080next: " .. self:StepText(st, true) .. "|r" end
    return out
end

-- The whole plan to chat
function LP:Print()
    local plan = self.plan
    if not plan then print("live route: %s", self.err or "no plan") return end
    print("Live route on %s at level %d: %d steps, ~%.0f xp%s", U.MapName(plan.mapID), plan.level, #plan.steps, plan.xp or 0,
          plan.total > 0 and string.format(", ~%.0f yd on this map", plan.total) or "")
    local cur = self:Current()
    for _, st in ipairs(plan.steps) do
        local mark = (cur and cur.key == st.key) and "|cffffd100>|r" or (Parked(self, st.key) and "|cff888888-|r" or " ")
        local d = self:StepDetail(st)
        print("%s%2d. %s%s", mark, st.num, self:StepText(st, true), d and ("  |cffaaaaaa" .. d .. "|r") or "")
    end
    local dropped = {}
    for _, c in ipairs(plan.cands) do if c.why then dropped[#dropped + 1] = string.format("%s (%s)", c.name, c.why) end end
    if #dropped > 0 then print("  left out: %s", table.concat(dropped, ", ")) end
    local lv = plan.leave
    if lv then print("  leave: here ~%.0f xp/min, %s ~%.0f xp/min after travel%s", lv.here, lv.zone.name, lv.there, lv.held and " (kept from the last plan)" or "") end
    local gr = plan.grind
    if gr then print("  grind: %s ~%.0f xp/min (~%.0f xp/hr from %.0f kills)%s", gr.spot.name, gr.gpm, gr.spot.xph, gr.spot.kills,
                     gr.parked and " (skipped; the leave suggestion stands in)" or gr.why == "dry" and " on a dry map" or "") end
    if not plan.hasDB then print("  QuestieDB is not installed: only your log is routed. Install it for pickups and zone suggestions.") end
end

-- Why the current step, and how every candidate scored
function LP:Why()
    local plan = self.plan
    if not plan then print("live route: %s", self.err or "no plan") return end
    local cur = self:Current()
    if cur then
        print("now: %s%s", self:StepText(cur, true), cur.leg and string.format(" (%.0f yd)", cur.leg) or "")
        if cur.kind == "pickup" and cur.border then
            print("  this giver stands over the border in %s, %.0f yards from you; the quest pays well enough per minute to fetch from here (/fo guide near <yards|off> sets the radius, now %.0f).",
                  U.MapName(cur.mapID), cur.leg or 0, self.db.settings.nearYards or 0)
        elseif cur.kind == "do" or cur.kind == "pickup" or cur.kind == "turnin" and not cur.elsewhere then
            print("  nearest stop of the loop that is ready: objectives come before their turn-in, pickups before their objectives.")
        elseif cur.kind == "turnin" then print("  the loop here is done; this turn-in is on another map.")
        elseif cur.kind == "away" then print("  nothing left on this map; this quest continues elsewhere, so take it before you go.")
        elseif cur.kind == "zone" then print("  nothing left on this map; this zone has the most xp on offer for your level%s.", cur.zone and cur.zone.via == "flight" and " (by flight)" or "")
        elseif cur.kind == "fly" then
            local z, fl = cur.zone, cur.zone and cur.zone.flight
            if z and fl then
                print("  nothing left on this map; %s pays the most for your level and the flight %s -> %s (~%.0f min, %s) gets you there in ~%.0f min against %s on foot.",
                      z.name, fl.from, fl.to, fl.seconds / 60, fl.learned and "a timed flight" or "estimated from the distance", z.minutes or 0,
                      z.walk and string.format("~%.0f min", z.walk) or "no known way")
            else print("  nothing left on this map; the flight is the faster way to the next zone.") end
        elseif cur.kind == "train" then print("  level %d has new ranks and this trainer is within %d yards of the loop; Skip parks it, closing a trainer window counts it done.", cur.level or 0, TRAIN_YARDS)
        elseif cur.kind == "hearth" then print("  the route leaves for %s and your hearth is not there; the inn nearest to where the plan goes.", U.MapName(cur.mapID))
        elseif cur.kind == "leave" then
            local lv = plan.leave
            if lv then
                print("  what is left here pays ~%.0f xp/min (~%.0f xp over ~%.0f min: %.0f walking, %.0f for the pickups, %.0f of measured kills); %s pays ~%.0f xp/min after travel (~%.0f xp, %d quests at ~%.0f min each, %.0f min to get there).",
                      lv.here, lv.hereBy.xp, lv.hereBy.minutes, lv.hereBy.walk, lv.hereBy.pickups, lv.hereBy.kills,
                      lv.zone.name, lv.there, lv.thereBy.xp, lv.zone.n, lv.thereBy.per, lv.thereBy.travel)
                print("  that is %.2fx; the bar is %.2fx (/fo guide leave <factor|off>)%s. Skip parks the suggestion and its travel steps for %d min.",
                      lv.ratio, lv.margin, lv.held and ", kept from the last plan while it still pays more than here" or "", self.db.settings.parkMinutes or 10)
            end
        elseif cur.kind == "grind" then
            local gr, sp = plan.grind, cur.grind
            if gr and sp then
                print("  %s pays ~%.0f xp/hr (~%.0f xp/min) from your own kills: ~%.0f xp a kill every ~%.0f s (%s) over %.0f kills, level %.0f against your %d.",
                      sp.name, sp.xph, gr.gpm, sp.xpk, sp.gap, sp.gapSource, sp.kills, sp.level, plan.level or Level())
                if gr.why == "dry" then
                    if gr.zone then
                        print("  nothing left on this map; %s is %s and would pay ~%.0f xp/min after travel, so grind here until level %.0f first (the zone goes first when it is within %.0f min and pays more; /fo guide grind <minutes|off>).",
                              gr.zone.name, gr.zone.minutes and string.format("~%.0f min away", gr.zone.minutes) or "far", gr.there or 0, cur.toLevel or 0, gr.minutes or 0)
                    else print("  nothing left on this map and no zone to suggest; grind here until level %.0f.", cur.toLevel or 0) end
                else
                    print("  what is left here pays ~%.0f xp/min and the best pickup ~%.0f; the grind has to pay %.2fx both (the leave bar, /fo guide leave)%s. Skip parks it for %d min, /fo guide grind off never suggests it.",
                          gr.here or 0, gr.best or 0, gr.margin or 0, gr.there and string.format(" and beats %s at ~%.0f xp/min after travel", gr.zone and gr.zone.name or "the next zone", gr.there) or "",
                          self.db.settings.parkMinutes or 10)
                end
            end
        end
        if cur.chain then
            local names = {}
            for _, f in ipairs(cur.chain) do names[#names + 1] = f.name end
            print("  chain: turning in here unlocks %s; ~%.0f xp of this step's value is that follow-up (same NPC or within %d yards).", table.concat(names, ", "), cur.chainXP or 0, CHAIN_YARDS)
        end
    else print("no current step.") end
    if #plan.cands == 0 then print("  no quests to pick up on this map%s.", plan.hasDB and "" or " (QuestieDB not installed)") return end
    local anyBorder = false
    for _, c in ipairs(plan.cands) do if c.map then anyBorder = true break end end
    print("  pickups on this map%s, best xp per minute first (level, reward, estimated minutes):", anyBorder and " and over the border [map]" or "")
    for i, c in ipairs(plan.cands) do
        if i > 15 then print("  ... %d more", #plan.cands - 15) break end
        local verdict = c.why and ("|cff888888" .. c.why .. "|r") or c.elsewhere and ("|cffaaaaaaleads to " .. c.elsewhere .. "|r") or "|cff80ff80chosen|r"
        local name = U.Trunc(c.name, 30) .. (c.map and (" [" .. U.MapName(c.map) .. "]") or "")
        print("  %-30s L%-2d %6s xp %4.0f min %5.0f/min  %s%s", name, c.level,
              c.xp and string.format("%s%.0f", c.src == "est" and "~" or "", c.xp) or "?", c.minutes, c.score, verdict, (c.chainXP or 0) > 0 and " |cffaaaaaa+ chain|r" or "")
        local arith = self:ObjectiveText(c.objs)
        if arith then print("    %s", arith) end
        for _, f in ipairs(c.chain or {}) do print("    %s", ChainText(f)) end
    end
end

function LP:PrintZones()
    local rows = self:Zones(true)
    if #rows == 0 then print("zones: nothing on offer for level %d%s.", Level(), (FO.QuestDB and FO.QuestDB.available) and "" or " (QuestieDB not installed)") return end
    print("Zones with quests for level %d (quests, xp on offer, travel; nearer counts for more):", Level())
    for i, r in ipairs(rows) do
        if i > 10 then break end
        print("  %-24s %3d quests  ~%6.0f xp  %s%s%s", U.Trunc(r.name, 24), r.n, r.xp, self:TravelText(r),
              r.yards and string.format(" (%.0f yd)", r.yards) or "", r.here and "  |cff80ff80(here)|r" or "")
    end
end

-- The NPC id behind a unit's GUID ("Creature-0-...-<id>-..."), nil for players and unknowns
local function UnitNpcID(unit)
    local guid = UnitGUID and UnitGUID(unit)
    return U.Num(type(guid) == "string" and guid:match("^Creature%-%d+%-%d+%-%d+%-%d+%-(%d+)%-"))
end

local function Reschedule()
    local G = FO.Guide
    if G and G.live and G.Schedule then G:Schedule() end
end

LP.events = {
    -- a trainer window closed: unless the database says it was another class's trainer, you trained at this level
    TRAINER_CLOSED = function(self)
        local QDB, id = FO.QuestDB, UnitNpcID("npc")
        if id and QDB and QDB.available and QDB:IsClassTrainer(id, FO.Player.classLocal) == false then return end
        local c = self:CharState()
        if Level() > (c.trainedAt or 0) then c.trainedAt = Level() Reschedule() end
    end,
    HEARTHSTONE_BOUND = function(self)
        local shown = self.hearthShown
        if shown then self:CharState().hearth = { mapID = shown.mapID, was = shown.bind } Reschedule() end
    end,
}

LP.messages = {
    FO_QUEST_ACCEPTED = function(self) self.chains = nil end,
    FO_QUEST_TURNED_IN = function(self) self.zoneCache, self.chains = nil, nil end,
    FO_LEVEL_UP = function(self) self.chains = nil end,
}
