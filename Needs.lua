-- Vault Manager: Guild Needs (1.6.0)
-- Officers list items the guild needs; members see what they (or their own characters in the guild)
-- carry in bags and bank, offer items and deposit them. Members' inventories are never sent to anyone:
-- only an offer the member makes is synced.
--
-- Accounting: the deposit is booked as today (BANK_LOG IN at 100% AH). A paid need adds a payout
-- (gold OUT on the member, source NEED_PAYOUT) through a normal gold request, so the member is credited
-- with the unpaid part only (e.g. 50% of AH as donation).
local VM = _G.VaultManager
local Needs = {}
VM.Needs = Needs

Needs.PAY_MODES = { "DONATION", "PERCENT", "FIXED" }
local OFFER_OPEN = { OFFERED = true, APPROVED = true }
local NEW_NOTICE_WINDOW = 15 * 60
local PRUNE_AFTER = 30 * 24 * 3600

local function Now() return time() end

local function DB()
    local db = VM.db
    if not db then return nil end
    db.needs = db.needs or {}
    db.needOffers = db.needOffers or {}
    db.charInventory = db.charInventory or {}
    return db
end

local function Prefs()
    local db = VM.db
    if not db then return {} end
    db.uiPrefs = db.uiPrefs or {}
    return db.uiPrefs
end

function Needs:NotificationsEnabled()
    return Prefs().notifyNeeds ~= false
end

local function ItemIDFromLink(link)
    if type(link) ~= "string" then return nil end
    return tonumber(link:match("item:(%d+)"))
end

-- Short ids keep the sync messages small (they must fit in 255 bytes with the guild name)
local function NewID(prefix)
    return string.format("%s%d%04d", prefix, Now(), math.random(0, 9999))
end

--------------------------------------------------------------------------------
-- Own inventory (local only, never synced)
--------------------------------------------------------------------------------
local function SlotCount(bag)
    if C_Container and C_Container.GetContainerNumSlots then return C_Container.GetContainerNumSlots(bag) or 0 end
    if GetContainerNumSlots then return GetContainerNumSlots(bag) or 0 end
    return 0
end

local function SlotItem(bag, slot)
    if C_Container and C_Container.GetContainerItemInfo then
        local info = C_Container.GetContainerItemInfo(bag, slot)
        if info then return info.hyperlink, info.stackCount or 1 end
        return nil, 0
    elseif GetContainerItemInfo then
        local _, count, _, _, _, _, link = GetContainerItemInfo(bag, slot)
        return link, count or 0
    end
    return nil, 0
end

local function CountBags(bags)
    local counts = {}
    for _, bag in ipairs(bags) do
        for slot = 1, SlotCount(bag) do
            local link, count = SlotItem(bag, slot)
            local id = ItemIDFromLink(link)
            if id then counts[id] = (counts[id] or 0) + (count or 1) end
        end
    end
    return counts
end

function Needs:ScanOwnInventory(includeBank)
    local db = DB()
    if not db or VM.isUnguilded or not IsInGuild() then return end
    local me = VM:CanonicalActor(VM:GetPlayerName())
    if not me or me == "" or me == "UNATTRIBUTED" then return end
    local entry = db.charInventory[me] or {}
    entry.bags = CountBags({ 0, 1, 2, 3, 4 })
    entry.at = Now()
    if includeBank then
        local bankBags = { BANK_CONTAINER or -1 }
        local first = (NUM_BAG_SLOTS or 4) + 1
        for b = first, first + (NUM_BANKBAGSLOTS or 6) - 1 do table.insert(bankBags, b) end
        entry.bank = CountBags(bankBags)
        entry.bankAt = Now()
    end
    db.charInventory[me] = entry
end

