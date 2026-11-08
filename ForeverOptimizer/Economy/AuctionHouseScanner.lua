local ADDON, FO = ...
local U = FO.Util
local print = FO:Printer("Economy")

-- ===========================================================================
-- Full scans via ReplicateItems (server-throttled, ~15 min) plus passive
-- capture of anything you browse. Retail-style C_AuctionHouse; if Forever
-- ships the classic list AH this is the file that changes.
--
-- A full scan answers with every auction on the realm at once. Reading them all
-- in one frame froze the client (tens of thousands of info calls plus a price
-- observation each), so the walk runs as a coroutine driven by a ticker: a few
-- milliseconds and a few hundred auctions per tick, then the price history
-- writes at the same pace, then a slow drip of item-cache requests for the
-- auctions whose names the client had not loaded yet. Those come back named on
-- the next scan; their prices are recorded right away by item ID.
-- ===========================================================================
local AS = FO:NewModule("Economy.AuctionHouseScanner", {
    account = "ahscan",
    defaults = { settings = { autoScan = false }, scans = {} },
})

AS.TICK = 0.1          -- seconds between work slices
AS.BUDGET_MS = 6       -- CPU time per slice
AS.PER_TICK = 250      -- auctions (or price writes) per slice; 250 at 0.1 s is 2,500/s, a 50k AH in ~20 s
AS.MAX_REQUESTS = 600  -- item-cache requests per scan, 50 per slice
local ticker, job
AS.seenShow = false

local function AH() return C_AuctionHouse end
local function HasRetail() local a = AH() return a and type(a.ReplicateItems) == "function" end
local function HasClassic() return type(QueryAuctionItems) == "function" and type(GetNumAuctionItems) == "function" end

-- The auction window counts as open when AUCTION_HOUSE_SHOW fired, or when either
-- auction frame the client might use is on screen (the event has not been seen on Forever yet).
local function AHOpen()
    if FO.state.frames.auction then return true, "AUCTION_HOUSE_SHOW" end
    for _, name in ipairs({ "AuctionHouseFrame", "AuctionFrame" }) do
        local f = _G[name]
        if type(f) == "table" and f.IsShown and f:IsShown() then return true, name end
    end
    return false
end

