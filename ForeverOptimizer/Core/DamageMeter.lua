local ADDON, FO = ...
local U = FO.Util
local print = FO:Printer("Core")

-- ===========================================================================
-- Blizzard's built-in damage meter (C_DamageMeter, the 12.x client; Forever
-- ships Blizzard_DamageMeter with a Camelot override). The client itself
-- tallies damage done, healing done and damage taken per source and per spell
-- for the current fight and for an overall session, pets folded into their
-- owners. Its getters hand back secret values while the player is in combat
-- and plain numbers outside it, so this adapter reads each fight once combat
-- has ended and publishes:
--   FO_DM_FIGHT(snap)     one closed fight (newest combat session)
--   FO_DM_OVERALL(snap)   the overall session as of that moment
--   FO_DM_RESET           Blizzard's meter was reset
-- snap = { id, duration, at, dmg, heal, taken,
--          rows   = { [guid] = { guid, name, class, mine, enemy, dmg, heal, taken } },
--          spells = { dmg = { [spellID] = { id, name, amount, pet } }, heal = { ... } } }
-- Grinding.Meter and Grinding.CombatStats take their amounts from here when the
-- combat log is missing (Forever) or hides its amounts; hit, crit and tick counts
-- still come from the UNIT_COMBAT feed.
-- ===========================================================================
local DM = FO:NewModule("Core.DamageMeter", {})
FO.DamageMeter = DM
DM.available, DM.reason = false, nil
DM.fights, DM.last, DM.overall, DM.lastID = 0, nil, nil, nil
DM.pending, DM.secretReads, DM.emptyReads = false, 0, 0

local TYPE = { dmg = 0, heal = 2, taken = 7 }     -- Enum.DamageMeterType: DamageDone, HealingDone, DamageTaken
local SESSION = { overall = 0, current = 1 }     -- Enum.DamageMeterSessionType
local ENEMY = 2                                  -- Enum.DamageMeterSourceDisplayType.Enemy
local SETTLE = 0.5                               -- seconds after combat ends before reading (the last update lands first)

local myGUID, settleTimer

local function API() return C_DamageMeter end

local function ReadEnums()
    local T, S, D = Enum and Enum.DamageMeterType, Enum and Enum.DamageMeterSessionType, Enum and Enum.DamageMeterSourceDisplayType
    if T then TYPE.dmg, TYPE.heal, TYPE.taken = T.DamageDone or TYPE.dmg, T.HealingDone or TYPE.heal, T.DamageTaken or TYPE.taken end
    if S then SESSION.overall, SESSION.current = S.Overall or SESSION.overall, S.Current or SESSION.current end
    if D then ENEMY = D.Enemy or ENEMY end
end

local function InCombat()
    if UnitAffectingCombat then local ok, r = pcall(UnitAffectingCombat, "player") if ok then return r == true end end
    return InCombatLockdown and InCombatLockdown() == true or false
end

local function SpellName(id)
    local sp = FO.Seed and FO.Seed.spells
    local row = sp and sp[id]
    if row and row[1] then return row[1] end
    if C_Spell and C_Spell.GetSpellName then local ok, n = pcall(C_Spell.GetSpellName, id) if ok then n = U.Str(n) if n then return n end end end
    if GetSpellInfo then local n = U.Str((GetSpellInfo(id))) if n then return n end end
    return "spell:" .. tostring(id)
end

-- One meter type of one session into the snapshot. Returns false when a value came back secret.
local function ReadSession(snap, field, getter, ...)
    local ok, s = pcall(getter, ...)
    if not ok or type(s) ~= "table" then return true end      -- nothing tracked for this type
    if s.totalAmount ~= nil and U.IsSecret(s.totalAmount) then return false end
    snap[field] = U.Num(s.totalAmount) or 0
    snap.duration = snap.duration or U.Num(s.durationSeconds)
    for _, src in ipairs(s.combatSources or {}) do
        if U.IsSecret(src.totalAmount) or U.IsSecret(src.sourceGUID) or U.IsSecret(src.name) then return false end
        local guid = U.Str(src.sourceGUID) or ("Creature:" .. tostring(U.Num(src.sourceCreatureID) or "?") .. ":" .. (U.Str(src.name) or "?"))
        local r = snap.rows[guid]
        if not r then
            r = { guid = guid, name = U.Str(src.name) or "?", class = U.Str(src.classFilename), mine = src.isLocalPlayer == true,
                  enemy = U.Num(src.sourceDisplayType) == ENEMY, dmg = 0, heal = 0, taken = 0 }
            snap.rows[guid] = r
        end
        r[field] = r[field] + (U.Num(src.totalAmount) or 0)
    end
    return true
