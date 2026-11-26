local _, VM = ...
VM.BankScanner = {}
local Scanner = VM.BankScanner

local MAX_SLOTS_PER_TAB = 98
local lastScanTime = 0
local SCAN_COOLDOWN = 2.0
local debounceTimer = nil
local DEBOUNCE_DELAY = 0.6
local isScanning = false
local ignoreEventsUntil = 0
local suppressChatPrint = false

Scanner.scanState = "READY" -- "READY" | "SCANNING" | "COMPLETE" | "STALE"

local GB_API = {
    GetNumTabs = function() 
        local n = GetNumGuildBankTabs and GetNumGuildBankTabs() or 0 
        if n > 0 then return n end
        local inv = VM.db and VM.db.inventory
        if inv and inv.numTabs and inv.numTabs > 0 then return inv.numTabs end
        return 1
    end,
    GetTabInfo = function(tab)
        if GetGuildBankTabInfo then return GetGuildBankTabInfo(tab) end
    end,
    SetTab = function(tab)
        if SetCurrentGuildBankTab then SetCurrentGuildBankTab(tab) end
    end,
    QueryTab = function(tab)
        if QueryGuildBankTab then QueryGuildBankTab(tab) end
    end,
    GetItemInfo = function(tab, slot)
        if GetGuildBankItemInfo then return GetGuildBankItemInfo(tab, slot) end
    end,
    GetItemLink = function(tab, slot)
        if GetGuildBankItemLink then return GetGuildBankItemLink(tab, slot) end
    end,
    QueryLog = function(tab)
        if QueryGuildBankLog then QueryGuildBankLog(tab) end
    end,
    GetNumTransactions = function(tab)
        if GetNumGuildBankTransactions then return GetNumGuildBankTransactions(tab) or 0 end
        return 0
    end,
    GetTransaction = function(tab, idx)
        if GetGuildBankTransaction then return GetGuildBankTransaction(tab, idx) end
    end,
    GetNumMoneyTransactions = function()
        if GetNumGuildBankMoneyTransactions then return GetNumGuildBankMoneyTransactions() or 0 end
        return 0
    end,
    GetMoneyTransaction = function(idx)
        if GetGuildBankMoneyTransaction then return GetGuildBankMoneyTransaction(idx) end
    end,
}

-- Guild bank log lines report how long ago they happened (years, months, days, hours).
-- Convert that to an approximate absolute timestamp. Hours are truncated by the game, so
-- the result is at most ~1 hour later than the real time (more for entries a month+ old).
-- Returns nil when the client provides no time data.
local function LogTimeToTimestamp(years, months, days, hours)
    if years == nil and months == nil and days == nil and hours == nil then return nil end
    local ago = ((tonumber(years) or 0) * 365 + (tonumber(months) or 0) * 30 + (tonumber(days) or 0)) * 86400
        + (tonumber(hours) or 0) * 3600
    return time() - ago
end

-- How far a log line's computed time may drift between scans.
local function LogTimeSlack(years, months)
    if (tonumber(years) or 0) > 0 or (tonumber(months) or 0) > 0 then
        return 3 * 86400 -- month/year values are coarse approximations
    end
    return 2 * 3600
end

-- Gold log lines older than this are not imported: ledger entries older than 60 days are
-- rolled into monthly summaries, after which a still-visible log line could be re-imported.
local MAX_GOLD_LOG_AGE = 55 * 86400

-- Officer hand-outs (request fulfillments and manual assignments) explain an officer's
-- withdrawal on a Free-for-All tab, so the withdrawal must not be recorded a second time.
local HANDOUT_MATCH_WINDOW = 24 * 3600

local function IsOfficerHandout(tx)
    return tx.type == "OUT" and (tx.source == "REQUEST" or tx.source == "MANUAL_ASSIGN")
end