-- Characters of this account in this guild (this data is shared by the account's characters)
function Needs:GetOwnCharacters()
    local db = DB()
    local list = {}
    if not db then return list end
    local roster = db.rosterCache
    local hasRoster = roster and next(roster) ~= nil
    for name in pairs(db.charInventory) do
        if not hasRoster or VM:ResolveNameKey(roster, name) then
            table.insert(list, name)
        end
    end
    table.sort(list)
    return list
end

-- Total of an item on own characters, plus a per-character breakdown
function Needs:GetOwnCount(itemID)
    local db = DB()
    local total, parts = 0, {}
    if not db or not itemID then return 0, parts end
    for _, name in ipairs(self:GetOwnCharacters()) do
        local e = db.charInventory[name]
        local b = (e.bags and e.bags[itemID]) or 0
        local k = (e.bank and e.bank[itemID]) or 0
        if b + k > 0 then
            total = total + b + k
            table.insert(parts, { name = name, bags = b, bank = k })
        end
    end
    return total, parts
end

--------------------------------------------------------------------------------
-- Needs: progress and pricing
--------------------------------------------------------------------------------
function Needs:GetBankCount(itemID)
    local inv = VM.db and VM.db.inventory
    local n = 0
    if not inv or not inv.tabs then return 0 end
    for _, t in pairs(inv.tabs) do
        if type(t) == "table" and t.items then
            for _, it in pairs(t.items) do
                if type(it) == "table" and tonumber(it.itemID) == itemID then n = n + (tonumber(it.count) or 0) end
            end
        end
    end
    return n
end

-- Deposits of an item since a time (not deleted, not paired with a withdrawal)
local depositCache = { at = -1, map = {} }
-- A Guild Bank deposit of the item that adds to the bank since `since`. A deposit paired with a
-- withdrawal (a return) only counts when that withdrawal happened before `since`: items borrowed long
-- ago and given back now still fill a need, a take-and-return during the need does not.
local function IsNeedDeposit(tx, itemID, since)
    if tx.type ~= "IN" or tx.deleted or tonumber(tx.itemID) ~= itemID then return false end
    if tx.source ~= "BANK_LOG" and tx.source ~= "FFA_SCAN" then return false end
    if (tonumber(tx.timestamp) or 0) < since then return false end
    if tx.voided then
        local partner = tx.pairId and VM.db.ledger[tx.pairId]
        if partner and (tonumber(partner.timestamp) or 0) >= since then return false end
    end
    return true
end

function Needs:GetDepositedSince(itemID, since)
    local nowGT = (GetTime and GetTime()) or 0
    if depositCache.at ~= nowGT then depositCache = { at = nowGT, map = {} } end
    local key = itemID .. ":" .. since
    if depositCache.map[key] then return depositCache.map[key] end
    local n = 0
    for _, tx in pairs((VM.db and VM.db.ledger) or {}) do
        if IsNeedDeposit(tx, itemID, since) then
            n = n + (tonumber(tx.count) or 0)
        end
    end
    depositCache.map[key] = n
    return n
end

function Needs:InvalidateCaches()
    depositCache = { at = -1, map = {} }
end

function Needs:GetRemaining(need)
    local qty = tonumber(need.qty) or 0
    if need.mode == "STOCK" then
        return math.max(0, qty - self:GetBankCount(need.itemID))
    end
    return math.max(0, qty - self:GetDepositedSince(need.itemID, tonumber(need.createdAt) or 0))
end

function Needs:IsExpired(need)
    local e = tonumber(need.expiresAt) or 0
    return e > 0 and Now() > e
end

-- "OPEN", "FILLED", "EXPIRED", "CLOSED"
function Needs:GetState(need)
    if need.status ~= "OPEN" then return "CLOSED" end
    if self:IsExpired(need) then return "EXPIRED" end
    if self:GetRemaining(need) <= 0 then
        -- A stock level that is met stays listed: it opens again when the bank runs low
        return need.mode == "STOCK" and "STOCKED" or "FILLED"
    end
    return "OPEN"
end

function Needs:IsActive(need)
    return need and self:GetState(need) == "OPEN"
end

-- Payout for n items at a locked AH unit price (rounded to the silver; donation = 0)
function Needs:CalcPayout(need, unitPrice, n)
    n = tonumber(n) or 0
    if n <= 0 or not need then return 0 end
    local raw = 0
    if need.payMode == "PERCENT" then
        raw = (tonumber(unitPrice) or 0) * ((tonumber(need.payValue) or 0) / 100) * n
    elseif need.payMode == "FIXED" then
        raw = (tonumber(need.payValue) or 0) * n
    end
    if raw <= 0 then return 0 end
    -- Whole gold, like member prices: nearest gold, at least 1g
    return math.max(10000, math.floor((raw + 5000) / 10000) * 10000)
end

function Needs:IsPaid(need)
    return need and (need.payMode == "PERCENT" or need.payMode == "FIXED") and (tonumber(need.payValue) or 0) > 0
end

function Needs:DescribePay(need)
    if need.payMode == "PERCENT" then
        return string.format("pays %d%% of AH", tonumber(need.payValue) or 0)
    elseif need.payMode == "FIXED" then
        return "pays " .. VM:FormatMoneyPlain(tonumber(need.payValue) or 0) .. " each"
    end
    return "donation"
end

-- Item data is loaded from the server on first use. Newer clients keep the item functions under
-- C_Item; a hidden tooltip query also makes the server send the item, and its first line is used as
-- the name when the item cache stays empty. Pending items are checked twice a second for 15 seconds.
local function ApiItemInfo(itemID)
    local fn = GetItemInfo or (C_Item and C_Item.GetItemInfo)
    if not fn then return nil end
    local ok, name, link, _, _, _, _, _, _, _, icon = pcall(fn, itemID)
    if ok then return name, link, icon end
    return nil
end

local tipNames = {}
local scanTip
local function TooltipQuery(itemID)
    if not CreateFrame then return end
    if not scanTip then
        scanTip = CreateFrame("GameTooltip", "VaultManagerItemScanTip", nil, "GameTooltipTemplate")
    end
    pcall(function()
        scanTip:SetOwner(WorldFrame or UIParent, "ANCHOR_NONE")
        scanTip:ClearLines()
        scanTip:SetHyperlink("item:" .. itemID)
    end)
end

local function TooltipName()
    local line = _G["VaultManagerItemScanTipTextLeft1"]
    local text = line and line.GetText and line:GetText()
    if type(text) ~= "string" or text == "" then return nil end
    if RETRIEVING_ITEM_INFO and text == RETRIEVING_ITEM_INFO then return nil end
    if text:find("Retrieving") then return nil end
    return text
end

local requestedItems = {}   -- itemID -> give up at (GetTime)
local pollFrame
local function PollItems()
    local nowGT = (GetTime and GetTime()) or 0
    for id, untilAt in pairs(requestedItems) do
        local name = ApiItemInfo(id)
        if not name then
            TooltipQuery(id)
            local t = TooltipName()
            if t then tipNames[id] = t; name = t end
        end
        if name then
            Needs:OnItemInfo(id)
        elseif nowGT > untilAt then
            requestedItems[id] = nil
        end
    end
    if not next(requestedItems) and pollFrame then pollFrame:Hide() end
end

function Needs:RequestItem(itemID)
    itemID = tonumber(itemID)
    if not itemID or itemID <= 0 or requestedItems[itemID] then return end
    requestedItems[itemID] = ((GetTime and GetTime()) or 0) + 15
    if C_Item and C_Item.RequestLoadItemDataByID then pcall(C_Item.RequestLoadItemDataByID, itemID) end
    TooltipQuery(itemID)
    if not pollFrame and CreateFrame then
        pollFrame = CreateFrame("Frame")
        local acc = 0
        pollFrame:SetScript("OnUpdate", function(_, elapsed)
            acc = acc + elapsed
            if acc >= 0.5 then acc = 0; PollItems() end
        end)
    end
    if pollFrame then pollFrame:Show() end
end

-- Names of items seen once (typed IDs, shift-clicks, Ledger, requests) are remembered, so they can be
-- found by name later even when they are not in the bags or the Guild Bank
local function RememberName(itemID, name)
    if not VM.db or not itemID or not name or name == "" or name:find("^Item %d+$") then return end
    VM.db.knownItems = VM.db.knownItems or {}
    VM.db.knownItems[itemID] = name
end
Needs.RememberName = function(_, itemID, name) RememberName(tonumber(itemID), name) end

function Needs:GetItemName(itemID)
    itemID = tonumber(itemID)
    if not itemID then return nil end
    local name = ApiItemInfo(itemID)
    if name then RememberName(itemID, name) return name end
    if tipNames[itemID] then RememberName(itemID, tipNames[itemID]) return tipNames[itemID] end
    local known = VM.db and VM.db.knownItems and VM.db.knownItems[itemID]
    if known then return known end
    -- A vault item already carries its name
    local inv = VM.db and VM.db.inventory
    for _, t in pairs((inv and inv.tabs) or {}) do
        for _, it in pairs((type(t) == "table" and t.items) or {}) do
            if type(it) == "table" and tonumber(it.itemID) == itemID and it.name and it.name ~= "" then return it.name end
        end
    end
    self:RequestItem(itemID)
    return nil
end

function Needs:GetItemIcon(itemID)
    itemID = tonumber(itemID)
    if not itemID then return nil end
    local instant = GetItemInfoInstant or (C_Item and C_Item.GetItemInfoInstant)
    if instant then
        local ok, _, _, _, _, icon = pcall(instant, itemID)
        if ok and icon then return icon end
    end
    local iconFn = GetItemIcon or (C_Item and C_Item.GetItemIconByID)
    if iconFn then
        local ok, icon = pcall(iconFn, itemID)
        if ok and icon then return icon end
    end
    local _, _, icon = ApiItemInfo(itemID)
    return icon
end

-- Items on this character and in the vault, for the New Need picker: { id, name, have }
function Needs:GetPickableItems(filter)
    local seen, list = {}, {}
    filter = (filter and filter ~= "" and not tonumber(filter)) and filter:lower() or nil
    local function Add(id, name, count)
        id = tonumber(id)
        if not id then return end
        if seen[id] then seen[id].have = seen[id].have + (count or 0) return end
        name = name or self:GetItemName(id) or ("Item " .. id)
        if filter and not name:lower():find(filter, 1, true) then return end
        local e = { id = id, name = name, have = count or 0 }
        seen[id] = e
        table.insert(list, e)
    end
    local db = DB()
    local me = VM:CanonicalActor(VM:GetPlayerName())
    local mine = db and db.charInventory[me]
    for id, n in pairs((mine and mine.bags) or {}) do Add(id, nil, n) end
    for id, n in pairs((mine and mine.bank) or {}) do Add(id, nil, n) end
    local inv = VM.db and VM.db.inventory
    for _, t in pairs((inv and inv.tabs) or {}) do
        for _, it in pairs((type(t) == "table" and t.items) or {}) do
            if type(it) == "table" then Add(it.itemID, it.name, 0) end
        end
    end
    -- Items that are not here now: remembered names, Ledger history, requests and other needs
    for id, name in pairs((VM.db and VM.db.knownItems) or {}) do Add(id, name, 0) end
    local function Named(n, id) return type(n) == "string" and n ~= "" and not n:find("^Item %d+$") and n ~= "Gold Request" and tonumber(id) and tonumber(id) > 0 end
    for _, tx in pairs((VM.db and VM.db.ledger) or {}) do
        if Named(tx.itemName, tx.itemID) and tx.itemLink ~= "GOLD" then Add(tx.itemID, tx.itemName, 0) end
    end
    for _, r in pairs((VM.db and VM.db.requests) or {}) do
        if not r.isGoldRequest and Named(r.itemName, r.itemID) then Add(r.itemID, r.itemName, 0) end
    end
    for _, n in pairs((db and db.needs) or {}) do
        if Named(n.itemName, n.itemID) then Add(n.itemID, n.itemName, 0) end
    end
    table.sort(list, function(a, b) return a.name < b.name end)
    return list
end

local function IsPlaceholderName(n, itemID)
    return not n or n == "" or n == ("Item " .. tostring(itemID))
end

function Needs:GetItemLabel(need)
    local name, link = ApiItemInfo(need.itemID)
    if link then return link end
    name = name or self:GetItemName(need.itemID)
    if name then return name end
    if not IsPlaceholderName(need.itemName, need.itemID) then return need.itemName end
    return "|cff999999Item " .. tostring(need.itemID) .. " (loading)|r"
end

-- Item data arrived: fill in names of needs that were created before it was known
function Needs:OnItemInfo(itemID)
    itemID = tonumber(itemID)
    if not itemID then return end
    requestedItems[itemID] = nil
    local db = DB()
    local name = ApiItemInfo(itemID) or tipNames[itemID]
    local touched = false
    for _, n in pairs((db and db.needs) or {}) do
        if n.itemID == itemID then
            touched = true
            if IsPlaceholderName(n.itemName, itemID) and name then n.itemName = name end
        end
    end
    local f = _G["VaultManagerNewNeed"]
    if f and f:IsShown() and f.UpdatePreview then f:UpdatePreview() end
    if touched then self:Refresh() end
end

function Needs:GetSortedNeeds(includeClosed, includeStocked)
    local db = DB()
    local list = {}
    if not db then return list end
    for _, n in pairs(db.needs) do
        local st = n.status ~= "DELETED" and self:GetState(n)
        if st and (includeClosed or st == "OPEN" or (includeStocked and st == "STOCKED")) then
            table.insert(list, n)
        end
    end
    table.sort(list, function(a, b)
        local pa, pb = tonumber(a.priority) or 2, tonumber(b.priority) or 2
        if pa ~= pb then return pa < pb end
        return (a.createdAt or 0) > (b.createdAt or 0)
    end)
    return list
end

function Needs:GetOffersFor(needId, openOnly)
    local db = DB()
    local list = {}
    if not db then return list end
    for _, o in pairs(db.needOffers) do
        if o.needId == needId and (not openOnly or OFFER_OPEN[o.status] or o.status == "DELIVERED") then
            table.insert(list, o)
        end
    end
    table.sort(list, function(a, b) return (a.createdAt or 0) < (b.createdAt or 0) end)
    return list
end

function Needs:GetPendingOfferCount(needId)
    local n = 0
    for _, o in ipairs(self:GetOffersFor(needId)) do
        if OFFER_OPEN[o.status] then n = n + ((tonumber(o.count) or 0) - (tonumber(o.delivered) or 0)) end
    end
    return n
end

function Needs:GetMyOpenOffer(needId)
    local me = VM:GetPlayerName()
    for _, o in ipairs(self:GetOffersFor(needId)) do
        if (OFFER_OPEN[o.status] or o.status == "DELIVERED") and VM:IsSameCharacter(o.member, me) then return o end
    end
    return nil
end

-- Offers waiting for an officer (approval of a paid offer or a payout)
function Needs:GetOfficerActionCount()
    local db = DB()
    if not db then return 0 end
    local n = 0
    for _, o in pairs(db.needOffers) do
        local need = db.needs[o.needId]
        if need and ((o.status == "OFFERED" and self:IsPaid(need)) or (o.status == "DELIVERED" and not o.payoutReq)) then
            n = n + 1
        end
    end
    return n
end

-- Open needs I can help with: { need, have, remaining }
function Needs:GetHelpable()
    local out = {}
    for _, need in ipairs(self:GetSortedNeeds(false)) do
        local have = self:GetOwnCount(need.itemID)
        if have > 0 then
            table.insert(out, { need = need, have = have, remaining = self:GetRemaining(need) })
        end
    end
    return out
end

local function MaxTs()
    local db = DB()
    local m = 0
    if not db then return 0 end
    for _, n in pairs(db.needs) do m = math.max(m, tonumber(n.updatedAt) or 0) end
    for _, o in pairs(db.needOffers) do m = math.max(m, tonumber(o.updatedAt) or 0) end
    return m
end
Needs.GetMaxTimestamp = MaxTs

--------------------------------------------------------------------------------
-- Officer actions on needs
--------------------------------------------------------------------------------
-- Another open need for the same item (shown as a hint when adding one)
function Needs:GetOtherOpenNeed(itemID, exceptId)
    for _, n in pairs((DB() or {}).needs or {}) do
        if n.itemID == tonumber(itemID) and n.id ~= exceptId and n.status == "OPEN" and self:GetState(n) == "OPEN" then return n end
    end
    return nil
end

-- Officer: change an existing need (amount, payment, category, priority, expiry, note; the item only
-- while nobody has offered anything for it)
function Needs:EditNeed(needId, spec)
    if not VM:IsOfficer() then return nil, "Only officers can change guild needs." end
    local db = DB()
    local need = db and db.needs[needId]
    if not need then return nil, "This need no longer exists." end
    local qty = math.floor(tonumber(spec.qty) or 0)
    if qty <= 0 then return nil, "Enter how many the guild needs." end
    local payMode = spec.payMode or "DONATION"
    local payValue = math.floor(tonumber(spec.payValue) or 0)
    if payMode == "PERCENT" then payValue = math.max(1, math.min(100, payValue)) end
    if payMode == "FIXED" and payValue <= 0 then return nil, "Enter the price per item." end
    if payMode == "DONATION" then payValue = 0 end
    local changes = {
        mode = (spec.mode == "STOCK") and "STOCK" or "COUNT",
        qty = qty, payMode = payMode, payValue = payValue,
        category = (spec.category == "RAID") and "RAID" or "MEMBER",
        priority = math.max(1, math.min(3, tonumber(spec.priority) or 2)),
        expiresAt = tonumber(spec.expiresAt) or 0,
        note = tostring(spec.note or ""):sub(1, 60),
    }
    local newItem = tonumber(spec.itemID)
    if newItem and newItem > 0 and newItem ~= need.itemID then
        if #self:GetOffersFor(needId) > 0 then return nil, "The item cannot change after members offered it. Create a new need instead." end
        changes.itemID = newItem
        changes.itemName = self:GetItemName(newItem) or ("Item " .. newItem)
    end
    self:UpdateNeed(needId, changes)
    return need
end

function Needs:CreateNeed(spec)
    if not VM:IsOfficer() then return nil, "Only officers can add guild needs." end
    local db = DB()
    if not db or not spec then return nil end
    local itemID = tonumber(spec.itemID)
    local qty = math.floor(tonumber(spec.qty) or 0)
    if not itemID or itemID <= 0 then return nil, "Choose an item (shift-click it into the box, or type its name or ID)." end
    if qty <= 0 then return nil, "Enter how many the guild needs." end
    local payMode = spec.payMode or "DONATION"
    local payValue = math.floor(tonumber(spec.payValue) or 0)
    if payMode == "PERCENT" then payValue = math.max(1, math.min(100, payValue)) end
    if payMode == "FIXED" and payValue <= 0 then return nil, "Enter the price per item." end
    if payMode == "DONATION" then payValue = 0 end
    local now = Now()
    local name = spec.itemName
    if not name or name == "" then name = self:GetItemName(itemID) end
    local need = {
        id = spec.id or NewID("NEED"),
        itemID = itemID,
        itemName = name or ("Item " .. itemID),
        mode = (spec.mode == "STOCK") and "STOCK" or "COUNT",
        qty = qty,
        payMode = payMode,
        payValue = payValue,
        category = (spec.category == "RAID") and "RAID" or "MEMBER",
        priority = math.max(1, math.min(3, tonumber(spec.priority) or 2)),
        expiresAt = tonumber(spec.expiresAt) or 0,
        note = tostring(spec.note or ""):sub(1, 60),
        status = "OPEN",
        createdBy = VM:CanonicalActor(VM:GetPlayerName()),
        createdAt = now,
        updatedAt = now,
    }
    db.needs[need.id] = need
    self:Broadcast(need)
    self:Refresh()
    return need
end

function Needs:UpdateNeed(needId, changes)
    if not VM:IsOfficer() then return end
    local db = DB()
    local need = db and db.needs[needId]
    if not need then return end
    for k, v in pairs(changes or {}) do need[k] = v end
    need.updatedAt = math.max(Now(), (need.updatedAt or 0) + 1)
    self:Broadcast(need)
    self:Refresh()
end

function Needs:CloseNeed(needId) self:UpdateNeed(needId, { status = "CLOSED" }) end
function Needs:ReopenNeed(needId) self:UpdateNeed(needId, { status = "OPEN" }) end
function Needs:DeleteNeed(needId)
    -- Delivered items waiting for a payout would disappear from view: settle them first
    for _, o in ipairs(self:GetOffersFor(needId)) do
        if o.status == "DELIVERED" then
            VM:Print("|cffff4444Pay or keep the delivered offers of this need before deleting it.|r")
            return false
        end
    end
    self:UpdateNeed(needId, { status = "DELETED" })
    -- Open offers of a deleted need are cancelled
    for _, o in ipairs(self:GetOffersFor(needId)) do
        if OFFER_OPEN[o.status] then self:SetOfferStatus(o, "CANCELLED") end
    end
end

--------------------------------------------------------------------------------
-- Offers
--------------------------------------------------------------------------------
function Needs:SetOfferStatus(offer, status, extra)
    offer.status = status
    for k, v in pairs(extra or {}) do offer[k] = v end
    offer.by = VM:CanonicalActor(VM:GetPlayerName())
    offer.updatedAt = math.max(Now(), (offer.updatedAt or 0) + 1)
    self:BroadcastOffer(offer)
end

function Needs:CreateOffer(needId, count)
    local db = DB()
    local need = db and db.needs[needId]
    if not need or not self:IsActive(need) then return nil, "This need is no longer open." end
    count = math.floor(tonumber(count) or 0)
    if count <= 0 then return nil, "Enter how many you want to give." end
    if self:GetMyOpenOffer(needId) then return nil, "You already offered items for this need." end
    local remaining = self:GetRemaining(need)
    if remaining > 0 and count > remaining then
        return nil, string.format("The guild only needs %d more.", remaining)
    end
    local now = Now()
    local me = VM:CanonicalActor(VM:GetPlayerName())
    local offer = {
        id = NewID("NOFF"),
        needId = needId,
        member = me,
        itemID = need.itemID,
        count = count,
        status = "OFFERED",
        createdAt = now,
        updatedAt = now,
        approvedBy = "",
        unitPrice = 0,
        delivered = 0,
        depositTx = "",
        payoutReq = "",
        payout = 0,
        by = me,
    }
    db.needOffers[offer.id] = offer
    self:BroadcastOffer(offer)
    if self:IsPaid(need) then
        VM:Print(string.format("Offer sent: %dx %s. Wait for an officer to approve it, then deposit the items in the Guild Bank.", count, self:GetItemLabel(need)))
    else
        VM:Print(string.format("Offer sent: %dx %s. Deposit the items in the Guild Bank; you are credited automatically.", count, self:GetItemLabel(need)))
    end
    self:Refresh()
    return offer
end

function Needs:CancelOffer(offerId)
    local db = DB()
    local o = db and db.needOffers[offerId]
    if not o or not OFFER_OPEN[o.status] then return end
    if not VM:IsSameCharacter(o.member, VM:GetPlayerName()) and not VM:IsOfficer() then return end
    self:SetOfferStatus(o, "CANCELLED")
    self:Refresh()
end

-- Officer: approve a paid offer (locks the AH price used for the payout)
function Needs:ApproveOffer(offerId)
    if not VM:IsOfficer() then return end
    local db = DB()
    local o = db and db.needOffers[offerId]
    local need = o and db.needs[o.needId]
    if not o or not need or o.status ~= "OFFERED" then return end
    local unit = VM:GetItemAHPrice(need.itemID) or 0
    self:SetOfferStatus(o, "APPROVED", { approvedBy = VM:CanonicalActor(VM:GetPlayerName()), unitPrice = unit })
    self:Refresh()
end

function Needs:DeclineOffer(offerId)
    if not VM:IsOfficer() then return end
    local db = DB()
    local o = db and db.needOffers[offerId]
    if not o or not OFFER_OPEN[o.status] then return end
    self:SetOfferStatus(o, "DECLINED")
    self:Refresh()
end

-- Officer: delivered items are kept without payment (the member keeps the full credit)
function Needs:KeepAsDonation(offerId)
    if not VM:IsOfficer() then return end
    local db = DB()
    local o = db and db.needOffers[offerId]
    if not o or o.status ~= "DELIVERED" then return end
    self:SetOfferStatus(o, "DONE", { payout = 0 })
    self:Refresh()
end

-- Officer: create the payout as an approved gold request to the member (Withdraw -> Mail/Trade -> Complete)
function Needs:CreatePayout(offerId)
    if not VM:IsOfficer() then return nil end
    local db = DB()
    local o = db and db.needOffers[offerId]
    local need = o and db.needs[o.needId]
    if not o or not need or o.status ~= "DELIVERED" then return nil end
    if o.payoutReq and o.payoutReq ~= "" and VM.db.requests[o.payoutReq] then return VM.db.requests[o.payoutReq] end
    local amount = tonumber(o.payout) or 0
    if amount <= 0 then
        self:SetOfferStatus(o, "DONE", { payout = 0 })
        return nil
    end
    local now = Now()
    local me = VM:GetPlayerName()
    local label = need.itemName or ("Item " .. tostring(need.itemID))
    local reqID = string.format("REQ_GOLD_%s_%d_%d", me:gsub("%s", ""), now, math.random(1000, 9999))
    local req = {
        id = reqID,
        requester = o.member,
        isGoldRequest = true,
        guildCategory = need.category or "MEMBER",
        itemID = 0, itemLink = "GOLD", itemName = "Gold Request",
        count = 1, tab = 0,
        goldAmount = amount,
        status = "APPROVED",
        createdAt = now, updatedAt = now,
        approvedBy = me, approvedAt = now,
        preparedBy = "", preparedAt = 0,
        fulfilledBy = "", completedAt = 0, completedMethod = "",
        quotedUnitPrice = amount, quotedTotalPrice = amount, priceAtRequest = amount,
        priceMode = "NEED_PAYOUT", pricePercent = 0,
        reason = string.format("Payout: %dx %s", tonumber(o.delivered) or 0, label):sub(1, 60),
    }
    VM.db.requests[reqID] = req
    VM.Comms:BroadcastRequest(req)
    self:SetOfferStatus(o, "DELIVERED", { payoutReq = reqID })
    VM:Print(string.format("Payout of %s to %s added to Requests: Withdraw it at the Guild Bank, then send it by mail or trade.",
        VM:FormatMoney(amount), o.member))
    if VM.Minimap and VM.Minimap.UpdateBadge then VM.Minimap:UpdateBadge() end
    self:Refresh()
    return req
end

-- Keep offers in step with their payout request (fulfilled -> DONE, cancelled -> back to awaiting payout)
function Needs:ReconcilePayouts()
    if not VM:IsOfficer() then return end
    local db = DB()
    if not db then return end
    for _, o in pairs(db.needOffers) do
        if o.status == "DELIVERED" and o.payoutReq and o.payoutReq ~= "" then
            local req = VM.db.requests[o.payoutReq]
            if req and req.status == "FULFILLED" then
                self:SetOfferStatus(o, "DONE")
            elseif req and (req.status == "REJECTED" or req.status == "WRITTEN_OFF") then
                self:SetOfferStatus(o, "DELIVERED", { payoutReq = "" })
            end
        end
    end
end

function Needs:OnRequestCompleted(req)
    if req and req.priceMode == "NEED_PAYOUT" then self:ReconcilePayouts() end
end

-- Officers: match Guild Bank deposits to open offers (same main, same item, after the offer)
function Needs:MatchDeposits()
    if not VM:IsOfficer() then return 0 end
    local db = DB()
    if not db then return 0 end
    local used = {}
    for _, o in pairs(db.needOffers) do
        for id in tostring(o.depositTx or ""):gmatch("[^,]+") do used[id] = true end
    end
    local offers = {}
    for _, o in pairs(db.needOffers) do
        if OFFER_OPEN[o.status] and db.needs[o.needId] then table.insert(offers, o) end
    end
    table.sort(offers, function(a, b) return (a.createdAt or 0) < (b.createdAt or 0) end)
    local matched = 0
    for _, o in ipairs(offers) do
        local need = db.needs[o.needId]
        local main = VM:GetMainFor(o.member)
        local since = (tonumber(o.createdAt) or 0) - 300
        -- The member's deposits since the offer (oldest first, up to 3, until the offered amount)
        local cands = {}
        for id, tx in pairs(VM.db.ledger or {}) do
            if not used[id] and IsNeedDeposit(tx, need.itemID, since) and VM:GetMainFor(tx.player) == main then
                table.insert(cands, tx)
            end
        end
        table.sort(cands, function(a, b) return (a.timestamp or 0) < (b.timestamp or 0) end)
        local ids, got, first = {}, 0, cands[1]
        for _, tx in ipairs(cands) do
            if got >= (tonumber(o.count) or 0) or #ids >= 3 then break end
            table.insert(ids, tx.id)
            used[tx.id] = true
            got = got + (tonumber(tx.count) or 0)
        end
        if first then
            local delivered = math.min(got, tonumber(o.count) or 0)
            local depositTx = table.concat(ids, ",")
            local unit = tonumber(o.unitPrice) or 0
            if unit <= 0 then unit = VM:GetItemAHPrice(need.itemID) or tonumber(first.unitPriceAtTime) or 0 end
            local payout = self:CalcPayout(need, unit, delivered)
            if payout > 0 then
                self:SetOfferStatus(o, "DELIVERED", { delivered = delivered, depositTx = depositTx, unitPrice = unit, payout = payout })
                VM:Print(string.format("%s delivered %dx %s for a guild need: payout %s is due (Guild Needs).",
                    o.member, delivered, self:GetItemLabel(need), VM:FormatMoney(payout)))
            else
                self:SetOfferStatus(o, "DONE", { delivered = delivered, depositTx = depositTx, unitPrice = unit, payout = 0 })
            end
            matched = matched + 1
        end
    end
    matched = matched + self:AutoOfferDeposits(used)
    return matched
end

-- Paid needs: a member who deposits the item without offering first still gets paid. Each such deposit
-- becomes a delivered offer with the payout due. The offer id comes from the deposit id, so several
-- officers matching at the same time create the same offer (never a double payout).
function Needs:AutoOfferDeposits(used)
    local db = DB()
    local made = 0
    if not db then return 0 end
    for _, need in pairs(db.needs) do
        if need.status == "OPEN" and self:IsPaid(need) then
            local since = tonumber(need.createdAt) or 0
            -- Items already covered by this need's offers (COUNT needs never pay more than asked)
            local covered = 0
            for _, o in ipairs(self:GetOffersFor(need.id)) do
                if o.status == "DELIVERED" or o.status == "DONE" then covered = covered + (tonumber(o.delivered) or 0) end
            end
            local cands = {}
            for id, tx in pairs(VM.db.ledger or {}) do
                if not used[id] and IsNeedDeposit(tx, need.itemID, since)
                    and tx.player ~= "GUILD" and tx.player ~= "UNATTRIBUTED" and not db.needOffers["NOFFA" .. id] then
                    table.insert(cands, tx)
                end
            end
            table.sort(cands, function(a, b) return (a.timestamp or 0) < (b.timestamp or 0) end)
            for _, tx in ipairs(cands) do
                local room = (need.mode == "STOCK") and (tonumber(need.qty) or 0) or ((tonumber(need.qty) or 0) - covered)
                if room <= 0 then break end
                local n = math.min(tonumber(tx.count) or 0, room)
                local unit = VM:GetItemAHPrice(need.itemID) or tonumber(tx.unitPriceAtTime) or 0
                local payout = self:CalcPayout(need, unit, n)
                if n > 0 and payout > 0 then
                    local now = Now()
                    local member = VM:CanonicalActor(tx.player)
                    local o = {
                        id = "NOFFA" .. tx.id, needId = need.id, member = member, itemID = need.itemID,
                        count = n, status = "DELIVERED", createdAt = tonumber(tx.timestamp) or now, updatedAt = now,
                        approvedBy = "", unitPrice = unit, delivered = n, depositTx = tx.id, payoutReq = "", payout = payout,
                        by = VM:CanonicalActor(VM:GetPlayerName()),
                    }
                    db.needOffers[o.id] = o
                    used[tx.id] = true
                    covered = covered + n
                    self:BroadcastOffer(o)
                    VM:Print(string.format("%s deposited %dx %s for a guild need without an offer: payout %s is due (Guild Needs).",
                        member, n, self:GetItemLabel(need), VM:FormatMoney(payout)))
                    made = made + 1
                end
            end
        end
    end
    return made
end

function Needs:AfterScan()
    self:InvalidateCaches()
    local ok, err = pcall(function()
        self:MatchDeposits()
        self:ReconcilePayouts()
    end)
    if not ok then VM:LogDebug("Needs:AfterScan failed: " .. tostring(err)) end
end

function Needs:Prune()
    local db = DB()
    if not db then return end
    local cutoff = Now() - PRUNE_AFTER
    for id, o in pairs(db.needOffers) do
        if (o.status == "DONE" or o.status == "CANCELLED" or o.status == "DECLINED") and (o.updatedAt or 0) < cutoff then
            db.needOffers[id] = nil
        end
    end
    for id, n in pairs(db.needs) do
        if (n.status == "DELETED" or n.status == "CLOSED") and (n.updatedAt or 0) < cutoff then
            db.needs[id] = nil
        end
    end
end

function Needs:Wipe()
    if not VM.db then return end
    VM.db.needs = {}
    VM.db.needOffers = {}
end

--------------------------------------------------------------------------------
-- Sync
--------------------------------------------------------------------------------
local function Esc(s) return VM.Comms.EscapeStr(s) end
local function Unesc(s) return VM.Comms.UnescapeStr(s) end

-- Room left for a payload once the guild name is appended
local function MaxPayload()
    return 255 - 1 - #Esc(GetGuildInfo and GetGuildInfo("player") or "")
end

function Needs:Broadcast(need)
    if not VM.Comms or not need then return end
    local function Build(name, note)
        return string.format("NEED|%s|%d|%s|%d|%s|%d|%s|%d|%d|%s|%s|%d|%d|%s|%s",
            Esc(need.id), tonumber(need.itemID) or 0, need.mode or "COUNT", tonumber(need.qty) or 0,
            need.payMode or "DONATION", tonumber(need.payValue) or 0, need.category or "MEMBER",
            tonumber(need.priority) or 2, math.floor(tonumber(need.expiresAt) or 0), need.status or "OPEN",
            Esc(need.createdBy or ""), math.floor(tonumber(need.createdAt) or 0), math.floor(tonumber(need.updatedAt) or 0),
            Esc(name), Esc(note))
    end
    local name, note = (need.itemName or ""):sub(1, 40), (need.note or ""):sub(1, 60)
    local payload, maxLen = Build(name, note), MaxPayload()
    -- Too long: shorten the note, then the item name (receivers look the name up themselves)
    while #payload > maxLen and #note > 0 do
        note = note:sub(1, math.max(0, #note - (#payload - maxLen) - 1))
        payload = Build(name, note)
    end
    if #payload > maxLen then payload = Build("", note) end
    VM.Comms:SendRaw(payload)
end

function Needs:BroadcastOffer(o)
    if not VM.Comms or not o then return end
    local function Build(depositTx, by)
        return string.format("NOFFER|%s|%s|%s|%d|%d|%s|%d|%d|%s|%d|%d|%s|%s|%d|%s",
            Esc(o.id), Esc(o.needId), Esc(o.member), tonumber(o.itemID) or 0, tonumber(o.count) or 0, o.status or "OFFERED",
            math.floor(tonumber(o.createdAt) or 0), math.floor(tonumber(o.updatedAt) or 0), Esc(o.approvedBy or ""),
            math.floor(tonumber(o.unitPrice) or 0), tonumber(o.delivered) or 0, Esc(depositTx), Esc(o.payoutReq or ""),
            math.floor(tonumber(o.payout) or 0), Esc(by))
    end
    local maxLen = MaxPayload()
    local payload = Build(o.depositTx or "", o.by or "")
    -- Too long: leave out who changed it last, then keep only the first deposit id
    if #payload > maxLen then payload = Build(o.depositTx or "", "") end
    if #payload > maxLen then payload = Build((tostring(o.depositTx or "")):match("^[^,]*") or "", "") end
    VM.Comms:SendRaw(payload)
end

-- Several new needs arriving together are announced in one chat line
local announceQueue = {}
local function FlushAnnouncements()
    local list = announceQueue
    announceQueue = {}
    if #list == 0 or not Needs:NotificationsEnabled() then return end
    local parts = {}
    for i, need in ipairs(list) do
        if i > 3 then table.insert(parts, string.format("+%d more", #list - 3)) break end
        local have = Needs:GetOwnCount(need.itemID)
        local s = string.format("%dx %s (%s)", tonumber(need.qty) or 0, Needs:GetItemLabel(need), Needs:DescribePay(need))
        if have > 0 then s = s .. string.format(" |cff44dd77- you have %d|r", have) end
        table.insert(parts, s)
    end
    print(string.format("|cff00ccff[Vault Manager]|r |cffffd700Guild needs:|r %s. Open |cffffff00/vm|r > Guild Needs.", table.concat(parts, "; ")))
end

local function Announce(need)
    table.insert(announceQueue, need)
    if #announceQueue == 1 then
        if C_Timer and C_Timer.After then C_Timer.After(3, FlushAnnouncements) else FlushAnnouncements() end
    end
end

function Needs:OnMessage(cmd, parts, sender, fromOfficer)
    local db = DB()
    if not db then return end
    local resetAt = tonumber(VM.db.epochAt) or 0
    if cmd == "NEED" then
        if not fromOfficer then return end
        local need = {
            id = Unesc(parts[2] or ""),
            itemID = tonumber(parts[3]) or 0,
            mode = parts[4] == "STOCK" and "STOCK" or "COUNT",
            qty = tonumber(parts[5]) or 0,
            payMode = parts[6] or "DONATION",
            payValue = tonumber(parts[7]) or 0,
            category = parts[8] == "RAID" and "RAID" or "MEMBER",
            priority = tonumber(parts[9]) or 2,
            expiresAt = tonumber(parts[10]) or 0,
            status = parts[11] or "OPEN",
            createdBy = Unesc(parts[12] or ""),
            createdAt = tonumber(parts[13]) or 0,
            updatedAt = tonumber(parts[14]) or 0,
            itemName = Unesc(parts[15] or ""),
            note = Unesc(parts[16] or ""),
        }
        if need.id == "" or need.itemID <= 0 then return end
        if resetAt > 0 and need.createdAt > 0 and need.createdAt < resetAt then return end
        local existing = db.needs[need.id]
        if existing and need.updatedAt <= (existing.updatedAt or 0) then return end
        db.needs[need.id] = need
        if not existing and need.status == "OPEN" and (Now() - need.createdAt) < NEW_NOTICE_WINDOW then
            Announce(need)
        end
        self:Refresh()
    elseif cmd == "NOFFER" then
        local o = {
            id = Unesc(parts[2] or ""),
            needId = Unesc(parts[3] or ""),
            member = Unesc(parts[4] or ""),
            itemID = tonumber(parts[5]) or 0,
            count = tonumber(parts[6]) or 0,
            status = parts[7] or "OFFERED",
            createdAt = tonumber(parts[8]) or 0,
            updatedAt = tonumber(parts[9]) or 0,
            approvedBy = Unesc(parts[10] or ""),
            unitPrice = tonumber(parts[11]) or 0,
            delivered = tonumber(parts[12]) or 0,
            depositTx = Unesc(parts[13] or ""),
            payoutReq = Unesc(parts[14] or ""),
            payout = tonumber(parts[15]) or 0,
            by = Unesc(parts[16] or ""),
        }
        if o.id == "" or o.needId == "" then return end
        if resetAt > 0 and o.createdAt > 0 and o.createdAt < resetAt then return end
        local existing = db.needOffers[o.id]
        if existing and o.updatedAt <= (existing.updatedAt or 0) then return end
        if not fromOfficer then
            -- Members create their own offers and cancel their own open ones
            local own = VM:IsSameCharacter(o.member, sender)
            local isNew = (not existing) and o.status == "OFFERED" and own
            local isCancel = existing and own and VM:IsSameCharacter(existing.member, sender)
                and OFFER_OPEN[existing.status] and o.status == "CANCELLED"
            if not isNew and not isCancel then return end
        end
        db.needOffers[o.id] = o
        local need = db.needs[o.needId]
        if not existing and o.status == "OFFERED" and VM:IsOfficer() then
            VM:Print(string.format("%s offers %dx %s for a guild need%s.", o.member, o.count,
                need and self:GetItemLabel(need) or "items", (need and self:IsPaid(need)) and " (approve it in Guild Needs)" or ""))
        elseif not existing and o.status == "DELIVERED" and VM:IsSameCharacter(o.member, VM:GetPlayerName()) then
            VM:Print(string.format("Thank you! Your %dx %s for the guild is registered: an officer will pay you %s.",
                tonumber(o.delivered) or o.count, need and self:GetItemLabel(need) or "items", VM:FormatMoney(o.payout)))
        elseif existing and existing.status ~= o.status and VM:IsSameCharacter(o.member, VM:GetPlayerName()) then
            if o.status == "APPROVED" then
                VM:Print(string.format("Your offer of %dx %s was approved: deposit the items in the Guild Bank.", o.count, need and self:GetItemLabel(need) or "items"))
            elseif o.status == "DECLINED" then
                VM:Print(string.format("Your offer of %dx %s was declined.", o.count, need and self:GetItemLabel(need) or "items"))
            elseif o.status == "DONE" then
                VM:Print(string.format("Thank you! Your %dx %s for the guild is booked%s.", tonumber(o.delivered) or o.count,
                    need and self:GetItemLabel(need) or "items", (tonumber(o.payout) or 0) > 0 and (" (payout " .. VM:FormatMoney(o.payout) .. ")") or ""))
            end
        end
        self:Refresh()
    end
end

-- A peer said HELLO: send what changed since its newest need/offer (peers on 1.6.0+ only)
local lastNeedSyncAt = -100
function Needs:OnPeerHello(peerTs)
    if peerTs == nil then return end
    local mine = MaxTs()
    if mine <= peerTs then return end
    local delay = (VM:IsOfficer() and 1 or 3) + math.random() * 3
    local function Send()
        local nowGT = (GetTime and GetTime()) or 0
        if (nowGT - lastNeedSyncAt) < 10 then return end
        lastNeedSyncAt = nowGT
        local db = DB()
        if not db then return end
        local sent = 0
        for _, n in pairs(db.needs) do
            if (n.updatedAt or 0) > peerTs and sent < 40 then self:Broadcast(n); sent = sent + 1 end
        end
        for _, o in pairs(db.needOffers) do
            if (o.updatedAt or 0) > peerTs and sent < 80 then self:BroadcastOffer(o); sent = sent + 1 end
        end
    end
    if C_Timer and C_Timer.After then C_Timer.After(delay, Send) else Send() end
end

-- Another peer just synced needs: skip our own copy of the same data
function Needs:NoteNeedTraffic()
    lastNeedSyncAt = (GetTime and GetTime()) or 0
end

--------------------------------------------------------------------------------
-- Notifications, tooltip, events
--------------------------------------------------------------------------------
function Needs:LoginReminder()
    if not self:NotificationsEnabled() then return end
    local list = self:GetHelpable()
    if #list == 0 then return end
    local parts = {}
    for i, h in ipairs(list) do
        if i > 3 then table.insert(parts, string.format("+%d more", #list - 3)) break end
        table.insert(parts, string.format("%s (you have %d)", self:GetItemLabel(h.need), h.have))
    end
    print(string.format("|cff00ccff[Vault Manager]|r |cffffd700You have items the guild needs:|r %s. Open |cffffff00/vm|r > Guild Needs.", table.concat(parts, ", ")))
end

local function AddTooltipLine(tooltip)
    if not tooltip or not tooltip.GetItem then return end
    local ok, _, link = pcall(tooltip.GetItem, tooltip)
    if not ok then return end
    local itemID = ItemIDFromLink(link)
    if not itemID or not VM.db or VM.isUnguilded then return end
    for _, need in pairs(VM.db.needs or {}) do
        if need.itemID == itemID and Needs:IsActive(need) then
            tooltip:AddLine(string.format("Guild needs %d more (%s)", Needs:GetRemaining(need), Needs:DescribePay(need)), 1, 0.84, 0)
            return
        end
    end
end

function Needs:InstallTooltip()
    if self.tooltipInstalled then return end
    self.tooltipInstalled = true
    if TooltipDataProcessor and TooltipDataProcessor.AddTooltipPostCall and Enum and Enum.TooltipDataType and Enum.TooltipDataType.Item then
        pcall(TooltipDataProcessor.AddTooltipPostCall, Enum.TooltipDataType.Item, function(tooltip)
            if tooltip == GameTooltip or tooltip == ItemRefTooltip then AddTooltipLine(tooltip) end
        end)
    else
        for _, tt in ipairs({ GameTooltip, ItemRefTooltip }) do
            if tt and tt.HookScript then pcall(tt.HookScript, tt, "OnTooltipSetItem", AddTooltipLine) end
        end
    end
end

function Needs:Refresh()
    self:InvalidateCaches()
    if VM.Comms and VM.Comms.ScheduleUIRefresh then VM.Comms.ScheduleUIRefresh()
    elseif VM.UI and VM.UI.RefreshAll then VM.UI:RefreshAll() end
end

function Needs:Init()
    if self.frame then return end
    local f = CreateFrame("Frame")
    self.frame = f
    local function SafeRegister(ev) pcall(f.RegisterEvent, f, ev) end
    SafeRegister("BAG_UPDATE")
    SafeRegister("BANKFRAME_OPENED")
    SafeRegister("BANKFRAME_CLOSED")
    SafeRegister("PLAYERBANKSLOTS_CHANGED")
    SafeRegister("GET_ITEM_INFO_RECEIVED")
    local bagPending = false
    f:SetScript("OnEvent", function(_, event, arg1)
        if event == "GET_ITEM_INFO_RECEIVED" then
            Needs:OnItemInfo(arg1)
        elseif event == "BANKFRAME_OPENED" then
            Needs.bankOpen = true
            Needs:ScanOwnInventory(true)
        elseif event == "BANKFRAME_CLOSED" then
            Needs.bankOpen = false
        elseif event == "PLAYERBANKSLOTS_CHANGED" then
            if Needs.bankOpen then Needs:ScanOwnInventory(true) end
        elseif event == "BAG_UPDATE" and not bagPending then
            bagPending = true
            local function Run()
                bagPending = false
                Needs:ScanOwnInventory(Needs.bankOpen)
            end
            if C_Timer and C_Timer.After then C_Timer.After(2, Run) else Run() end
        end
    end)
    self:InstallTooltip()
    self:Prune()
    if C_Timer and C_Timer.After then
        C_Timer.After(5, function() Needs:ScanOwnInventory(false) end)
        C_Timer.After(25, function() Needs:LoginReminder() end)
    end
end