end

-- The local player's spells for one meter type. Pet and guardian spells carry the creature's name.
local function ReadSpells(snap, field, getter, ...)
    local ok, src = pcall(getter, ...)
    if not ok or type(src) ~= "table" then return true end
    local out, mine = snap.spells[field], FO.Player and FO.Player.name
    for _, sp in ipairs(src.combatSpells or {}) do
        if U.IsSecret(sp.totalAmount) or U.IsSecret(sp.spellID) then return false end
        local id = U.Num(sp.spellID)
        if id then
            local cn = U.Str(sp.creatureName)
            local pet = cn ~= nil and cn ~= "" and cn ~= mine
            local e = out[id]
            if not e then e = { id = id, name = SpellName(id), amount = 0, pet = pet, petName = pet and cn or nil } out[id] = e end
            e.amount = e.amount + (U.Num(sp.totalAmount) or 0)
        end
    end
    return true
end

-- A fight by session ID, or a session by type (overall / current). nil when the client answered with secrets.
local function Snapshot(byID, key)
    local a = API()
    if not a then return nil end
    local snap = { id = byID and key or nil, at = time(), rows = {}, spells = { dmg = {}, heal = {} }, dmg = 0, heal = 0, taken = 0 }
    local getS = byID and a.GetCombatSessionFromID or a.GetCombatSessionFromType
    local getSrc = byID and a.GetCombatSessionSourceFromID or a.GetCombatSessionSourceFromType
    if not getS then return nil end
    for _, f in ipairs({ "dmg", "heal", "taken" }) do
        if not ReadSession(snap, f, getS, key, TYPE[f]) then return nil end
    end
    if getSrc and myGUID then
        for _, f in ipairs({ "dmg", "heal" }) do
            if not ReadSpells(snap, f, getSrc, key, TYPE[f], myGUID, nil) then return nil end
        end
    end
    if not snap.duration and not byID and a.GetSessionDurationSeconds then
        local ok, d = pcall(a.GetSessionDurationSeconds, key)
        if ok then snap.duration = U.Num(d) end
    end
    snap.duration = math.max(1, snap.duration or 1)
    return snap
end

local function Empty(snap) return snap.dmg == 0 and snap.heal == 0 and snap.taken == 0 and next(snap.rows) == nil end

local function NewestSessionID()
    local a = API()
    if not (a and a.GetAvailableCombatSessions) then return nil end
    local ok, list = pcall(a.GetAvailableCombatSessions)
    if not ok or type(list) ~= "table" then return nil end
    local best
    for _, s in ipairs(list) do
        local id = U.Num(s.sessionID)
        if id and (not best or id > best) then best = id end
    end
    return best
end

-- Read the newest fight and the overall session; called a moment after combat ends
function DM:Settle()
    settleTimer = nil
    if not self.available then return end
    if InCombat() then self.pending = true return end
    self.pending = false
    local id = NewestSessionID()
    local snap = id and Snapshot(true, id) or Snapshot(false, SESSION.current)
    if not snap then self.secretReads = self.secretReads + 1 self.pending = true return end
    if Empty(snap) then self.emptyReads = self.emptyReads + 1 return end
    local sameFight = id ~= nil and id == self.lastID and self.last and self.last.dmg == snap.dmg and self.last.heal == snap.heal and self.last.taken == snap.taken
    if not sameFight then
        if id ~= self.lastID or not self.last then self.fights = self.fights + 1 end
        snap.replaces = id ~= nil and id == self.lastID or nil
        self.lastID, self.last = id, snap
        FO:Fire("FO_DM_FIGHT", snap)
    end
    local overall = Snapshot(false, SESSION.overall)
    if overall and not Empty(overall) then self.overall = overall FO:Fire("FO_DM_OVERALL", overall) end
end

local function Schedule()
    if settleTimer or not DM.available then return end
    settleTimer = true
    C_Timer.After(SETTLE, function() DM:Settle() end)
