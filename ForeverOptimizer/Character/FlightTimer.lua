local ADDON, FO = ...
local U = FO.Util
local print = FO:Printer("Character")

-- ===========================================================================
-- Flight timer. When the taxi map opens the node list is read (the node in
-- the Current state is where you stand), a hook on TakeTaxiNode notes the
-- destination, and losing control while UnitOnTaxi starts the clock. Landing
-- (control back, no longer on a taxi) records the duration per route, so the
-- next time you fly it a bar counts down with the landing time, and an alert
-- sounds shortly before you land. Durations are learned, not shipped: the
-- first flight on a route times it, the return trip borrows the estimate.
-- ===========================================================================
local FT = FO:NewModule("Character.FlightTimer", {
    account = "flights",
    defaults = { routes = {}, settings = { bar = true, locked = false, scale = 1, width = 240, warn = 20, point = nil } },
})
FO.FlightTimer = FT

local LINGER = 6          -- seconds the bar stays after landing
local PENDING_FOR = 15    -- seconds a TakeTaxiNode click stays valid
local nodes, current, pending
local frame, bar, textFS, ticker

local function Key(from, to) return from .. "|" .. to end

local function Place()
    local best = GetMinimapZoneText and U.Str(GetMinimapZoneText())
    if not best or best == "" then best = GetSubZoneText and U.Str(GetSubZoneText()) end
    if not best or best == "" then best = U.ZoneName() end
    return best or "?"
end

-- Node names carry the zone ("Camp Taurajo, The Barrens"); keep the place
local function Short(name)
    name = U.Str(name)
    if not name then return nil end
    return name:match("^(.-),%s") or name
end
FT.Short = Short

-- Read the flight master's node list: slot -> name, and the node you stand at
function FT:ReadNodes()
    local TM = C_TaxiMap
    if not (TM and TM.GetAllTaxiNodes) then return false end
    local mapID = GetTaxiMapID and U.Num(GetTaxiMapID()) or (C_Map and C_Map.GetBestMapForUnit and U.Num(C_Map.GetBestMapForUnit("player")))
    if not mapID then return false end
    local ok, list = pcall(TM.GetAllTaxiNodes, mapID)
    if not ok or type(list) ~= "table" then return false end
    local cur = Enum and Enum.FlightPathState and Enum.FlightPathState.Current or 0
    nodes, current = {}, nil
    for _, n in ipairs(list) do
        local slot, name = U.Num(n.slotIndex), Short(n.name)
        if slot and name then
            nodes[slot] = name
            if U.Num(n.state) == cur then current = name end
        end
    end
    if not current then current = Place() end
    return true
end

local function OnTakeTaxi(slot)
    slot = U.Num(slot)
    if not nodes then FT:ReadNodes() end
    local to = nodes and slot and nodes[slot]
    pending = { from = current or Place(), to = to or "?", t = GetTime() }
end

-- Known duration for a route: its own average, else the return trip's
function FT:Estimate(from, to)
    local r = self.db.routes[Key(from, to)]
    if r and r.n > 0 then return r.total / r.n, r.n, false end
    r = self.db.routes[Key(to, from)]
    if r and r.n > 0 then return r.total / r.n, r.n, true end
    return nil
end

local function Remaining(now)
    local f = FT.flight
    if not (f and f.est) then return nil end
    return f.est - (now - f.start)
end

local function LandsAt(seconds)
    if not date then return "?" end
    return date("%H:%M", time() + math.floor(seconds + 0.5))
end

local function Text(now)
    local f = FT.flight
    if not f then return "" end
    local rem = Remaining(now)
    local route = string.format("%s -> %s", U.Trunc(f.from, 20), U.Trunc(f.to, 20))
    if not rem then return string.format("%s  %s (timing it)", route, U.FormatDuration(now - f.start)) end
    if rem <= -10 then return string.format("%s  landing any moment (%s over)", route, U.FormatDuration(-rem)) end
    if rem <= 0 then return route .. "  landing" end
    return string.format("%s  %s left", route, U.FormatDuration(rem))
end
FT.Text = Text

local function OnTaxi() return UnitOnTaxi and UnitOnTaxi("player") == true end