local function HandoutMatchesLogLine(tx, data)
    if tx.deleted then return false end
    local withdrawer = VM:NormalizeName(tx.withdrawnBy or tx.officer or "")
    if withdrawer ~= data.normName then return false end
    if tonumber(tx.count) ~= data.count then return false end
    -- Entries received from other officers do not carry the tab, so a missing tab matches any.
    if tx.tab ~= nil and tonumber(tx.tab) ~= data.tab then return false end
    -- Request entries may store the item name in itemID when the ID was unknown; fall back to the link.
    local txID = tonumber(tx.itemID) or tonumber(tostring(tx.itemLink or ""):match("item:(%d+)"))
    local txItemKey = (txID and txID > 0) and tostring(txID) or tostring(tx.itemLink or tx.itemName or "")
    local dataItemKey = (data.itemID > 0) and tostring(data.itemID) or data.cleanLink
    if txItemKey ~= dataItemKey then return false end
    if data.logTs then
        return math.abs((tx.timestamp or 0) - data.logTs) <= HANDOUT_MATCH_WINDOW
    end
    return math.abs((tx.timestamp or 0) - data.computedTimestamp) <= 172800
end

-- The person who appears in the bank's money log for a log-imported gold entry.
-- Deposits may since have been reassigned to another member; rawSender keeps the original.
local function GoldLogActor(tx)
    if tx.rawSender and tx.rawSender ~= "" then return tx.rawSender end
    return tx.player
end

function Scanner:GetScanStatus()
    local isBankOpen = GuildBankFrame and GuildBankFrame:IsVisible()
    if self.scanState == "SCANNING" then
        return "SCANNING", "Scanning...", { 0.85, 0.65, 0.15, 1 }
    elseif self.scanState == "COMPLETE" or (VM.db and VM.db.inventory and VM.db.inventory.lastScan and VM.db.inventory.lastScan > 0) then
        local inv = VM.db and VM.db.inventory
        local lastSyncedFrom = inv and inv.lastSyncedFrom
        local scannedBy = inv and inv.scannedBy
        local lastScanBy = inv and inv.lastScanBy
        local pName = UnitName("player") or VM:GetPlayerName()
        local isSynced = (lastSyncedFrom and lastSyncedFrom ~= "") or (scannedBy and scannedBy ~= "" and scannedBy ~= pName) or (lastScanBy and lastScanBy ~= "" and lastScanBy ~= pName)

        if isSynced then
            return "COMPLETE", "Synced", { 0.20, 0.75, 0.35, 1 }
        else
            return "COMPLETE", "Scan Complete", { 0.20, 0.75, 0.35, 1 }
        end
    elseif isBankOpen and self.scanState == "STALE" then
        return "STALE", "Force Scan", { 0.85, 0.30, 0.30, 1 }
    elseif isBankOpen then
        return "READY", "Scan Bank", { 0.25, 0.55, 0.85, 1 }
    else
        return "READY", "Bank Closed", { 0.40, 0.40, 0.45, 1 }
    end
end

function Scanner:Init()
    local f = CreateFrame("Frame")
    f:RegisterEvent("GUILDBANKFRAME_OPENED")
    f:RegisterEvent("GUILDBANKFRAME_CLOSED")
    f:RegisterEvent("GUILDBANKBAGSLOTS_CHANGED")
    f:RegisterEvent("GUILDBANKLOG_UPDATE")
    f:RegisterEvent("GUILDBANK_UPDATE_MONEY")
    f:RegisterEvent("GUILDBANK_UPDATE_TABS")

    f:SetScript("OnEvent", function(_, event)
        if VM.isUnguilded then return end
        VM:LogDebug("BankScanner event: " .. tostring(event))
        if isScanning or GetTime() < ignoreEventsUntil then
            if event == "GUILDBANKBAGSLOTS_CHANGED" or event == "GUILDBANKLOG_UPDATE" or event == "GUILDBANK_UPDATE_TABS" or event == "GUILDBANK_UPDATE_MONEY" then
                return
            end
        end

        if event == "GUILDBANKFRAME_OPENED" then
            if VM:IsOfficer() then
                VM.Fulfillment:OnGuildBankOpened()
            end
            self.scanState = "SCANNING"
            isScanning = true
            ignoreEventsUntil = GetTime() + 2.0
            suppressChatPrint = false
            self:RequestAllTabsAndLogs()
            self:TriggerDebouncedScan(true)
        elseif event == "GUILDBANKFRAME_CLOSED" then
            isScanning = false
            if self.scanState == "SCANNING" then
                self.scanState = "READY"
            end
            if VM.UI and VM.UI.UpdateScanStatusButton then
                VM.UI:UpdateScanStatusButton()
            end
        elseif event == "GUILDBANKBAGSLOTS_CHANGED" or event == "GUILDBANK_UPDATE_TABS" then
            if isScanning or GetTime() < ignoreEventsUntil then return end
            suppressChatPrint = true
            self:TriggerDebouncedScan(false)
        elseif event == "GUILDBANKLOG_UPDATE" or event == "GUILDBANK_UPDATE_MONEY" then
            if isScanning or GetTime() < ignoreEventsUntil then return end
            suppressChatPrint = true
            self:TriggerDebouncedScan(false)
        end
    end)