function AS:Diag()
    local frames = {}
    for _, name in ipairs({ "AuctionHouseFrame", "AuctionFrame" }) do
        local f = _G[name]
        frames[#frames + 1] = name .. (type(f) ~= "table" and " absent" or (f.IsShown and f:IsShown()) and " shown" or " hidden")
    end
    print("  auction API: retail ReplicateItems %s, classic QueryAuctionItems %s; AUCTION_HOUSE_SHOW %s this session; %s",
        HasRetail() and "present" or "absent", HasClassic() and "present" or "absent", self.seenShow and "fired" or "never fired", table.concat(frames, ", "))
    if job then print("  scan in progress: %s", self:Progress()) end
end

function AS:Progress()
    if not job then return "none" end
    if job.phase == "read" then return string.format("reading %d of %d auctions", job.done, job.n)
    elseif job.phase == "record" then return string.format("recording %d of %d items", job.done, job.items)
    elseif job.phase == "analyze" then return string.format("analyzing %d of %d items", job.done, job.items)
    else return string.format("requesting item data %d of %d", job.done, #job.want) end
end

-- One accumulator for both scan paths: acc[itemID] = { name, min unit price, qty, n, units = every unit price, mc = stack size of the cheapest }
local function Add(acc, name, count, buyout, itemID)
    count, buyout = U.Num(count) or 1, U.Num(buyout) or 0
    if count < 1 then count = 1 end   -- a zero stack would make the unit price infinite
    if not itemID then return false end
    if buyout > 0 then
        local unit = buyout / count
        local a = acc[itemID]
        if not a then a = { name = U.Str(name), min = unit, mc = count, qty = 0, n = 0, units = {} } acc[itemID] = a end
        if not a.name then a.name = U.Str(name) end
        if unit < a.min then a.min, a.mc = unit, count end
        a.qty, a.n = a.qty + count, a.n + 1
        a.units[#a.units + 1] = unit
    end
    return true
end

-- Shape of one item's listings in this scan: median unit price and the second-lowest
-- listing. The deal finder compares the cheapest listing against both.
local function Shape(a)
    local u = a.units
    table.sort(u)
    local n = #u
    local med = n % 2 == 1 and u[(n + 1) / 2] or (u[n / 2] + u[n / 2 + 1]) / 2
    return math.floor(med + 0.5), n >= 2 and math.floor(u[2] + 0.5) or nil
end

local function StopTicker()
    if ticker then ticker:Cancel() ticker = nil end
end

local function Cancel(why)
    if not job then return end
    print("scan cancelled: %s (%s).", why, AS:Progress())
    job = nil
    StopTicker()
end

-- Called after every unit of work; hands the frame back once the slice is spent
local function Pace(j, cost)
    j.work = j.work + (cost or 1)
    if j.work >= AS.PER_TICK or (debugprofilestop() - j.sliceStart) >= AS.BUDGET_MS then coroutine.yield() end
end

local function Walk(j)
    local acc, missing, unnamed, want, wanted = {}, 0, 0, {}, {}
    local first, last = j.zeroBased and 0 or 1, j.zeroBased and j.n - 1 or j.n
    local nextReport = 0.25
    j.phase, j.done = "read", 0
    for i = first, last do
        local name, _, count, _, _, _, _, _, _, buyout, _, _, _, _, _, _, itemID = j.info(i)
        itemID = U.Num(itemID)
        if not itemID and j.link then itemID = U.ItemIDFromLink(j.link(i)) end
        if not Add(acc, name, count, buyout, itemID) then missing = missing + 1
        elseif not U.Str(name) then
            unnamed = unnamed + 1
            if not wanted[itemID] and #want < AS.MAX_REQUESTS then wanted[itemID] = true want[#want + 1] = itemID end
        end
        j.done = j.done + 1
        if j.n >= 2000 and j.done / j.n >= nextReport and nextReport < 1 then
            print("scan: %d%% (%d of %d auctions)", math.floor(nextReport * 100 + 0.5), j.done, j.n)
            nextReport = nextReport + 0.25
        end
        Pace(j)
    end

    local PH = FO:GetModule("Economy.PriceHistory")
    local now = time()
    j.phase, j.done, j.items = "record", 0, U.Count(acc)
    for itemID, a in pairs(acc) do
        local med, p2 = Shape(a)
        PH:Observe(itemID, a.name, math.floor(a.min + 0.5), a.qty, a.n, now, { med = med, p2 = p2, mc = a.mc, scan = true })
        j.done = j.done + 1
        Pace(j, 1 + #a.units / 50)
    end

    local ms = j.started and (debugprofilestop() - j.started) or 0
    U.Push(AS.db.scans, { t = now, items = j.items, auctions = j.n, ms = math.floor(ms), how = j.how, unnamed = unnamed }, 100)
    print("scan done: %d auctions, %d items, %d unreadable, %d not yet cached, %.1fs (%s)", j.n, j.items, missing, unnamed, ms / 1000, j.how)
    if unnamed > 0 then print("  names for uncached items are being requested; scan again in a minute to fill them in.") end
    FO:Fire("FO_AH_SCAN", j.items, j.n)

    -- deal analysis at the same pace, then the window
    local DF = FO:GetModule("Economy.DealFinder")
    if DF then
        j.phase, j.done = "analyze", 0
        DF:AfterScan(now, function() j.done = j.done + 1 Pace(j) end)
    end

    -- a slow drip of item-cache requests so the next scan can name them
    local req = C_Item and C_Item.RequestLoadItemDataByID
    j.phase, j.done, j.want = "request", 0, want
    if req then
        for _, itemID in ipairs(want) do
            pcall(req, itemID)
            j.done = j.done + 1
            Pace(j, 5)
        end
    end
end

local function Slice()
    local j = job
    if not j then StopTicker() return end
    j.sliceStart, j.work = debugprofilestop(), 0
    local ok, err = coroutine.resume(j.co, j)
    if not ok then
        FO:Error("auction scan", tostring(err))
        print("scan failed: %s", tostring(err))
        job = nil StopTicker()
    elseif coroutine.status(j.co) == "dead" then
        job = nil StopTicker()
    end
end

local function Begin(spec)
    if job then return end
    spec.co = coroutine.create(Walk)
    spec.started = AS.scanStarted
    AS.scanStarted = nil
    job = spec
    StopTicker()
    ticker = C_Timer.NewTicker(AS.TICK, Slice)
end

function AS:StartFullScan()
    if job then print("scan already running: %s", self:Progress()) return end
    local open, how = AHOpen()
    if not open then
        print("auction window not detected; trying anyway.")
        self:Diag()
    end
    if HasRetail() then
        self.scanStarted = debugprofilestop()
        print("full scan requested (retail replicate)...")
        local ok, err = pcall(AH().ReplicateItems)
        if not ok then print("ReplicateItems failed: %s", tostring(err)) self.scanStarted = nil end
    elseif HasClassic() then
        local canQuery, canGetAll = true, true
        if CanSendAuctionQuery then canQuery, canGetAll = CanSendAuctionQuery() end
        if not canGetAll then print("the server's full-scan cooldown is running; try again in a few minutes (classic getAll, ~15 min).") return end
        self.scanStarted = debugprofilestop()
        self.classicPending = true
        print("full scan requested (classic getAll)...")
        local ok, err = pcall(QueryAuctionItems, "", nil, nil, 0, nil, nil, true)
        if not ok then print("QueryAuctionItems failed: %s", tostring(err)) self.classicPending = nil self.scanStarted = nil end
    else
        print("no auction house scan API on this client.")
        self:Diag()
    end
end

local function OnReplicateDone()
    local a = AH()
    if not (a and a.GetNumReplicateItems and a.GetReplicateItemInfo) then return end
    if job then return end   -- the list already being read; the next request starts fresh
    local n = U.Num(a.GetNumReplicateItems()) or 0
    Begin({ n = n, zeroBased = true, how = "replicate", info = a.GetReplicateItemInfo, link = a.GetReplicateItemLink })
end

-- Classic list AH: a getAll query answers with one AUCTION_ITEM_LIST_UPDATE carrying every auction
local function OnClassicList()
    if not AS.classicPending or job then return end
    local n = U.Num(GetNumAuctionItems("list")) or 0
    if n == 0 then return end
    AS.classicPending = nil
    Begin({ n = n, zeroBased = false, how = "classic getAll", info = function(i) return GetAuctionItemInfo("list", i) end,
            link = GetAuctionItemLink and function(i) return GetAuctionItemLink("list", i) end })
end

local function OnCommodityResults(itemID)
    local PH = FO:GetModule("Economy.PriceHistory")
    local AH = C_AuctionHouse
    itemID = U.Num(itemID)
    if not AH or not itemID or not AH.GetNumCommoditySearchResults then return end
    local n = U.Num(AH.GetNumCommoditySearchResults(itemID)) or 0
    if n == 0 then return end
    local min, qty = nil, 0
    for i = 1, n do
        local r = AH.GetCommoditySearchResultInfo(itemID, i)
        if r then
            local price, q = U.Num(r.unitPrice), U.Num(r.quantity) or 0
            if price and (not min or price < min) then min = price end
            qty = qty + q
        end
    end
    if min then PH:Observe(itemID, U.ItemName(itemID), min, qty, n) end
end

local function OnItemResults(itemKey)
    local PH = FO:GetModule("Economy.PriceHistory")
    local AH = C_AuctionHouse
    if not itemKey or not AH or not AH.GetNumItemSearchResults then return end
    local itemID = U.Num(itemKey.itemID)
    if not itemID then return end
    local n = U.Num(AH.GetNumItemSearchResults(itemKey)) or 0
    if n == 0 then return end
    local min, qty = nil, 0
    for i = 1, n do
        local r = AH.GetItemSearchResultInfo(itemKey, i)
        if r then
            local price, q = U.Num(r.buyoutAmount), U.Num(r.quantity) or 1
            if price and price > 0 and (not min or price < min) then min = price end
            qty = qty + q
        end
    end
    if min then PH:Observe(itemID, U.ItemName(itemID), min, qty, n) end
end

AS.events = {
    AUCTION_HOUSE_SHOW = function(self) self.seenShow = true if self.db.settings.autoScan then C_Timer.After(1, function() self:StartFullScan() end) end end,
    AUCTION_HOUSE_CLOSED = function() if job and (job.phase == "read" or job.phase == "record") then Cancel("auction window closed") end end,
    REPLICATE_ITEM_LIST_UPDATE = function() OnReplicateDone() end,
    AUCTION_ITEM_LIST_UPDATE = function() OnClassicList() end,
    COMMODITY_SEARCH_RESULTS_UPDATED = function(self, itemID) OnCommodityResults(itemID) end,
    ITEM_SEARCH_RESULTS_UPDATED = function(self, itemKey) OnItemResults(itemKey) end,
}

AS.commands = {
    scan = { help = "full AH scan (AH must be open)", fn = function(self) self:StartFullScan() end },
    autoscan = { help = "toggle full scan on AH open", fn = function(self)
        self.db.settings.autoScan = not self.db.settings.autoScan
        print("auto-scan on AH open: %s", tostring(self.db.settings.autoScan))
    end },
    ahstats = { help = "scan history", fn = function(self)
        local PH = FO:GetModule("Economy.PriceHistory")
        local items, points = 0, 0
        for _, s in pairs(PH.db.prices) do items = items + 1 points = points + #s end
        local last = self.db.scans[#self.db.scans]
        print("%d items, %d price points, %d scans, %d vendor prices.", items, points, #self.db.scans, U.Count(PH.db.vendor))
        if last then print("last scan %s ago: %d auctions / %d items%s, %.1fs (%s)", U.FormatDuration(time() - last.t), last.auctions, last.items,
            (last.unnamed or 0) > 0 and string.format(" (%d unnamed)", last.unnamed) or "", (last.ms or 0) / 1000, last.how or "replicate") end
        self:Diag()
    end },
}