-- Runs four times a second during a flight: lands when the taxi flag has been
-- clear for two reads (PLAYER_CONTROL_GAINED is not relied on), then draws the bar.
local function Tick()
    local now = GetTime()
    local f = FT.flight
    if f then
        if OnTaxi() then f.offSince = nil
        else
            f.offSince = f.offSince or now
            if now - f.offSince >= 0.4 then FT:Land() f = nil end
        end
    end
    if not frame then
        if not f and ticker then ticker:Cancel() ticker = nil end
        return
    end
    if not f then
        if FT.landedAt and now - FT.landedAt < LINGER then return end
        frame:Hide()
        if ticker then ticker:Cancel() ticker = nil end
        return
    end
    local rem = Remaining(now)
    if rem then
        bar:SetValue(math.max(0, math.min(1, 1 - rem / math.max(f.est, 1))))
        bar:SetStatusBarColor(rem <= FT.db.settings.warn and 0.95 or 0.35, rem <= FT.db.settings.warn and 0.7 or 0.6, rem <= FT.db.settings.warn and 0.2 or 1)
        if rem <= FT.db.settings.warn and not f.warned then
            f.warned = true
            FO:Alert("flight", "landing at %s in %s", f.to, U.FormatDuration(math.max(rem, 1)))
        end
    else
        bar:SetValue(0)
        bar:SetStatusBarColor(0.6, 0.6, 0.6)
    end
    textFS:SetText(Text(now))
end

local function Layout()
    if not frame then return end
    local s = FT.db.settings
    frame:SetSize(s.width, 18)
    frame:SetScale(s.scale)
end

local function Build()
    if frame then return end
    frame = CreateFrame("Frame", "ForeverOptimizerFlight", UIParent)
    frame:SetMovable(true)
    frame:EnableMouse(true)
    frame:RegisterForDrag("LeftButton")
    frame:SetClampedToScreen(true)
    frame:SetScript("OnDragStart", function(self) if not FT.db.settings.locked then self:StartMoving() end end)
    frame:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        local p, _, rp, x, y = self:GetPoint()
        FT.db.settings.point = { p, rp, x, y }
    end)
    local pt = FT.db.settings.point
    if pt then frame:SetPoint(pt[1], UIParent, pt[2], pt[3], pt[4]) else frame:SetPoint("TOP", UIParent, "TOP", 0, -120) end
    local bg = frame:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints(frame)
    bg:SetColorTexture(0, 0, 0, 0.6)
    bar = CreateFrame("StatusBar", nil, frame)
    bar:SetPoint("TOPLEFT", frame, "TOPLEFT", 1, -1)
    bar:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -1, 1)
    bar:SetStatusBarTexture("Interface\\TargetingFrame\\UI-StatusBar")
    bar:SetMinMaxValues(0, 1)
    bar:SetValue(0)
    textFS = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    textFS:SetPoint("CENTER", frame, "CENTER", 0, 0)
    frame:SetScript("OnEnter", function(self)
        if not GameTooltip then return end
        GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
        GameTooltip:AddLine("Flight timer")
        local f = FT.flight
        if f and f.est then GameTooltip:AddLine(string.format("lands about %s (%d flight%s timed)", LandsAt(Remaining(GetTime()) or 0), f.n or 0, (f.n or 0) == 1 and "" or "s"), 0.8, 0.8, 0.8) end
        GameTooltip:AddLine("drag to move; /fo flight lock | scale | width | warn", 0.6, 0.6, 0.6)
        GameTooltip:Show()
    end)
    frame:SetScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)
    Layout()
    frame:Hide()
end

local function ShowBar()
    if FT.db.settings.bar then Build() frame:Show() end
    if ticker then ticker:Cancel() end
    ticker = C_Timer.NewTicker(0.25, Tick)
    Tick()
end

function FT:Start(from, to)
    if self.flight then return end
    local est, n, reverse = self:Estimate(from, to)
    self.flight = { from = from, to = to, start = GetTime(), est = est, n = n, reverse = reverse, warned = false }
    self.flights = (self.flights or 0) + 1
    if est then
        print("flight %s -> %s: about %s%s, lands around %s.", from, to, U.FormatDuration(est), reverse and " (from the return trip)" or "", LandsAt(est))
    else
        print("flight %s -> %s: first flight on this route, timing it.", from, to)
    end
    ShowBar()
end

function FT:Land()
    local f = self.flight
    if not f then return end
    local now = GetTime()
    local seconds = now - f.start
    self.flight = nil
    self.landedAt = now
    if f.to == "?" then f.to = Short(Place()) end
    if seconds >= 5 then
        local key = Key(f.from, f.to)
        local r = self.db.routes[key]
        if not r then r = { from = f.from, to = f.to, n = 0, total = 0, min = seconds, max = seconds } self.db.routes[key] = r end
        r.n, r.total, r.last, r.t = r.n + 1, r.total + seconds, seconds, time()
        r.min, r.max = math.min(r.min, seconds), math.max(r.max, seconds)
        print("landed: %s -> %s in %s%s.", f.from, f.to, U.FormatDuration(seconds), r.n > 1 and string.format(" (%d flights, avg %s)", r.n, U.FormatDuration(r.total / r.n)) or "")
    end
    FO:Fire("FO_FLIGHT", f.from, f.to, seconds)
    if frame and frame:IsShown() then textFS:SetText(string.format("landed at %s (%s)", f.to, U.FormatDuration(seconds))) bar:SetValue(1) bar:SetStatusBarColor(0.3, 1, 0.3) end
    C_Timer.After(LINGER + 0.5, function() if not FT.flight and frame then frame:Hide() end end)