end

function Scanner:TriggerDebouncedScan(isFinal)
    self.scanState = "SCANNING"
    isScanning = true
    ignoreEventsUntil = GetTime() + 2.0
    if VM.UI and VM.UI.UpdateScanStatusButton then
        VM.UI:UpdateScanStatusButton()
    end

    if debounceTimer then
        debounceTimer:Cancel()
    end
    debounceTimer = C_Timer.NewTimer(DEBOUNCE_DELAY, function()
        debounceTimer = nil
        self:RunFullScanPass(isFinal)
    end)
end

function Scanner:RequestAllTabsAndLogs()
    isScanning = true
    ignoreEventsUntil = GetTime() + 2.0
    local numTabs = GB_API.GetNumTabs()
    VM:LogDebug(string.format("RequestAllTabsAndLogs: %d tabs", numTabs))
    for tab = 1, numTabs do
        if SetCurrentGuildBankTab then SetCurrentGuildBankTab(tab) end
        if QueryGuildBankTab then QueryGuildBankTab(tab) end
        if QueryGuildBankLog then QueryGuildBankLog(tab) end
    end
    if QueryGuildBankLog then
        QueryGuildBankLog((MAX_GUILDBANK_TABS or 8) + 1)
        QueryGuildBankLog(7)
    end
end

function Scanner:ForceScan()
    VM:LogDebug("ForceScan triggered")
    local now = time()
    if (now - lastScanTime) < SCAN_COOLDOWN then
        VM:Print("Please wait a moment before scanning again.")
        return
    end
    lastScanTime = now

    self.scanState = "SCANNING"
    isScanning = true
    ignoreEventsUntil = GetTime() + 2.0
    suppressChatPrint = false
    if VM.UI and VM.UI.UpdateScanStatusButton then
        VM.UI:UpdateScanStatusButton()
    end

    self:RequestAllTabsAndLogs()
    if debounceTimer then debounceTimer:Cancel() end
    debounceTimer = C_Timer.NewTimer(0.8, function()
        debounceTimer = nil
        self:RunFullScanPass(true)
    end)
end

function Scanner:RunFullScanPass(isFinal)
    isScanning = true
    ignoreEventsUntil = GetTime() + 2.0
    local itemCount = self:ScanBank()
    local logsAdded = self:ScanLogs()
    local moneyAdded = self:ScanMoneyLogs()
    
    self.scanState = "COMPLETE"
    isScanning = false

    if isFinal and not suppressChatPrint then
        VM:Print(string.format("Scan complete: %d items, %d item logs, %d gold logs stored.",
            itemCount or 0, logsAdded or 0, moneyAdded or 0))
    end
    suppressChatPrint = false

    if VM.UI and VM.UI.UpdateScanStatusButton then
        VM.UI:UpdateScanStatusButton()
    end
end