end

function DM:Check()
    local a = API()
    if not a or type(a.IsDamageMeterAvailable) ~= "function" then self.available, self.reason = false, "C_DamageMeter absent" return false end
    local ok, avail, why = pcall(a.IsDamageMeterAvailable)
    if not ok then self.available, self.reason = false, "IsDamageMeterAvailable errored: " .. tostring(avail) return false end
    self.available = avail == true
    self.reason = self.available and nil or ("client says unavailable" .. (U.Str(why) and U.Str(why) ~= "" and (": " .. U.Str(why)) or ""))
    return self.available
end

-- True when the meter and combat stats should take their amounts from here
function DM:Preferred()
    if not self.available then return false end
    local CL = FO.CombatLog
    if CL and CL.registered and not CL.estimated and not CL.amountsHidden then return false end   -- a real, readable combat log wins
    return true
end

function DM:CVarEnabled()
    if not GetCVar then return nil end
    local ok, v = pcall(GetCVar, "damageMeterEnabled")
    if not ok or v == nil then return nil end
    return tostring(v) == "1"
end

function DM:Reset()
    local a = API()
    if a and a.ResetAllCombatSessions then pcall(a.ResetAllCombatSessions) end
    self.last, self.overall, self.lastID, self.fights = nil, nil, nil, 0
    FO:Fire("FO_DM_RESET")
end

function DM:OnEnable()
    ReadEnums()
    myGUID = U.Str(UnitGUID("player"))
    if not self:Check() then
        C_Timer.After(0, function() print("damage meter: %s; amounts stay %s.", self.reason, FO.CombatLog and FO.CombatLog.available and "estimates" or "unavailable") end)
    else
        C_Timer.After(0, function() print("damage meter: Blizzard's C_DamageMeter available; damage and healing totals arrive when each fight ends (/fo damagemeter).") end)
    end
    FO:RegisterEvent("PLAYER_ENTERING_WORLD", function() myGUID = U.Str(UnitGUID("player")) or myGUID if not self.available then self:Check() end end)
    FO:RegisterEvent("PLAYER_REGEN_ENABLED", function() Schedule() end)
    FO:RegisterEvent("DAMAGE_METER_COMBAT_SESSION_UPDATED", function(_, sessionID) if not InCombat() then Schedule() end end)
    FO:RegisterEvent("DAMAGE_METER_CURRENT_SESSION_UPDATED", function() if not InCombat() then Schedule() end end)
    FO:RegisterEvent("DAMAGE_METER_RESET", function() self.last, self.overall, self.lastID, self.fights = nil, nil, nil, 0 FO:Fire("FO_DM_RESET") end)
end

function DM:Status()
    if not self.available then return "unavailable (" .. tostring(self.reason) .. ")" end
    if self.pending then return "waiting for combat to end" end
    if self.fights == 0 then return "available, no fight read yet" end
    return string.format("%d fight%s read", self.fights, self.fights == 1 and "" or "s")
end

DM.commands = {
    damagemeter = {
        help = "Blizzard's built-in damage meter as the source of damage and healing totals",
        fn = function(self)
            print("damage meter: %s%s", self:Status(), self:Preferred() and "; the meter and combat stats read from it" or (self.available and "; the combat log is live, so it is not used" or ""))
            local cv = self:CVarEnabled()
            if cv ~= nil then print("  built-in meter window (CVar damageMeterEnabled): %s", cv and "on" or "off (turn it on in Options > Gameplay if no fights show up)") end
            if self.secretReads > 0 or self.emptyReads > 0 then print("  %d reads came back secret (still in combat), %d empty", self.secretReads, self.emptyReads) end
            local s = self.last
            if s then
                local mine = 0
                for _, r in pairs(s.rows) do if r.mine then mine = r.dmg end end
                print("  last fight: %s, %d damage (%d yours), %d healing, %d taken; %d spells", U.FormatDuration(s.duration), s.dmg, mine, s.heal, s.taken, U.Count(s.spells.dmg) + U.Count(s.spells.heal))
            end
            local o = self.overall
            if o then print("  overall: %s, %d damage, %d healing, %d taken", U.FormatDuration(o.duration), o.dmg, o.heal, o.taken) end
        end,
    },
}
