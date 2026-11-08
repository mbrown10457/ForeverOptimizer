local ADDON, FO = ...
local U = FO.Util
local print = FO:Printer("Economy")

-- ===========================================================================
-- Mispriced auctions. After every full scan the finder compares each item's
-- cheapest listing against its normal price (PriceHistory:Normal, the median
-- of the last scans' medians, available after five scans) and against the
-- rest of the same scan, and lists what is worth buying:
--
--   vendor   cheaper than a vendor pays for it: sure money
--   normal   far below the normal price with a resale at the typical floor,
--            capped by the next listing (so a whole market dropping is not a deal)
--   outlier  no history yet, but the cheapest listing is far below the median
--            of three or more listings in this scan (today-only, less certain)
--
-- The expected net is the resale less the auction cut, less the buy price,
-- times the cheapest stack. Items in your bags whose cheapest listing sits well
-- above normal come out as "sell now". The window opens itself after a scan,
-- /fo deals opens it (and prints the top rows), clicking a row puts the name
-- in the auction house search box when the window is open.
-- ===========================================================================
local DF = FO:NewModule("Economy.DealFinder", {
    account = "deals",
    defaults = { settings = { autoOpen = true, discount = 35, outlier = 50, minProfit = 1000, maxRows = 40 }, last = nil },
})
FO.Deals = DF

local QUALITY_HEX = { [0] = "9d9d9d", "ffffff", "1eff00", "0070dd", "a335ee", "ff8000", "e6cc80" }
local KIND_LABEL = { vendor = "vendor", normal = "below normal", outlier = "today only" }
local KIND_COLOR = { vendor = "60ff60", normal = "ffd100", outlier = "aaaaaa" }
DF.PAGE = 14

local function Name(itemID)
    local PH = FO:GetModule("Economy.PriceHistory")
    return (PH and PH.db.names[itemID]) or U.ItemName(itemID) or ("item " .. itemID)
end

local function Colored(itemID)
    local _, quality = U.ItemInfo(itemID)
    return U.Color(QUALITY_HEX[quality or 1] or "ffffff", Name(itemID))
end

-- One item's verdict against the latest scan point, or nil
function DF:Judge(itemID, latest, PH)
    local s = self.db.settings
    local normal, scans = PH:Normal(itemID)
    local vendor = U.VendorSell(itemID)
    local kind, resale, cut, ref
    if vendor > 0 and latest.min < vendor then
        kind, resale, cut, ref = "vendor", vendor, 0, vendor
    elseif normal and latest.min <= normal.normal * (1 - s.discount / 100) then
        resale = normal.floor
        if latest.p2 and latest.p2 < resale then resale = latest.p2 end
        kind, cut, ref = "normal", U.AH_CUT, normal.normal
    elseif not normal and latest.p2 and latest.med and (latest.n or 0) >= 3 and latest.min <= latest.med * (1 - s.outlier / 100) then
        kind, resale, cut, ref = "outlier", math.min(latest.p2, latest.med), U.AH_CUT, latest.med
    end
    if not kind then return nil end
    local net = math.floor(resale * (1 - cut) - latest.min)
    local count = latest.mc or 1
    if net <= 0 or net * count < s.minProfit then return nil end
    return { itemID = itemID, kind = kind, buy = latest.min, count = count, resale = resale, ref = ref,
             discount = (1 - latest.min / ref) * 100, net = net, total = net * count, scans = normal and normal.scans or scans, listings = latest.n or 0 }
end

-- Items in your bags whose cheapest listing is well above normal
function DF:SellNow(itemID, latest, PH, have)
    local normal = PH:Normal(itemID)
    if not normal or (latest.n or 0) == 0 then return nil end
    local s = self.db.settings
    if latest.min < normal.normal * (1 + s.discount / 100) then return nil end
    local listAt = math.floor(latest.min * 0.99)
    local gain = math.floor((listAt - normal.normal) * (1 - U.AH_CUT))
    if gain * have < s.minProfit then return nil end
    return { itemID = itemID, have = have, now = latest.min, normal = normal.normal, listAt = listAt, gain = gain, total = gain * have,
             premium = (latest.min / normal.normal - 1) * 100, scans = normal.scans, listings = latest.n or 0 }
end

-- Every item priced by the scan at `at`; pace() is called once per item so a
-- caller inside the scanner's coroutine can yield.
function DF:Analyze(at, pace)
    local PH = FO:GetModule("Economy.PriceHistory")
    local IO = FO:GetModule("Economy.InventoryOptimizer")
    local bags = IO and IO.cdb and IO.cdb.bags or {}
    local deals, sell, items, priced, learning = {}, {}, 0, 0, 0
    for itemID, series in pairs(PH.db.prices) do
        local latest = series[#series]
        -- unnamed items are not in the client's cache yet; judging them would spam item-data requests
        if latest and latest.s and math.abs(latest.t - at) < 60 and PH.db.names[itemID] then
            items = items + 1
            local normal, scans = PH:Normal(itemID)
            if normal then priced = priced + 1 elseif scans > 0 then learning = learning + 1 end
            local d = self:Judge(itemID, latest, PH)
            if d then deals[#deals + 1] = d end
            local have = bags[itemID]
            if have and have > 0 then
                local r = self:SellNow(itemID, latest, PH, have)
                if r then sell[#sell + 1] = r end
            end
            if pace then pace() end
        end
    end
    table.sort(deals, function(a, b) return a.total > b.total end)
    table.sort(sell, function(a, b) return a.total > b.total end)
    local max = self.db.settings.maxRows
    while #deals > max do deals[#deals] = nil end
    while #sell > max do sell[#sell] = nil end
    local AS = FO:GetModule("Economy.AuctionHouseScanner")
    return { t = at, deals = deals, sell = sell, items = items, priced = priced, learning = learning,
             scans = AS and #AS.db.scans or 0, need = PH.db.settings.minScans }
end

function DF:AfterScan(at, pace)
    local r = self:Analyze(at, pace)
    self.db.last = r
    print("analysis: %d buy candidates, %d sell-now items; %d of %d items have a normal price (%d scans, %d needed).",
          #r.deals, #r.sell, r.priced, r.items, r.scans, r.need)
    for i = 1, math.min(3, #r.deals) do print("  " .. self:DealLine(r.deals[i])) end
    FO:Fire("FO_AH_DEALS", r)
    if self.db.settings.autoOpen then self:Open() end
end

function DF:DealLine(d)
    return string.format("%s  buy %s%s  |cff60ff60+%s|r net (%s %s, -%.0f%%)  %s%s|r, %d scans, %d listed",
        Colored(d.itemID), U.FormatMoney(d.buy), d.count > 1 and (" x" .. d.count) or "", U.FormatMoney(d.total),
        d.kind == "vendor" and "vendor pays" or (d.kind == "normal" and "normal" or "scan median"), U.FormatMoney(d.ref), d.discount,
        "|cff" .. KIND_COLOR[d.kind], KIND_LABEL[d.kind], d.scans, d.listings)
end

function DF:SellLine(r)
    return string.format("%s x%d  cheapest %s vs normal %s (+%.0f%%)  list at %s  |cff60ff60+%s|r over normal, %d scans",
        Colored(r.itemID), r.have, U.FormatMoney(r.now), U.FormatMoney(r.normal), r.premium, U.FormatMoney(r.listAt), U.FormatMoney(r.total), r.scans)
end

-- ---------------------------------------------------------------------------
-- The analysis window
-- ---------------------------------------------------------------------------
local win
DF.mode, DF.page = "buy", 1
local WIDTH = 720
local COLS = {
    buy  = { { "Item", 14, 236 }, { "Buy", 254, 100 }, { "Normal", 358, 100 }, { "Off", 462, 44 }, { "Net", 510, 100 }, { "Why", 614, 96 } },
    sell = { { "Item", 14, 236 }, { "Cheapest", 254, 100 }, { "Normal", 358, 100 }, { "Over", 462, 44 }, { "List at", 510, 100 }, { "Gain", 614, 96 } },
}

-- Put the item name in the auction house search box when one is on screen
local function SearchFor(itemID)
    local name = Name(itemID)
    local boxes = { "AuctionHouseFrame.SearchBar.SearchBox", "BrowseName" }
    for _, path in ipairs(boxes) do
        local obj = _G
        for part in path:gmatch("[^.]+") do obj = type(obj) == "table" and obj[part] or nil end
        if type(obj) == "table" and obj.SetText then
            local ok = pcall(obj.SetText, obj, name)
            if ok then print("auction search set to %s; press Search.", name) return true end
        end
    end
    print("%s: open the auction house and search for it.", Colored(itemID))
    return false
end

local function Build()
    win = CreateFrame("Frame", "ForeverOptimizerDeals", UIParent, "BackdropTemplate")
    win:SetSize(WIDTH, 120)
    win:SetPoint("CENTER", UIParent, "CENTER", 0, 60)
    if win.SetFrameStrata then win:SetFrameStrata("DIALOG") end
    win:SetBackdrop({ bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background", edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
                      tile = true, tileSize = 32, edgeSize = 32, insets = { left = 11, right = 12, top = 12, bottom = 11 } })
    win:SetMovable(true)
    win:EnableMouse(true)
    win:RegisterForDrag("LeftButton")
    win:SetScript("OnDragStart", function(self) self:StartMoving() end)
    win:SetScript("OnDragStop", function(self) self:StopMovingOrSizing() end)
    local title = win:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    title:SetPoint("TOP", win, "TOP", 0, -18)
    title:SetText("Auction analysis")
    local close = CreateFrame("Button", nil, win, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", win, "TOPRIGHT", -8, -8)
    close:SetScript("OnClick", function() win:Hide() end)

    win.summary = win:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    win.summary:SetPoint("TOPLEFT", win, "TOPLEFT", 16, -44)
    win.summary:SetPoint("RIGHT", win, "RIGHT", -16, 0)
    win.summary:SetJustifyH("LEFT")
    win.note = win:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    win.note:SetPoint("TOPLEFT", win, "TOPLEFT", 16, -58)
    win.note:SetPoint("RIGHT", win, "RIGHT", -16, 0)
    win.note:SetJustifyH("LEFT")
    win.note:SetTextColor(0.7, 0.7, 0.7)

    -- mode and paging buttons
    win.buttons = {}
    local defs = {
        { "Buy", function() DF.mode, DF.page = "buy", 1 end, function() return DF.mode == "buy" end },
        { "Sell now", function() DF.mode, DF.page = "sell", 1 end, function() return DF.mode == "sell" end },
        { "<", function() DF.page = math.max(1, DF.page - 1) end },
        { ">", function() DF.page = DF.page + 1 end },
        { "Rescan", function() SlashCmdList.FOREVEROPTIMIZER("scan") end },
        { "Auto-open", function() DF.db.settings.autoOpen = not DF.db.settings.autoOpen end, function() return DF.db.settings.autoOpen end },
    }
    local x = 16
    for _, b in ipairs(defs) do
        local btn = CreateFrame("Button", nil, win, "BackdropTemplate")
        btn:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8" })
        btn.text = btn:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        btn.text:SetPoint("CENTER", btn, "CENTER", 0, 0)
        btn.text:SetText(b[1])
        local w = ((btn.text.GetStringWidth and btn.text:GetStringWidth()) or (#b[1] * 6)) + 12
        btn:SetSize(w, 16)
        btn:SetPoint("TOPLEFT", win, "TOPLEFT", x, -76)
        btn.active = b[3]
        btn:SetScript("OnClick", function() FO.Try("deals " .. b[1], b[2]) DF:Refresh() end)
        btn:SetScript("OnEnter", function(self) self.text:SetTextColor(1, 1, 1) end)
        btn:SetScript("OnLeave", function() DF:Refresh() end)
        win.buttons[#win.buttons + 1] = btn
        x = x + w + 4
    end

    -- column headers and rows
    win.headers = {}
    for i = 1, 6 do
        local fs = win:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        fs:SetPoint("TOPLEFT", win, "TOPLEFT", 0, -98)
        fs:SetJustifyH("LEFT")
        fs:SetWordWrap(false)
        win.headers[i] = fs
    end
    win.rows = {}
    for r = 1, DF.PAGE do
        local row = CreateFrame("Button", nil, win, "BackdropTemplate")
        row:SetSize(WIDTH - 28, 16)
        row:SetPoint("TOPLEFT", win, "TOPLEFT", 14, -112 - (r - 1) * 17)
        row:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8" })
        row:SetBackdropColor(1, 1, 1, r % 2 == 0 and 0.04 or 0)
        row.cells = {}
        for i = 1, 6 do
            local fs = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            fs:SetJustifyH("LEFT")
            fs:SetWordWrap(false)
            row.cells[i] = fs
        end
        row:SetScript("OnClick", function(self)
            if not self.itemID then return end
            if IsShiftKeyDown and IsShiftKeyDown() and ChatEdit_InsertLink then
                local _, _, _, _, _, _, _, link = U.ItemInfo(self.itemID)
                if link then ChatEdit_InsertLink(link) return end
            end
            SearchFor(self.itemID)
        end)
        row:SetScript("OnEnter", function(self)
            self:SetBackdropColor(1, 0.82, 0, 0.15)
            if self.itemID and GameTooltip and GameTooltip.SetOwner then
                GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
                local ok = GameTooltip.SetItemByID and pcall(GameTooltip.SetItemByID, GameTooltip, self.itemID)
                if not ok and GameTooltip.SetHyperlink then pcall(GameTooltip.SetHyperlink, GameTooltip, "item:" .. self.itemID) end
                if GameTooltip.AddLine then GameTooltip:AddLine(self.hint or "", 0.7, 0.7, 0.7) end
                GameTooltip:Show()
            end
        end)
        row:SetScript("OnLeave", function(self)
            self:SetBackdropColor(1, 1, 1, r % 2 == 0 and 0.04 or 0)
            if GameTooltip and GameTooltip.Hide then GameTooltip:Hide() end
        end)
        win.rows[r] = row
    end
    win.footer = win:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    win.footer:SetPoint("BOTTOMLEFT", win, "BOTTOMLEFT", 16, 16)
    win.footer:SetPoint("RIGHT", win, "RIGHT", -16, 0)
    win.footer:SetJustifyH("LEFT")
    win.footer:SetTextColor(0.6, 0.6, 0.6)
    if UISpecialFrames then table.insert(UISpecialFrames, "ForeverOptimizerDeals") end
    win:Hide()
end

local function Cells(d, mode)
    if mode == "buy" then
        return { Colored(d.itemID) .. (d.count > 1 and (" |cffaaaaaax" .. d.count .. "|r") or ""), U.FormatMoney(d.buy), U.FormatMoney(d.ref),
                 string.format("-%.0f%%", d.discount), "|cff60ff60+" .. U.FormatMoney(d.total) .. "|r",
                 string.format("|cff%s%s|r |cffaaaaaa%d/%d|r", KIND_COLOR[d.kind], KIND_LABEL[d.kind], d.scans, d.listings) },
               string.format("%s: resale %s less the cut, %d scans, %d listed. Click to search, shift-click to link.", KIND_LABEL[d.kind], U.FormatMoney(d.resale), d.scans, d.listings)
    end
    return { Colored(d.itemID) .. " |cffaaaaaax" .. d.have .. "|r", U.FormatMoney(d.now), U.FormatMoney(d.normal), string.format("+%.0f%%", d.premium),
             U.FormatMoney(d.listAt), "|cff60ff60+" .. U.FormatMoney(d.total) .. "|r" },
           string.format("cheapest listing %.0f%% above normal; listing just under it nets %s more than normal across your %d. %d scans.", d.premium, U.FormatMoney(d.total), d.have, d.scans)
end

-- Lines of the current page, for the harness and /fo deals
function DF:Lines()
    local r = self.db.last
    if not r then return { "no scan yet: open the auction house and /fo scan." } end
    local list = self.mode == "sell" and r.sell or r.deals
    local out = {}
    for _, d in ipairs(list) do out[#out + 1] = self.mode == "sell" and self:SellLine(d) or self:DealLine(d) end
    return out
end

function DF:Refresh()
    if not win then return end
    local r = self.db.last
    local list = r and (self.mode == "sell" and r.sell or r.deals) or {}
    local pages = math.max(1, math.ceil(#list / self.PAGE))
    if self.page > pages then self.page = pages end
    if r then
        win.summary:SetText(string.format("Scan %s ago: %d items, %d with a normal price, %d still learning. |cffffd100%d|r buy candidates, |cffffd100%d|r sell-now items.",
            U.FormatDuration(time() - r.t), r.items, r.priced, r.learning, #r.deals, #r.sell))
        if r.scans < r.need then
            win.note:SetText(string.format("Normal prices need %d scans of the same items; %d so far. Until then only vendor flips and today-only outliers show.", r.need, r.scans))
        else
            win.note:SetText(string.format("Normal = median of the last scans' median listings. Deals sit at least %d%% below it; resale at the typical floor, less the %d%% cut. Page %d/%d.",
                self.db.settings.discount, U.AH_CUT * 100, self.page, pages))
        end
    else
        win.summary:SetText("No scan yet. Open the auction house and press Rescan (or /fo scan).")
        win.note:SetText("")
    end
    for _, b in ipairs(win.buttons) do
        if b.active and b.active() then b.text:SetTextColor(1, 0.82, 0) b:SetBackdropColor(1, 0.82, 0, 0.18) else b.text:SetTextColor(0.78, 0.78, 0.78) b:SetBackdropColor(1, 1, 1, 0.07) end
    end
    local cols = COLS[self.mode]
    for i, c in ipairs(cols) do
        win.headers[i]:SetText(c[1])
        win.headers[i]:SetPoint("TOPLEFT", win, "TOPLEFT", c[2], -98)
        win.headers[i]:SetWidth(c[3])
    end
    local first = (self.page - 1) * self.PAGE
    local shown = 0
    for i, row in ipairs(win.rows) do
        local d = list[first + i]
        if d then
            local cells, hint = Cells(d, self.mode)
            for k, fs in ipairs(row.cells) do
                fs:SetText(cells[k] or "")
                fs:SetPoint("LEFT", row, "LEFT", cols[k][2] - 14, 0)
                fs:SetWidth(cols[k][3])
            end
            row.itemID, row.hint = d.itemID, hint
            row:Show()
            shown = shown + 1
        else
            row.itemID = nil
            row:Hide()
        end
    end
    if shown == 0 and r then
        win.rows[1].cells[1]:SetText(self.mode == "sell" and "|cffaaaaaanothing in your bags is listed well above normal|r" or "|cffaaaaaano mispriced auctions in this scan|r")
        for k = 2, 6 do win.rows[1].cells[k]:SetText("") end
        win.rows[1]:Show()
        shown = 1
    end
    win.footer:SetText("Click a row to put the item in the auction search box, shift-click to link it. /fo deals discount <pct> | profit <money> | auto")
    win:SetHeight(112 + shown * 17 + 40)
end

function DF:IsOpen() return win ~= nil and win:IsShown() end
function DF:Open() if not win then Build() end self:Refresh() win:Show() end
function DF:Toggle() if self:IsOpen() then win:Hide() else self:Open() end end

DF.commands = {
    deals = { help = "[sell|auto|discount <pct>|profit <money>] — mispriced auctions from the last scan; opens the analysis window", fn = function(self, arg)
        local sub, rest = U.SplitCmd(arg or "")
        local s = self.db.settings
        if sub == "auto" then
            s.autoOpen = not s.autoOpen
            print("analysis window after each scan: %s", tostring(s.autoOpen))
            return
        elseif sub == "discount" then
            local pct = tonumber(rest)
            if not pct or pct < 5 or pct > 90 then print("usage: /fo deals discount <5-90>") return end
            s.discount = pct
            print("deals need at least %d%% below normal.", pct)
            return
        elseif sub == "profit" then
            local c = U.ParseMoney(rest or "")
            if not c or c < 0 then print("usage: /fo deals profit <money, e.g. 25s>") return end
            s.minProfit = c
            print("deals need at least %s expected net.", U.FormatMoney(c))
            return
        elseif sub == "sell" then self.mode = "sell"
        elseif sub == "buy" or sub == "" or sub == nil then self.mode = "buy"
        else print("usage: /fo deals [sell|buy|auto|discount <pct>|profit <money>]") return end
        self.page = 1
        local lines = self:Lines()
        print("%s (%d):", self.mode == "sell" and "Sell now" or "Buy candidates", #lines)
        for i = 1, math.min(10, #lines) do print("  " .. lines[i]) end
        if #lines == 0 and self.db.last then print("  none in the last scan.") end
        self:Open()
    end },
}