function Scanner:ScanBank()
    local numTabs = GB_API.GetNumTabs()
    if numTabs == 0 then return 0 end

    local maxTabs = math.max(numTabs, 6)
    local newTabs = {}
    local totalItemsScanned = 0
    local uniqueItemsCount = 0
    local oldTabs = VM.db.inventory and VM.db.inventory.tabs or {}

    for tab = 1, maxTabs do
        local isPurchased = (tab <= numTabs)
        local name, icon, isViewable = GB_API.GetTabInfo(tab)
        if not isPurchased then
            newTabs[tab] = {
                name = "Not purchased",
                icon = "Interface\\Icons\\INV_Misc_QuestionMark",
                isPurchased = false,
                items = {}
            }
        else
            if SetCurrentGuildBankTab then SetCurrentGuildBankTab(tab) end
            if QueryGuildBankTab then QueryGuildBankTab(tab) end

            if isViewable == false and oldTabs[tab] then
                newTabs[tab] = oldTabs[tab]
                newTabs[tab].isPurchased = true
            else
                newTabs[tab] = {
                    name = name or ("Tab " .. tab),
                    icon = icon or "Interface\\Icons\\INV_Misc_Bag_08",
                    isPurchased = true,
                    items = {}
                }

                for slot = 1, MAX_SLOTS_PER_TAB do
                    local texture, count = GB_API.GetItemInfo(tab, slot)
                    local link = GB_API.GetItemLink(tab, slot)

                    count = tonumber(count) or 1
                    if link and link ~= "" and count > 0 then
                        local itemID = tonumber(link:match("item:(%d+)"))
                        local itemName = link:match("%[(.-)%]") or link
                        itemName = itemName:gsub("^%[", ""):gsub("%]$", "")

                        if not itemID and GetItemInfo then
                            local _, foundLink, _, _, _, _, _, _, _, _, _, foundItemID = GetItemInfo(itemName)
                            if foundItemID then itemID = foundItemID
                            elseif foundLink then itemID = tonumber(foundLink:match("item:(%d+)")) end
                        end

                        itemID = itemID or 0
                        local key = (itemID ~= 0) and itemID or itemName

                        local scannedType, scannedEquip
                        local isInfoChecked = false
                        if GetItemInfo then
                            local numID = tonumber(itemID)
                            if numID and numID <= 0 then numID = nil end

                            local lookup
                            if link and type(link) == "string" and link:find("|Hitem:", 1, true) then
                                lookup = link
                            elseif numID then
                                lookup = numID
                            end

                            if lookup then
                                local r1, r2, r3, r4, r5, r6, r7, r8, r9, r10 = GetItemInfo(lookup)
                                if not r1 and numID and lookup ~= numID then
                                    r1, r2, r3, r4, r5, r6, r7, r8, r9, r10 = GetItemInfo(numID)
                                end
                                if r1 then
                                    isInfoChecked = true
                                    local rets = { r1, r2, r3, r4, r5, r6, r7, r8, r9, r10 }
                                    for idx = 1, 10 do
                                        local val = rets[idx]
                                        if type(val) == "string" then
                                            if not scannedType and (val == "Weapon" or val == "Armor" or val == "Consumable" or
                                                                    val == "Trade Goods" or val == "Reagent" or val == "Recipe") then
                                                scannedType = val
                                            end
                                            if not scannedEquip and val:find("^INVTYPE_") then
                                                scannedEquip = val
                                            end
                                        end
                                    end
                                end
                            end
                        end

                        texture = texture or "Interface\\Icons\\INV_Misc_QuestionMark"
                        local ahVal = VM:GetItemAHPrice(itemID, link) or 0
                        if not newTabs[tab].items[key] then
                            newTabs[tab].items[key] = {
                                itemID = itemID,
                                link = link,
                                itemLink = link,
                                name = itemName,
                                icon = texture,
                                ahPrice = ahVal,
                                count = 0,
                                itemType = scannedType,
                                equipSlot = scannedEquip,
                                infoChecked = isInfoChecked
                            }
                            uniqueItemsCount = uniqueItemsCount + 1
                        else
                            if ahVal > 0 then newTabs[tab].items[key].ahPrice = ahVal end
                            if scannedType then
                                newTabs[tab].items[key].itemType = scannedType
                            end
                            if scannedEquip then
                                newTabs[tab].items[key].equipSlot = scannedEquip
                            end
                            if isInfoChecked then
                                newTabs[tab].items[key].infoChecked = true
                            end
                        end
                        newTabs[tab].items[key].count = newTabs[tab].items[key].count + count
                        totalItemsScanned = totalItemsScanned + count
                    end
                end
            end
        end
    end

    local bankMoney = 0
    if GetGuildBankMoney then
        local m = GetGuildBankMoney()
        if type(m) == "number" and m >= 0 then
            bankMoney = m
        end
    end

    if totalItemsScanned == 0 and VM.db.inventory and VM.db.inventory.tabs and next(VM.db.inventory.tabs) then
        local hasExistingItems = false
        for _, tabData in pairs(VM.db.inventory.tabs) do
            if tabData.items and next(tabData.items) then
                hasExistingItems = true
                break
            end
        end
        if hasExistingItems then
            VM:LogDebug("ScanBank skipped overwriting with empty data (server data pending).")
            self.scanState = "STALE"
            if bankMoney > 0 then
                VM.db.inventory.gold = bankMoney
            end
            return 0
        end
    end

    local serverTime = (GetServerTime and GetServerTime()) or time()
    VM.db.inventory = {
        lastScan = serverTime,
        lastScanBy = UnitName("player") or VM:GetPlayerName(),
        scannedBy = VM:GetPlayerName(),
        lastSyncedFrom = nil,
        gold = bankMoney,
        numTabs = numTabs,
        tabs = newTabs
    }

    VM.Comms:BroadcastInventory()
    if VM.UI then VM.UI:RefreshAll() end
    return uniqueItemsCount