end

local function CheckStart()
    if FT.flight or not OnTaxi() then return end
    local p = pending
    if p and GetTime() - p.t > PENDING_FOR then p = nil end
    pending = nil
    FT:Start(p and p.from or current or Place(), p and p.to or "?")
end

-- One line for the HUD while flying, else nil
function FT:Line()
    if not self.flight then return nil end
    local rem = Remaining(GetTime())
    return "|cff80c0ff" .. Text(GetTime()) .. "|r" .. (rem and rem > 0 and (" |cffaaaaaa" .. LandsAt(rem) .. "|r") or "")
end

function FT:Routes()
    local out = {}
    for _, r in pairs(self.db.routes) do out[#out + 1] = r end
    table.sort(out, function(a, b) if a.from ~= b.from then return a.from < b.from end return a.to < b.to end)
    return out
end

function FT:OnEnable()
    self.hooked = U.HookGlobal("TakeTaxiNode", OnTakeTaxi)
    if OnTaxi() then C_Timer.After(1, CheckStart) end   -- /reload mid-flight
end

FT.events = {
    TAXIMAP_OPENED = function(self) self:ReadNodes() end,
    TAXI_NODE_STATUS_CHANGED = function(self) if FO.state.frames.taxi then self:ReadNodes() end end,
    PLAYER_CONTROL_LOST = function() C_Timer.After(0.3, CheckStart) end,
    PLAYER_CONTROL_GAINED = function(self)
        if not self.flight then return end
        if not OnTaxi() then self:Land() return end
        for _, delay in ipairs({ 1, 3 }) do C_Timer.After(delay, function() if FT.flight and not OnTaxi() then FT:Land() end end) end
    end,
    PLAYER_ENTERING_WORLD = function() C_Timer.After(1, CheckStart) end,
}

FT.commands = {
    flight = { help = "flight timer: (status and known routes) | bar on|off | lock | scale <n> | width <n> | warn <s> | forget", fn = function(self, arg)
        local sub, rest = U.SplitCmd(arg or "")
        local s = self.db.settings
        if sub == "" then
            if self.flight then print("in flight: %s", Text(GetTime())) else print("not flying. TakeTaxiNode hook %s; bar %s, warning %d s before landing.", self.hooked and "active" or "missing (destination read at landing)", s.bar and "on" or "off", s.warn) end
            local routes = self:Routes()
            print("%d routes timed:", #routes)
            for _, r in ipairs(routes) do
                print("  %-22s -> %-22s %s (%d flight%s%s)", U.Trunc(r.from, 22), U.Trunc(r.to, 22), U.FormatDuration(r.total / r.n), r.n, r.n == 1 and "" or "s",
                      r.n > 1 and string.format(", %s to %s", U.FormatDuration(r.min), U.FormatDuration(r.max)) or "")
            end
        elseif sub == "bar" then
            s.bar = rest ~= "off"
            if not s.bar and frame then frame:Hide() end
            print("flight bar %s.", s.bar and "on" or "off")
        elseif sub == "lock" then s.locked = not s.locked print("flight bar %s.", s.locked and "locked" or "unlocked")
        elseif sub == "scale" then
            local n = tonumber(rest)
            if n and n >= 0.5 and n <= 3 then s.scale = n Layout() print("scale %.2f", n) else print("scale <0.5-3>") end
        elseif sub == "width" then
            local n = tonumber(rest)
            if n and n >= 120 and n <= 600 then s.width = n Layout() print("width %d", n) else print("width <120-600>") end
        elseif sub == "warn" then
            local n = tonumber(rest)
            if n and n >= 0 and n <= 300 then s.warn = n print("landing warning %d s before.", n) else print("warn <0-300 seconds>") end
        elseif sub == "forget" then
            local n = U.Count(self.db.routes)
            self.db.routes = {}
            print("forgot %d routes.", n)
        else print("usage: /fo flight [bar on|off | lock | scale <n> | width <n> | warn <s> | forget]") end
    end },
}

function FT:BarShown() return frame ~= nil and frame:IsShown() end