end

function Scanner:ScanLogs()
    local numTabs = GB_API.GetNumTabs()
    local addedCount = 0
    VM.db.processedBankLogs = VM.db.processedBankLogs or {}

    for tab = 1, numTabs do
        if QueryGuildBankLog then QueryGuildBankLog(tab) end
        local numTx = GB_API.GetNumTransactions(tab)
        local rule = VM:GetTabRule(tab)
        local isFFA = (rule.mode == "FREE")
        
        local snapshotCounts = {}
        local txDataList = {}
        for i = 1, numTx do
            local txType, name, itemLink, count, _, _, years, months, days, hours = GB_API.GetTransaction(tab, i)
            if name and name:find("%[") and not (itemLink and itemLink:find("%[")) then
                local temp = name
                name = itemLink
                itemLink = temp
            end
            local typeStr = tostring(txType or ""):lower()
            local isDeposit = (typeStr:find("deposit") or typeStr == "1")
            local isWithdraw = (isFFA and (typeStr:find("withdraw") or typeStr == "2" or typeStr:find("take")))

            if isDeposit or isWithdraw then
                local cleanLink = itemLink or "[Unknown Item]"
                local itemID = tonumber(cleanLink and cleanLink:match("item:(%d+)")) or 0
                local normName = (name and name ~= "") and VM:NormalizeName(name) or "UNATTRIBUTED"
                count = tonumber(count) or 1
                local computedTimestamp = time() - ((numTx - i) * 1800)
                local itemKey = (itemID > 0) and tostring(itemID) or cleanLink
                local txDir = isDeposit and "IN" or "OUT"
                local tupleKey = string.format("t%d:%s:%s:%s:%d", tab, txDir, normName, itemKey, count)
                
                snapshotCounts[tupleKey] = (snapshotCounts[tupleKey] or 0) + 1
                table.insert(txDataList, {
                    tab = tab,
                    txDir = txDir,
                    normName = normName,
                    itemID = itemID,
                    cleanLink = cleanLink,
                    count = count,
                    computedTimestamp = computedTimestamp,
                    logTs = LogTimeToTimestamp(years, months, days, hours),
                    tupleKey = tupleKey,
                    isFFA = isFFA
                })
            end
        end

        for _, data in ipairs(txDataList) do
            local existingCount = 0
            for _, existingTx in pairs(VM.db.ledger) do
                if data.txDir == "OUT" and IsOfficerHandout(existingTx) then
                    if HandoutMatchesLogLine(existingTx, data) then
                        existingCount = existingCount + 1
                    end
                elseif not existingTx.deleted and existingTx.type == data.txDir and (existingTx.tab or 1) == data.tab and existingTx.player == data.normName and existingTx.count == data.count and (existingTx.isFFA == data.isFFA) then
                    local exItemKey = (existingTx.itemID and existingTx.itemID > 0) and tostring(existingTx.itemID) or tostring(existingTx.itemLink or existingTx.itemName or "")
                    local dataItemKey = (data.itemID > 0) and tostring(data.itemID) or data.cleanLink
                    if exItemKey == dataItemKey then
                        if math.abs((existingTx.timestamp or 0) - data.computedTimestamp) <= 172800 then
                            existingCount = existingCount + 1
                        end
                    end
                end
            end

            local sig = string.format("v141_t%d:%s:%s:%s:%d:%d", data.tab, data.txDir, data.normName, (data.itemID > 0) and tostring(data.itemID) or data.cleanLink, data.count, math.floor(data.computedTimestamp / 172800))
            if not VM.db.processedBankLogs[sig] then
                local totalAllowed = snapshotCounts[data.tupleKey] or 1
                if existingCount < totalAllowed then
                    VM.db.processedBankLogs[sig] = true
                    if data.txDir == "IN" then
                        local activeRet = VM.db.activeReturn
                        if activeRet and (data.itemID == activeRet.itemID or (data.itemID == 0 and data.cleanLink == activeRet.itemLink)) then
                            VM.Ledger:RecordReturnDeposit(data.normName, data.itemID, data.cleanLink, data.count, activeRet.fulfillmentId)
                        else
                            local tx = VM.Ledger:RecordDeposit(data.normName, data.itemID, data.cleanLink, data.count, "BANK_LOG")
                            if tx then
                                tx.isFFA = data.isFFA
                                tx.tab = data.tab
                            end
                        end
                    else
                        local ahPrice = VM:GetItemAHPrice(data.itemID, data.cleanLink) or 0
                        local itemName = data.cleanLink:gsub("^%[", ""):gsub("%]$", "")
                        local tx = {
                            id = string.format("OUT_FFA_%d_%d", time(), math.random(1000, 9999)),
                            type = "OUT",
                            player = data.normName,
                            itemID = data.itemID,
                            itemLink = data.cleanLink,
                            itemName = itemName,
                            count = data.count,
                            unitPriceAtTime = ahPrice,
                            chargedUnitPrice = 0,
                            timestamp = data.computedTimestamp,
                            updatedAt = time(),
                            officer = VM:GetPlayerName(),
                            source = "FFA_SCAN",
                            isFFA = true,
                            tab = data.tab,
                            isManual = false,
                            deleted = false
                        }
                        VM.db.ledger[tx.id] = tx
                        VM.Comms:BroadcastTransaction(tx)
                    end
                    addedCount = addedCount + 1
                    existingCount = existingCount + 1
                end
            end
        end
    end

    if addedCount > 0 then
        VM.Comms:BroadcastLedgerSync()
        if VM.UI then VM.UI:RefreshAll() end
    end
    return addedCount
end

function Scanner:ScanMoneyLogs()
    if GetGuildBankMoney and GetGuildBankMoney() < 0 then
        return 0
    end

    if QueryGuildBankLog then 
        local moneyTabIndex = (MAX_GUILDBANK_TABS or 8) + 1
        QueryGuildBankLog(moneyTabIndex)
        QueryGuildBankLog(7)
    end
    local numMoneyTx = GB_API.GetNumMoneyTransactions()
    local addedCount = 0
    local now = time()

    -- 1. Read the visible log and group identical lines (same direction, person and amount).
    local groups, groupOrder = {}, {}
    for i = 1, numMoneyTx do
        local txType, name, amount, years, months, days, hours = GB_API.GetMoneyTransaction(i)
        local typeStr = tostring(txType or ""):lower()

        -- Filter out repairs and tab purchases explicitly (operational expenses)
        if not (typeStr:find("repair") or typeStr:find("buytab")) then
            local copper = tonumber(amount) or 0
            local isDeposit = (typeStr:find("deposit") or typeStr == "1")
            local isWithdraw = (typeStr:find("withdraw") or typeStr == "2")
            if copper > 0 and (isDeposit or isWithdraw) then
                local normName = (name and name ~= "") and VM:NormalizeName(name) or "UNATTRIBUTED"
                local dir = isDeposit and "IN" or "OUT"
                local logTs = LogTimeToTimestamp(years, months, days, hours)
                if not logTs or (now - logTs) <= MAX_GOLD_LOG_AGE then
                    local key = string.format("%s:%s:%d", dir, normName, copper)
                    local g = groups[key]
                    if not g then
                        g = { dir = dir, normName = normName, copper = copper, entries = {}, hasTime = true, slack = 0 }
                        groups[key] = g
                        table.insert(groupOrder, key)
                    end
                    if logTs then
                        local s = LogTimeSlack(years, months)
                        if s > g.slack then g.slack = s end
                    else
                        g.hasTime = false
                    end
                    table.insert(g.entries, { index = i, ts = logTs })
                end
            end
        end
    end

    -- 2. For each group, count the log-imported ledger entries that already account for these
    --    lines, and import only the remainder (the newest lines). Repeat deposits of the same
    --    amount by the same person are separate lines and are therefore all recorded.
    for _, key in ipairs(groupOrder) do
        local g = groups[key]
        if g.hasTime then
            table.sort(g.entries, function(a, b)
                if a.ts ~= b.ts then return a.ts < b.ts end
                return a.index < b.index
            end)
        else
            table.sort(g.entries, function(a, b) return a.index < b.index end)
        end

        -- Ledger entries recorded from a line are never earlier than (line time - slack).
        -- Without time data from the client, fall back to counting all matching entries.
        local lowerBound = g.hasTime and (g.entries[1].ts - g.slack) or nil

        local existing = 0
        for _, tx in pairs(VM.db.ledger) do
            -- Deleted entries still count so a removed entry is never re-imported.
            if tx.source == "BANK_MONEY_LOG" and tx.itemLink == "GOLD" and tx.type == g.dir
                and ((tx.unitPriceAtTime or 0) * (tx.count or 1)) == g.copper
                and GoldLogActor(tx) == g.normName
                and (not lowerBound or (tx.timestamp or 0) >= lowerBound) then
                existing = existing + 1
            end
        end

        for n = existing + 1, #g.entries do
            local entry = g.entries[n]
            local ts = entry.ts or now
            local copper = g.copper
            local normName = g.normName
            if g.dir == "IN" then
                -- Trade-to-Bank Auto-Attribution (only for deposits that just happened)
                local attributedTo = normName
                local rawSender = normName
                if (now - ts) <= 3600 and VM.pendingTradePayments and #VM.pendingTradePayments > 0 then
                    local cutoff = now - 600
                    for idx = #VM.pendingTradePayments, 1, -1 do
                        local p = VM.pendingTradePayments[idx]
                        if p.timestamp < cutoff then
                            table.remove(VM.pendingTradePayments, idx)
                        elseif p.amount == copper then
                            attributedTo = p.payer
                            rawSender = normName
                            table.remove(VM.pendingTradePayments, idx)
                            VM:Print(string.format("Auto-attributed %s gold deposit to |cffffff00%s|r (from recent trade).",
                                VM:FormatMoney(copper), attributedTo))
                            break
                        end
                    end
                end

                VM.Ledger:RecordGoldDeposit(attributedTo, copper, "BANK_MONEY_LOG", rawSender, nil, ts)

                if attributedTo == normName and normName == VM:GetPlayerName() and VM:IsOfficer() then
                    VM:Print(string.format("Gold deposit of %s recorded. Use 'Reassign' in the Ledger if this was paid by another member.",
                        VM:FormatMoney(copper)))
                end
            else
                VM.Ledger:RecordGoldWithdrawal(normName, copper, "BANK_MONEY_LOG", ts)
            end
            addedCount = addedCount + 1
        end
    end

    if addedCount > 0 then
        VM.Comms:BroadcastLedgerSync()
        if VM.UI then VM.UI:RefreshAll() end
    end
    return addedCount
end
