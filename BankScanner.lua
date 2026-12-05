local _, VM = ...
VM.BankScanner = {}
local Scanner = VM.BankScanner

local MAX_SLOTS_PER_TAB = 98
local lastScanTime = 0
local SCAN_COOLDOWN = 2.0
local isScanning = false
local isTabSwitching = false
local ignoreSlotEventsUntil = 0
local ignoreLogEventsUntil = 0
local lastMoneyLogQueryAt = 0
local lastItemLogQueryAt = 0
local suppressChatPrint = false
local pendingRetries = 0

local lastObservedNumTabs = 0
local lastObservedNextTabCost = 0
local lastObservedBankMoney = 0
local lastBankMoneyDrop = { amount = 0, at = 0 }

Scanner.isBankOpen = false
Scanner.bankOpenReason = nil
Scanner.lastBankActivityAt = nil
Scanner.scanState = "READY" -- "READY" | "SCANNING" | "COMPLETE" | "STALE"

-- Bank session detection (WoW Forever 1.15.x fires neither GUILDBANKFRAME_OPENED nor
-- PLAYER_INTERACTION_MANAGER_FRAME_SHOW for the Guild Bank, and bag addons hide GuildBankFrame).
-- A session is opened by any Guild Bank server event and closed only by real close signals
-- (CloseGuildBankFrame hook, frame hide, close events, loading screens) or a long idle timeout.
-- No active probing: this server does not reliably answer repeated tab/log queries, and a missed
-- answer must never block withdrawals or money log updates. Actions (Withdraw/Return/Scan) are
-- always attempted directly and verified afterwards.
local IDLE_CLOSE_SEC = 600     -- treat the session as ended after 10 minutes without any bank traffic
local LOGIN_GUARD_SEC = 4      -- ignore bank traffic right after a loading screen
local AUTO_OPEN_SUPPRESS_SEC = 300
local lastBankClosedAt = 0
local lastCloseReason = nil
local loginGuardUntil = 0
local pendingRescan = false
local pendingRescanChain = 0   -- caps back-to-back follow-up scans so echo events can never loop
local moneyFollowupLeft = 0
local closeHooksInstalled = false

local AUTO_LOG_SOURCES = {
    BANK_LOG = true,
    FFA_SCAN = true,
    BANK_MONEY_LOG = true,
    REQUEST = true,
    GOLD_REQUEST = true,
    TRANSFER = true,
}

local PAYMENT_SOURCES = {
    PAYMENT = true,
    MANUAL_ASSIGN_PAYMENT = true,
    DEBT_WRITEOFF = true,
    REFUND = true,
}

function Scanner:IsBankOpen()
    if self.isBankOpen then return true end
    return (GuildBankFrame and GuildBankFrame:IsVisible()) and true or false
end

local function GetMoneyLogTab()
    return (MAX_GUILDBANK_TABS or 8) + 1
end

-- Debounce frame using OnUpdate (without C_Timer)
local scanDebounceFrame = CreateFrame("Frame")
local scanDebounceTimeLeft = 0
local scanDebounceIsFinal = false
scanDebounceFrame:Hide()
scanDebounceFrame:SetScript("OnUpdate", function(self, elapsed)
    scanDebounceTimeLeft = scanDebounceTimeLeft - elapsed
    if scanDebounceTimeLeft <= 0 then
        self:Hide()
        if Scanner.RunFullScanPass then
            Scanner:RunFullScanPass(scanDebounceIsFinal)
        end
    end
end)

-- Delayed re-scan frame using OnUpdate (without C_Timer)
local rescanFrame = CreateFrame("Frame")
local rescanTimeLeft = 0
rescanFrame:Hide()
rescanFrame:SetScript("OnUpdate", function(self, elapsed)
    rescanTimeLeft = rescanTimeLeft - elapsed
    if rescanTimeLeft <= 0 then
        self:Hide()
        if Scanner.RunFullScanPass then
            Scanner:RunFullScanPass(true)
        end
    end
end)

-- Scan watchdog timeout frame to guarantee Scan Complete transition
local scanTimeoutFrame = CreateFrame("Frame")
local scanTimeoutLeft = 0
scanTimeoutFrame:Hide()
scanTimeoutFrame:SetScript("OnUpdate", function(self, elapsed)
    scanTimeoutLeft = scanTimeoutLeft - elapsed
    if scanTimeoutLeft <= 0 then
        self:Hide()
        if Scanner.scanState == "SCANNING" or isScanning then
            VM:LogDebug("BankScanner: Scan watchdog timeout reached; completing scan.")
            isScanning = false
            isTabSwitching = false
            scanDebounceFrame:Hide()
            rescanFrame:Hide()
            Scanner.scanState = "COMPLETE"
            if VM.UI and VM.UI.UpdateScanStatusButton then
                VM.UI:UpdateScanStatusButton()
            end
        end
    end
end)

local function IsSameActor(a, b)
    local na = VM:NormalizeName(a)
    local nb = VM:NormalizeName(b)
    if na == "" or nb == "" then return false end
    local la, lb = na:lower(), nb:lower()
    if la == lb then return true end
    if not la:find("%s") and lb:sub(1, #la + 1) == (la .. " ") then return true end
    if not lb:find("%s") and la:sub(1, #lb + 1) == (lb .. " ") then return true end
    return false
end

local function BuildFulfillmentRawSenderMap()
    local byReq = {}
    for _, tx in pairs(VM.db and VM.db.ledger or {}) do
        if tx and not tx.deleted and tx.fulfillmentId and tx.fulfillmentId ~= "" then
            byReq[tx.fulfillmentId] = byReq[tx.fulfillmentId] or {}
            local actor = tx.rawSender or tx.player
            if actor and actor ~= "" then
                table.insert(byReq[tx.fulfillmentId], actor)
            end
        end
    end
    return byReq
end

local function HasLedgerActorForReq(byReq, reqID, actor)
    local list = byReq and reqID and byReq[reqID]
    if not list then return false end
    for _, a in ipairs(list) do
        if IsSameActor(a, actor) then
            return true
        end
    end
    return false
end

-- Collects officer withdrawals already accounted for by PREPARED or FULFILLED requests
-- (including officer self-alt BANK fulfillments where ledger rawSender is the alt, not the officer).
local function BuildAccountedOfficerItemPool(now)
    local pool = {}
    local WINDOW = 259200
    local byReq = BuildFulfillmentRawSenderMap()

    for _, req in pairs(VM.db and VM.db.requests or {}) do
        if req and not req.isGoldRequest then
            local actor = nil
            if req.status == "PREPARED" and req.preparedBy and req.preparedBy ~= "" then
                actor = req.preparedBy
            elseif req.status == "FULFILLED" then
                local refTs = req.completedAt or req.updatedAt or 0
                if refTs == 0 or math.abs(now - refTs) <= WINDOW then
                    local off = (req.completedMethod == "BANK")
                        and req.fulfilledBy
                        or ((req.preparedBy and req.preparedBy ~= "") and req.preparedBy or req.fulfilledBy)
                    if off and off ~= "" and not IsSameActor(off, req.requester) and not HasLedgerActorForReq(byReq, req.id, off) then
                        actor = off
                    end
                end
            end
            if actor then
                local itemKey = VM:NormalizeItemKey(req.itemID, req.itemLink, req.itemName)
                table.insert(pool, {
                    actor = actor,
                    itemKey = itemKey,
                    remaining = tonumber(req.count) or 1,
                })
            end
        end
    end
    return pool
end

local function ConsumeAccountedOfficerItem(pool, actor, itemKey, count)
    local qty = tonumber(count) or 1
    for _, entry in ipairs(pool) do
        if entry.remaining >= qty and entry.itemKey == itemKey and IsSameActor(entry.actor, actor) then
            entry.remaining = entry.remaining - qty
            return true
        end
    end
    return false
end

local function BuildAccountedOfficerGoldPool(now)
    local pool = {}
    local WINDOW = 259200
    local byReq = BuildFulfillmentRawSenderMap()

    for _, req in pairs(VM.db and VM.db.requests or {}) do
        if req and req.isGoldRequest then
            local actor = nil
            if req.status == "PREPARED" and req.preparedBy and req.preparedBy ~= "" then
                actor = req.preparedBy
            elseif req.status == "FULFILLED" then
                local refTs = req.completedAt or req.updatedAt or 0
                if refTs == 0 or math.abs(now - refTs) <= WINDOW then
                    local off = (req.completedMethod == "BANK")
                        and req.fulfilledBy
                        or ((req.preparedBy and req.preparedBy ~= "") and req.preparedBy or req.fulfilledBy)
                    if off and off ~= "" and not IsSameActor(off, req.requester) and not HasLedgerActorForReq(byReq, req.id, off) then
                        actor = off
                    end
                end
            end
            if actor then
                local amt = tonumber(req.goldAmount or req.quotedTotalPrice or req.quotedUnitPrice) or 0
                if amt > 0 then
                    table.insert(pool, {
                        actor = actor,
                        amount = amt,
                        used = false,
                    })
                end
            end
        end
    end
    return pool
end

-- Ledger entries that can account for visible log lines, per match key (GOLD:... or ITEM:...).
-- timedByKey: timestamps of entries imported from the log (stamped with the line's own time), matched
-- one-to-one within an hour. otherCountByKey: other entries (requests, manual entries, ...) whose
-- timestamp is not the line's time, counted within the older 72h window.
local function CollectLedgerCoverage(goldScan, minLogTs, maxLogTs, now)
    local timedByKey, otherCountByKey = {}, {}
    local WINDOW_72H = 259200
    for _, exTx in pairs(VM.db and VM.db.ledger or {}) do
        -- Tombstones of bank-log sourced entries still "consume" their log line, so an officer-deleted
        -- entry is never re-imported
        local countable = exTx and exTx.timestamp and exTx.type ~= "SUMMARY"
            and (not exTx.deleted or (AUTO_LOG_SOURCES[exTx.source or ""] and not exTx.dupOf))
        if countable and goldScan then
            countable = exTx.source ~= "TAB_PURCHASE" and not PAYMENT_SOURCES[exTx.source or ""]
        end
        if countable then
            local key = VM:GetTxMatchKey(exTx)
            if (key:sub(1, 5) == "GOLD:") == goldScan then
                local ts = exTx.timestamp
                if VM.LOG_TIMED_SOURCES[exTx.source or ""] then
                    if not minLogTs or (ts >= minLogTs - VM.LOG_LINE_TOLERANCE_OLD and ts <= maxLogTs + VM.LOG_LINE_TOLERANCE_OLD) then
                        local list = timedByKey[key]
                        if not list then list = {}; timedByKey[key] = list end
                        list[#list + 1] = ts
                    end
                else
                    local inWindow = math.abs(now - ts) <= WINDOW_72H
                    if not inWindow and minLogTs and maxLogTs and ts >= minLogTs - WINDOW_72H and ts <= maxLogTs + WINDOW_72H then
                        inWindow = true
                    end
                    if inWindow then
                        otherCountByKey[key] = (otherCountByKey[key] or 0) + 1
                    end
                end
            end
        end
    end
    return timedByKey, otherCountByKey
end

-- Sets line.covered on every visible log line that is already in the Ledger.
-- A line matches one log-imported entry of the same key stamped within an hour of it (each entry
-- matches one line, earliest first). Lines further apart are different lines, so identical
-- transactions at different times are all recorded. Remaining lines are then covered, oldest
-- first, by the count of other entries of that key (requests, manual entries).
local function MarkCoveredLogLines(lines, timedByKey, otherCountByKey, now)
    local byKey = {}
    for _, line in ipairs(lines) do
        local list = byKey[line.matchKey]
        if not list then list = {}; byKey[line.matchKey] = list end
        list[#list + 1] = line
    end
    for key, list in pairs(byKey) do
        table.sort(list, function(a, b)
            if a.computedTimestamp ~= b.computedTimestamp then return a.computedTimestamp < b.computedTimestamp end
            return a.seq < b.seq
        end)
        local timed = timedByKey[key] or {}
        table.sort(timed)
        local used = {}
        for _, line in ipairs(list) do
            local tol = VM:LogLineTolerance(line.computedTimestamp, now)
            for j = 1, #timed do
                if not used[j] and math.abs(timed[j] - line.computedTimestamp) <= tol then
                    used[j] = true
                    line.covered = true
                    break
                end
            end
        end
        local other = otherCountByKey[key] or 0
        for _, line in ipairs(list) do
            if other <= 0 then break end
            if not line.covered then
                line.covered = true
                other = other - 1
            end
        end
    end
end

local function ConsumeAccountedOfficerGold(pool, actor, copper)
    for _, entry in ipairs(pool) do
        if not entry.used and entry.amount == copper and IsSameActor(entry.actor, actor) then
            entry.used = true
            return true
        end
    end
    return false
end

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

local function QueryMoneyLogThrottled()
    if not QueryGuildBankLog then return end
    local nowGT = GetTime and GetTime() or 0
    if (nowGT - lastMoneyLogQueryAt) < 0.5 then return end
    lastMoneyLogQueryAt = nowGT
    QueryGuildBankLog(GetMoneyLogTab())
end

local function QueryCurrentTabLogThrottled()
    if not QueryGuildBankLog then return end
    local nowGT = GetTime and GetTime() or 0
    if (nowGT - lastItemLogQueryAt) < 0.5 then return end
    lastItemLogQueryAt = nowGT
    local curTab = (GetCurrentGuildBankTab and GetCurrentGuildBankTab()) or 1
    if curTab and curTab >= 1 then
        QueryGuildBankLog(curTab)
    end
end

function Scanner:GetScanStatus()
    local isBankOpen = self:IsBankOpen()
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

-- Heartbeat: idle timeout, visible-frame keepalive and money-log follow-ups (no server probing)
local heartbeatFrame = CreateFrame("Frame")
heartbeatFrame:Hide()
local heartbeatAccum = 0
heartbeatFrame:SetScript("OnUpdate", function(selfFrame, elapsed)
    if moneyFollowupLeft > 0 then
        moneyFollowupLeft = moneyFollowupLeft - elapsed
        if moneyFollowupLeft <= 0 then
            moneyFollowupLeft = 0
            if QueryGuildBankLog then
                lastMoneyLogQueryAt = GetTime()
                QueryGuildBankLog(GetMoneyLogTab())
            end
            Scanner:TriggerDebouncedScan(false, 0.9)
        end
    end

    heartbeatAccum = heartbeatAccum + elapsed
    if heartbeatAccum < 1 then return end
    heartbeatAccum = 0

    if not Scanner.isBankOpen then
        if moneyFollowupLeft <= 0 then selfFrame:Hide() end
        return
    end
    local now = GetTime()
    if GuildBankFrame and GuildBankFrame:IsVisible() then
        Scanner.lastBankActivityAt = now
    end
    if (now - (Scanner.lastBankActivityAt or now)) > IDLE_CLOSE_SEC then
        Scanner:SetBankOpen(false, "idle")
    end
end)

-- Kept for compatibility: actions no longer wait for a probe, they are attempted and verified.
function Scanner:EnsureBankOpen(callback)
    if callback then callback(true) end
end

-- Called for every Guild Bank server event. Any of them proves the bank is reachable.
-- quiet = open the session without auto-opening the window (money/tab updates).
function Scanner:MarkBankActivity(reason, quiet)
    if VM.isUnguilded or not IsInGuild() then return end
    local now = GetTime()
    if not self.isBankOpen then
        if now < loginGuardUntil then return end
        -- Money/tab updates can arrive without standing at the bank (e.g. after login): they never
        -- start a session, they only keep an open one alive
        if quiet then return end
    end
    self.lastBankActivityAt = now
    if not self.isBankOpen then
        -- Slot/log updates can also arrive away from the bank (e.g. when another member uses it): they
        -- start a session for scanning, but only the bank window itself (or an open event) pops VM up
        local fromWindow = (reason == "frame-show" or reason == "GUILDBANKFRAME_OPENED" or reason == "PLAYER_INTERACTION_MANAGER_FRAME_SHOW")
        self:SetBankOpen(true, reason, not fromWindow)
    elseif (reason == "frame-show" or reason == "GUILDBANKFRAME_OPENED" or reason == "PLAYER_INTERACTION_MANAGER_FRAME_SHOW")
        and self.autoOpenSessionId ~= self.sessionId then
        self.windowSeen = true
        -- The bank window really appeared in a session that had not auto-opened yet
        self:ScheduleAutoOpen()
    end
end

-- Auto-open Vault Manager for the current bank session (once per session, several attempts because
-- bank/bag addons may hide or re-show frames during the first seconds)
function Scanner:ScheduleAutoOpen()
    if not (VM.Fulfillment and VM.Fulfillment.OnGuildBankOpened) then return end
    self.autoOpenSessionId = self.sessionId
    local sid = self.sessionId
    local openedAt = GetTime()
    local function TryAutoOpen(attempt)
        if Scanner.sessionId ~= sid then return end
        VM.Fulfillment:OnGuildBankOpened(attempt, openedAt)
    end
    if C_Timer and C_Timer.After then
        C_Timer.After(0.25, function() TryAutoOpen(1) end)
        C_Timer.After(1.5, function() TryAutoOpen(2) end)
        C_Timer.After(3.0, function() TryAutoOpen(3) end)
    else
        TryAutoOpen(1)
    end
end

function Scanner:SetBankOpen(open, reason, noAutoOpen)
    if open then
        if self.isBankOpen then return end
        self.isBankOpen = true
        self.bankOpenReason = reason
        -- Only a session in which the bank window was really open may replace the vault contents
        self.windowSeen = not noAutoOpen
        self.lastBankActivityAt = GetTime()
        VM:LogDebug("BankScanner: bank session OPEN (" .. tostring(reason) .. ")")
        lastObservedNumTabs = (GetNumGuildBankTabs and GetNumGuildBankTabs()) or 0
        lastObservedNextTabCost = (GetGuildBankTabCost and GetGuildBankTabCost()) or 0
        lastObservedBankMoney = (GetGuildBankMoney and GetGuildBankMoney()) or 0
        lastBankMoneyDrop = { amount = 0, at = 0 }
        heartbeatFrame:Show()

        -- No window pop-up right after an idle timeout at the same bank
        local suppressAuto = (lastCloseReason == "idle") and ((GetTime() - lastBankClosedAt) < AUTO_OPEN_SUPPRESS_SEC)
        self.sessionOpenedAt = GetTime()
        self.sessionId = (self.sessionId or 0) + 1
        if suppressAuto then
            VM:LogDebug("AutoOpen: suppressed (recent idle close)")
        elseif noAutoOpen then
            VM:LogDebug("AutoOpen: waiting for the Guild Bank window (session from " .. tostring(reason) .. ")")
        else
            self:ScheduleAutoOpen()
        end

        suppressChatPrint = false
        pendingRescanChain = 0
        self:RequestAllTabsAndLogs()
        self:TriggerDebouncedScan(true, 0.75)
    else
        if not self.isBankOpen then return end
        self.isBankOpen = false
        self.bankOpenReason = nil
        lastBankClosedAt = GetTime()
        lastCloseReason = reason
        VM:LogDebug("BankScanner: bank session CLOSED (" .. tostring(reason) .. ")")
        isScanning = false
        isTabSwitching = false
        pendingRetries = 0
        pendingRescan = false
        moneyFollowupLeft = 0
        lastBankMoneyDrop = { amount = 0, at = 0 }
        scanDebounceFrame:Hide()
        rescanFrame:Hide()
        scanTimeoutFrame:Hide()
        if self.scanState == "SCANNING" then
            self.scanState = "READY"
        end
        if VM.Fulfillment and VM.Fulfillment.OnGuildBankClosed then
            VM.Fulfillment:OnGuildBankClosed()
        end
        if VM.UI and VM.UI.UpdateScanStatusButton then
            VM.UI:UpdateScanStatusButton()
        end
    end
end

local function HookGuildBankFrame()
    if GuildBankFrame and not GuildBankFrame.__vmHooked and GuildBankFrame.HookScript then
        GuildBankFrame.__vmHooked = true
        GuildBankFrame:HookScript("OnShow", function() Scanner:MarkBankActivity("frame-show", false) end)
        GuildBankFrame:HookScript("OnHide", function()
            -- Bag/bank addons (Bagnon, ElvUI, ...) hide the default frame right after it opens and show
            -- their own: that is not the bank closing. Only a later hide counts as a close.
            if Scanner.isBankOpen and (GetTime() - (Scanner.sessionOpenedAt or 0)) < 3 then
                VM:LogDebug("BankScanner: GuildBankFrame hidden right after opening (bag addon) - session kept")
                return
            end
            Scanner:SetBankOpen(false, "frame-hide")
        end)
    end
end

function Scanner:InstallCloseHooks()
    if closeHooksInstalled then return end
    closeHooksInstalled = true
    if hooksecurefunc and type(CloseGuildBankFrame) == "function" then
        hooksecurefunc("CloseGuildBankFrame", function()
            Scanner:SetBankOpen(false, "CloseGuildBankFrame")
        end)
    end
    HookGuildBankFrame()
end

local function SafeRegister(frame, event)
    local ok = pcall(frame.RegisterEvent, frame, event)
    if not ok then
        VM:LogDebug("BankScanner: event not available on this client: " .. tostring(event))
    end
    return ok
end

local function IsGuildBankerInteraction(arg)
    local guildBanker = (Enum and Enum.PlayerInteractionType and Enum.PlayerInteractionType.GuildBanker) or 10
    return arg == guildBanker
end

function Scanner:Init()
    local f = CreateFrame("Frame")
    SafeRegister(f, "GUILDBANKFRAME_OPENED")
    SafeRegister(f, "GUILDBANKFRAME_CLOSED")
    SafeRegister(f, "PLAYER_INTERACTION_MANAGER_FRAME_SHOW")
    SafeRegister(f, "PLAYER_INTERACTION_MANAGER_FRAME_HIDE")
    SafeRegister(f, "GUILDBANKBAGSLOTS_CHANGED")
    SafeRegister(f, "GUILDBANKLOG_UPDATE")
    SafeRegister(f, "GUILDBANK_UPDATE_MONEY")
    SafeRegister(f, "GUILDBANK_UPDATE_WITHDRAWMONEY")
    SafeRegister(f, "GUILDBANK_UPDATE_TABS")
    SafeRegister(f, "PLAYER_ENTERING_WORLD")
    SafeRegister(f, "ADDON_LOADED")

    self:InstallCloseHooks()
    loginGuardUntil = GetTime() + LOGIN_GUARD_SEC

    f:SetScript("OnEvent", function(_, event, arg1)
        if event == "ADDON_LOADED" then
            if arg1 == "Blizzard_GuildBankUI" then HookGuildBankFrame() end
            return
        end
        if event == "PLAYER_ENTERING_WORLD" then
            loginGuardUntil = GetTime() + LOGIN_GUARD_SEC
            if self.isBankOpen then self:SetBankOpen(false, "loading-screen") end
            return
        end
        if VM.isUnguilded then return end
        VM:LogDebug("BankScanner event: " .. tostring(event) .. (arg1 ~= nil and (" " .. tostring(arg1)) or ""))


        if event == "GUILDBANKFRAME_CLOSED" then
            self:SetBankOpen(false, event)
            return
        end
        if event == "PLAYER_INTERACTION_MANAGER_FRAME_HIDE" then
            if IsGuildBankerInteraction(arg1) then self:SetBankOpen(false, event) end
            return
        end
        if event == "GUILDBANKFRAME_OPENED" then
            self:MarkBankActivity(event, false)
            return
        end
        if event == "PLAYER_INTERACTION_MANAGER_FRAME_SHOW" then
            if IsGuildBankerInteraction(arg1) then self:MarkBankActivity(event, false) end
            return
        end

        -- Every Guild Bank event opens/renews the session. Slot/log answers come from opening the
        -- bank (window may auto-open); money/tab updates open it quietly.
        local quiet = not (event == "GUILDBANKBAGSLOTS_CHANGED" or event == "GUILDBANKLOG_UPDATE")
        local wasOpen = self.isBankOpen
        self:MarkBankActivity(event, quiet)
        if not self.isBankOpen then return end
        if not wasOpen then
            -- SetBankOpen already requested all tabs/logs and scheduled the initial scan
            return
        end

        if event == "GUILDBANK_UPDATE_MONEY" or event == "GUILDBANK_UPDATE_WITHDRAWMONEY" then
            if event == "GUILDBANK_UPDATE_MONEY" and GetGuildBankMoney then
                local curMoney = GetGuildBankMoney() or 0
                if lastObservedBankMoney > 0 and curMoney >= 0 and curMoney < lastObservedBankMoney then
                    lastBankMoneyDrop = { amount = lastObservedBankMoney - curMoney, at = GetTime() }
                end
                if curMoney >= 0 then
                    lastObservedBankMoney = curMoney
                end
            end
            if VM.Fulfillment and VM.Fulfillment.isWithdrawing then
                pendingRescan = true
                return
            end
            -- Fetch the money log now and once more shortly after: the server often answers the
            -- first query with the pre-transaction log.
            QueryMoneyLogThrottled()
            suppressChatPrint = true
            pendingRescanChain = 0
            self:TriggerDebouncedScan(false, 0.65)
            moneyFollowupLeft = 2.0
            heartbeatFrame:Show()
            return
        end

        -- Detect newly purchased Guild Bank Tab live ONLY if Guild Bank gold actually dropped by the tab cost
        if event == "GUILDBANK_UPDATE_TABS" and GetNumGuildBankTabs then
            local curTabs = GetNumGuildBankTabs() or 0
            if lastObservedNumTabs > 0 and curTabs > lastObservedNumTabs then
                local cost = tonumber(lastObservedNextTabCost) or 0
                local curMoney = (GetGuildBankMoney and GetGuildBankMoney()) or lastObservedBankMoney
                local bankPaidDirect = (cost > 0) and (
                    (lastObservedBankMoney - curMoney == cost)
                    or (lastBankMoneyDrop.amount == cost and (GetTime() - (lastBankMoneyDrop.at or 0)) <= 1.5)
                )
                if bankPaidDirect and VM.Ledger and VM.Ledger.RecordTabPurchase then
                    local serverNow = (GetServerTime and GetServerTime()) or time()
                    VM.Ledger:RecordTabPurchase(cost, VM:GetPlayerName(), serverNow, curTabs)
                    lastBankMoneyDrop = { amount = 0, at = 0 }
                    VM:Print(string.format("Recorded Guild Bank Tab %d purchase (%s) under GUILD (Tabs).", curTabs, VM:FormatMoney(cost)))
                end
                if curMoney >= 0 then
                    lastObservedBankMoney = curMoney
                end
            end
            if curTabs > 0 then
                lastObservedNumTabs = curTabs
                lastObservedNextTabCost = (GetGuildBankTabCost and GetGuildBankTabCost()) or 0
            end
        end

        if VM.Fulfillment and VM.Fulfillment.isWithdrawing then
            pendingRescan = true
            return
        end

        if event == "GUILDBANKBAGSLOTS_CHANGED" then
            if isTabSwitching then return end
            if GetTime() < ignoreSlotEventsUntil or isScanning then
                pendingRescan = true
                return
            end
            QueryCurrentTabLogThrottled()
            suppressChatPrint = true
            pendingRescanChain = 0
            self:TriggerDebouncedScan(false, 0.65)
        elseif event == "GUILDBANK_UPDATE_TABS" then
            if isTabSwitching or isScanning then
                pendingRescan = true
                return
            end
            suppressChatPrint = true
            self:TriggerDebouncedScan(false, 0.65)
        elseif event == "GUILDBANKLOG_UPDATE" then
            -- Never drop a log answer: if it lands during/just after a scan, rescan afterwards
            if isScanning or GetTime() < ignoreLogEventsUntil then
                pendingRescan = true
                return
            end
            suppressChatPrint = true
            self:TriggerDebouncedScan(false, 0.55)
        end
    end)
end

function Scanner:TriggerDebouncedScan(isFinal, delaySec)
    if VM.Fulfillment and VM.Fulfillment.isWithdrawing then return end
    self.scanState = "SCANNING"
    if isFinal then
        scanDebounceIsFinal = true
    end
    scanDebounceTimeLeft = delaySec or 0.75
    scanDebounceFrame:Show()
    scanTimeoutLeft = 4.0
    scanTimeoutFrame:Show()
    if VM.UI and VM.UI.UpdateScanStatusButton then
        VM.UI:UpdateScanStatusButton()
    end
end

-- Called by Fulfillment immediately after a Prepare withdrawal finishes so stock and logs refresh cleanly
function Scanner:SchedulePostWithdrawScan()
    if VM.Fulfillment and VM.Fulfillment.isWithdrawing then return end
    ignoreSlotEventsUntil = 0
    ignoreLogEventsUntil = 0
    isScanning = false
    pendingRescan = false
    suppressChatPrint = true
    self:RequestAllTabsAndLogs()
    self:TriggerDebouncedScan(false, 0.65)
    moneyFollowupLeft = 2.0
    heartbeatFrame:Show()
end

function Scanner:RequestAllTabsAndLogs()
    if VM.Fulfillment and VM.Fulfillment.isWithdrawing then return end
    local numTabs = GB_API.GetNumTabs()
    local origTab = (GetCurrentGuildBankTab and GetCurrentGuildBankTab()) or 1
    isTabSwitching = true
    ignoreSlotEventsUntil = GetTime() + 0.8
    ignoreLogEventsUntil = GetTime() + 0.8
    VM:LogDebug(string.format("RequestAllTabsAndLogs: %d tabs", numTabs))
    for tab = 1, numTabs do
        if SetCurrentGuildBankTab then SetCurrentGuildBankTab(tab) end
        if QueryGuildBankTab then QueryGuildBankTab(tab) end
        if QueryGuildBankLog then QueryGuildBankLog(tab) end
    end
    if origTab and origTab >= 1 and origTab <= numTabs and SetCurrentGuildBankTab then
        SetCurrentGuildBankTab(origTab)
    end
    if QueryGuildBankLog then
        lastMoneyLogQueryAt = GetTime()
        QueryGuildBankLog(GetMoneyLogTab())
    end
    isTabSwitching = false
end

function Scanner:ForceScan()
    VM:LogDebug("ForceScan triggered")
    if VM.Fulfillment and VM.Fulfillment.isWithdrawing then
        VM:Print("Please wait for the active withdrawal to finish before scanning.")
        return
    end
    -- Attempted even when no session was detected: queries are simply ignored if the bank is closed
    local now = time()
    if (now - lastScanTime) < SCAN_COOLDOWN then
        VM:Print("Please wait a moment before scanning again.")
        return
    end
    lastScanTime = now

    suppressChatPrint = false
    self:RequestAllTabsAndLogs()
    self:TriggerDebouncedScan(true, 0.75)
end

function Scanner:RunFullScanPass(isFinal)
    if VM.Fulfillment and VM.Fulfillment.isWithdrawing then
        scanDebounceIsFinal = isFinal
        scanDebounceTimeLeft = 0.5
        scanDebounceFrame:Show()
        return
    end

    isScanning = true
    ignoreSlotEventsUntil = GetTime() + 0.8
    ignoreLogEventsUntil = GetTime() + 0.9
    scanDebounceFrame:Hide()
    scanTimeoutFrame:Hide()

    local itemCount = 0
    local logsAdded = 0
    local moneyAdded = 0

    local ok1, res1 = pcall(function() return self:ScanBank() end)
    if ok1 then itemCount = res1 or 0 else VM:LogDebug("ScanBank error: " .. tostring(res1)) end

    local ok2, res2 = pcall(function() return self:ScanLogs() end)
    if ok2 then logsAdded = res2 or 0 else VM:LogDebug("ScanLogs error: " .. tostring(res2)) end

    local ok3, res3 = pcall(function() return self:ScanMoneyLogs() end)
    if ok3 then moneyAdded = res3 or 0 else VM:LogDebug("ScanMoneyLogs error: " .. tostring(res3)) end

    -- A tab purchase that also appears as a plain gold withdrawal is booked only once
    if VM.Ledger and VM.Ledger.MergeTabPurchaseDuplicates then
        local okT, errT = pcall(function() return VM.Ledger:MergeTabPurchaseDuplicates() end)
        if not okT then VM:LogDebug("MergeTabPurchaseDuplicates error: " .. tostring(errT)) end
    end

    -- Withdrawn items that came back are paired automatically, however long ago they were taken
    if VM.Ledger and VM.Ledger.AutoPairReturns then
        local okP, errP = pcall(function() return VM.Ledger:AutoPairReturns() end)
        if not okP then VM:LogDebug("AutoPairReturns error: " .. tostring(errP)) end
    end

    -- Gold deposits by officers who hold member payments are transfers of that money
    if VM.Ledger and VM.Ledger.ReconcileHeldDeposits then
        local okR, errR = pcall(function() return VM.Ledger:ReconcileHeldDeposits() end)
        if not okR then VM:LogDebug("ReconcileHeldDeposits error: " .. tostring(errR)) end
    end

    -- Guild Needs: match deposits to members' offers
    if VM.Needs and VM.Needs.AfterScan then VM.Needs:AfterScan() end

    self.scanState = "COMPLETE"
    isScanning = false
    ignoreSlotEventsUntil = GetTime() + 0.6
    ignoreLogEventsUntil = GetTime() + 0.9

    if isFinal and not suppressChatPrint then
        VM:Print(string.format("Scan complete: %d items, %d item logs, %d gold logs stored.",
            itemCount or 0, logsAdded or 0, moneyAdded or 0))
    end
    suppressChatPrint = false

    -- A log/slot answer arrived while scanning (or inside the echo window): run one more pass
    if pendingRescan and self.isBankOpen and pendingRescanChain < 3 then
        pendingRescan = false
        pendingRescanChain = pendingRescanChain + 1
        suppressChatPrint = true
        self:TriggerDebouncedScan(false, 1.0)
    else
        pendingRescan = false
    end

    if VM.UI and VM.UI.UpdateScanStatusButton then
        VM.UI:UpdateScanStatusButton()
    end
end

function Scanner:ScanBank()
    -- Away from the bank the client has no slot data: a scan would look like an empty vault and
    -- overwrite everybody's copy. Item and money logs are still read.
    if not (self.windowSeen or (GuildBankFrame and GuildBankFrame:IsShown())) then
        VM:LogDebug("ScanBank skipped: the Guild Bank window was not open in this session")
        return 0
    end
    local numTabs = GB_API.GetNumTabs()
    if numTabs == 0 then return 0 end

    local origTab = (GetCurrentGuildBankTab and GetCurrentGuildBankTab()) or 1
    local maxTabs = math.max(numTabs, 6)
    local newTabs = {}
    local totalItemsScanned = 0
    local uniqueItemsCount = 0
    local oldTabs = VM.db.inventory and VM.db.inventory.tabs or {}
    local hasPendingItems = false

    isTabSwitching = true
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
            -- Read cached tab data only (server queries are issued by RequestAllTabsAndLogs);
            -- querying here caused slot-event echo loops and repeated inventory broadcasts.
            if SetCurrentGuildBankTab and numTabs > 1 and (GetCurrentGuildBankTab and GetCurrentGuildBankTab()) ~= tab then
                SetCurrentGuildBankTab(tab)
            end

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
                    if texture and count > 0 and (not link or link == "") then
                        hasPendingItems = true
                    end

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
    if origTab and origTab >= 1 and origTab <= numTabs and SetCurrentGuildBankTab then
        SetCurrentGuildBankTab(origTab)
    end
    isTabSwitching = false

    local bankMoney = 0
    if GetGuildBankMoney then
        local m = GetGuildBankMoney()
        if type(m) == "number" and m >= 0 then
            bankMoney = m
            lastObservedBankMoney = m
        end
    end

    if hasPendingItems and pendingRetries < 2 then
        pendingRetries = pendingRetries + 1
        VM:LogDebug(string.format("ScanBank detected occupied slots with missing item info; scheduling delayed re-scan (%d/2).", pendingRetries))
        self.scanState = "STALE"
        rescanTimeLeft = 0.75
        rescanFrame:Show()
        if bankMoney > 0 and VM.db.inventory then
            VM.db.inventory.gold = bankMoney
        end
        return 0
    end
    pendingRetries = 0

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

    -- Content signature: unchanged contents => no new inventory snapshot / broadcast (prevents queue floods).
    -- Compared with what this client currently shows, also when that came from a guildmate's sync.
    local function ContentSig(tabs, nTabs)
        local sigParts = { tostring(nTabs) }
        for tab = 1, math.max(maxTabs, nTabs or 0) do
            local t = tabs and tabs[tab]
            if t then
                table.insert(sigParts, string.format("#%d:%s:%s", tab, tostring(t.name), (t.isPurchased ~= false) and "1" or "0"))
                local keys = {}
                for k in pairs(t.items or {}) do table.insert(keys, tostring(k)) end
                table.sort(keys)
                for _, k in ipairs(keys) do
                    local it = t.items[k] or t.items[tonumber(k) or k]
                    table.insert(sigParts, k .. "=" .. tostring(it and it.count or 0))
                end
            end
        end
        return table.concat(sigParts, "|")
    end
    local contentSig = ContentSig(newTabs, numTabs)

    local inv = VM.db.inventory
    local currentSig = (inv and inv.tabs and next(inv.tabs)) and ContentSig(inv.tabs, inv.numTabs or numTabs) or nil
    if inv and currentSig == contentSig and (inv.lastScan or 0) > 0 then
        -- Unchanged contents: the vault is confirmed as of now. Update the scan time and who scanned,
        -- and tell guildmates with a tiny empty delta (no items) instead of the whole vault.
        local base = inv.lastScan
        local confirmAt = (GetServerTime and GetServerTime()) or time()
        if confirmAt <= base then confirmAt = base + 1 end
        local goldChanged = (bankMoney > 0 and inv.gold ~= bankMoney)
        inv.lastScan, inv.lastScanTime = confirmAt, confirmAt
        local pName = UnitName("player") or VM:GetPlayerName()
        inv.lastScanBy, inv.scannedBy = pName, pName
        inv.lastSyncedFrom = nil
        inv.contentSig = contentSig
        if bankMoney > 0 then inv.gold = bankMoney end
        if VM.db.scanMetadata and VM.db.scanMetadata ~= inv then
            VM.db.scanMetadata.lastScan, VM.db.scanMetadata.lastScanTime = confirmAt, confirmAt
            VM.db.scanMetadata.lastScanBy, VM.db.scanMetadata.scannedBy = pName, pName
        end
        if VM.Comms then
            local canDelta = VM.Comms.PeersSupportDelta and VM.Comms:PeersSupportDelta()
            -- At most one vault message a minute (scans can run several times per visit)
            if canDelta and (goldChanged or (confirmAt - (Scanner.lastInvBroadcastAt or 0)) >= 60) then
                Scanner.lastInvBroadcastAt = confirmAt
                VM.Comms:BroadcastInventoryDelta({ base = base, changes = {} })
            elseif goldChanged and VM.Comms.BroadcastInventoryGold then
                VM.Comms:BroadcastInventoryGold()
            end
        end
        if VM.UI then VM.UI:RefreshAll() end
        return uniqueItemsCount
    end

    -- Item-level changes against what this client shows now (sent as a small delta when possible)
    local delta = nil
    if inv and (inv.lastScan or 0) > 0 and inv.tabs and next(inv.tabs) and (inv.numTabs or numTabs) == numTabs then
        local sameTabs = true
        for tab = 1, maxTabs do
            local a, b = inv.tabs[tab], newTabs[tab]
            if (a == nil) ~= (b == nil) or (a and b and (tostring(a.name) ~= tostring(b.name)
                or (a.isPurchased ~= false) ~= (b.isPurchased ~= false))) then
                sameTabs = false
                break
            end
        end
        if sameTabs then
            delta = { base = inv.lastScan, changes = {} }
            for tab = 1, maxTabs do
                local a, b = inv.tabs[tab], newTabs[tab]
                if a and b then
                    for k, it in pairs(b.items or {}) do
                        local old = a.items and a.items[k]
                        if not old or (old.count or 0) ~= (it.count or 0) then
                            table.insert(delta.changes, { tab = tab, key = k, item = it })
                        end
                        -- Keep what this client already knows about the item (category, type)
                        if old and old.itemID == it.itemID then
                            it.itemType = it.itemType or old.itemType
                            it.equipSlot = it.equipSlot or old.equipSlot
                            it.cachedCategory = it.cachedCategory or old.cachedCategory
                            it.infoChecked = it.infoChecked or old.infoChecked
                        end
                    end
                    for k, old in pairs(a.items or {}) do
                        if not (b.items and b.items[k]) then
                            table.insert(delta.changes, { tab = tab, key = k, item = old, removed = true })
                        end
                    end
                end
            end
        end
    end

    local serverTime = (GetServerTime and GetServerTime()) or time()
    -- A snapshot is identified by its scan time: never reuse the previous one
    if inv and (inv.lastScan or 0) >= serverTime then serverTime = inv.lastScan + 1 end
    local pName = UnitName("player") or VM:GetPlayerName()
    VM.db.inventory = {
        lastScan = serverTime,
        lastScanTime = serverTime,
        lastScanBy = pName,
        scannedBy = pName,
        lastSyncedFrom = nil,
        gold = bankMoney,
        numTabs = numTabs,
        contentSig = contentSig,
        tabs = newTabs
    }
    if VM.db.scanMetadata then
        VM.db.scanMetadata.lastScan = serverTime
        VM.db.scanMetadata.lastScanTime = serverTime
        VM.db.scanMetadata.lastScanBy = pName
        VM.db.scanMetadata.scannedBy = pName
    end

    Scanner.lastInvBroadcastAt = serverTime
    VM.Comms:BroadcastInventory(delta)
    if VM.UI then VM.UI:RefreshAll() end
    return uniqueItemsCount
end

--------------------------------------------------------------------------------
-- Bank log mirror
-- The Guild Bank log is an ordered list per tab (plus one for gold) of which the game shows only the
-- newest lines (25), each with a whole-hour age and no id. Every client keeps a mirror of the lines it
-- has learned, numbered by position, and shares it (BLOG messages). A scan lines the visible log up
-- against the mirror like a diff (longest consistent overlap): the lines past the overlap are new.
-- Identical stacks are told apart by their position, not guessed from their time.
-- A line's Ledger entry id is built from its position ("L<anchor>_<stream>_<pos>"), so every client
-- that books the same line creates the same entry, and a hide or reassignment applies everywhere.
-- Two clients that start a numbering independently (no shared lines yet) get two anchors; once their
-- lines meet, the numberings are lined up exactly and the later anchor's copies are hidden.
--------------------------------------------------------------------------------
local BankLog = {}
VM.BankLog = BankLog

local MIN_SEGMENT_OVERLAP = 3        -- lines two numberings must share before they are merged
local KEEP_SECONDS = 60 * 86400      -- recorded lines are kept (and re-shared) this long

local function ServerNow() return (GetServerTime and GetServerTime()) or time() end

function BankLog:Store()
    local db = VM.db
    if not db then return nil end
    db.bankLog = db.bankLog or {}
    local s = db.bankLog
    s.streams = s.streams or {}                       -- [stream] = { [anchor] = segment }
    s.totals = s.totals or { items = {}, gold = 0 }   -- net bank movement of all lines learned
    s.baseline = s.baseline or { items = {}, gold = 0 } -- stock accepted as "already in the bank"
    s.lineDups = s.lineDups or {}                     -- entry id -> id it duplicates (local)
    s.maxAt = s.maxAt or 0                            -- newest record time (sync)
    s.maxLineAt = s.maxLineAt or 0                    -- newest record time of real log lines
    s.addSeq = s.addSeq or 0
    return s
end

function BankLog:Segments(stream)
    local s = self:Store()
    if not s then return {} end
    s.streams[stream] = s.streams[stream] or {}
    return s.streams[stream]
end

local function NewAnchor()
    local chars = "0123456789abcdefghijklmnopqrstuvwxyz"
    local t = {}
    for i = 1, 6 do
        local n = math.random(1, 36)
        t[i] = chars:sub(n, n)
    end
    return table.concat(t)
end

function BankLog:LineId(anchor, stream, pos)
    return string.format("L%s_%s_%d", anchor, stream, pos)
end

-- Client-independent identity of a log line: kind, the name as the log shows it, item and count.
-- Item lines: kind D(eposit) W(ithdraw) V (move) O(ther); gold lines: D W R(epair) B(uy tab)
-- F (withdraw for tab) O.
function BankLog:ItemKey(kind, name, itemID, itemName, count)
    local item = ((tonumber(itemID) or 0) > 0) and tostring(itemID) or ("n:" .. tostring(itemName or "?"):lower())
    return string.format("%s|%s|%s|%d", kind, VM:NormalizeName(name or ""), item, tonumber(count) or 0)
end

function BankLog:MoneyKey(kind, name, copper)
    return string.format("%s|%s|GOLD|%d", kind, VM:NormalizeName(name or ""), tonumber(copper) or 0)
end

local function ParseKey(k)
    local kind, name, item, n = tostring(k or ""):match("^(%u)|(.-)|(.-)|(%-?%d+)$")
    return kind, name, item, tonumber(n) or 0
end

-- The game sometimes lists a line before it knows the player's name (the log and the mail show
-- "Unknown"; the API returns no name) or the item (no link). Read again later, the same line has
-- the name: it is the same line, not a new one.
local function IsUnknownName(name)
    if name == nil or name == "" then return true end
    local l = name:lower()
    if l == "unknown" or l == "unattributed" then return true end
    return (UNKNOWNOBJECT ~= nil and name == UNKNOWNOBJECT) or (UNKNOWN ~= nil and name == UNKNOWN)
end

local function IsUnknownItem(item)
    return item == nil or item == "" or item == "0" or item == "n:" or item == "n:?" or item == "n:unknown item"
end

-- Two reads of one line: the same key, or the same kind, item and count where one read lacked the
-- name or the item
local function KeysMatch(a, b)
    if a == b then return true end
    local ka, na, ia, ca = ParseKey(a)
    local kb, nb, ib, cb = ParseKey(b)
    if not ka or ka ~= kb or ca ~= cb then return false end
    if (ia == "GOLD") ~= (ib == "GOLD") then return false end
    if na ~= nb and not (IsUnknownName(na) or IsUnknownName(nb)) then return false end
    if ia ~= ib and not (IsUnknownItem(ia) or IsUnknownItem(ib)) then return false end
    return true
end

-- Key a with whatever b knows that a did not
local function MergeKeys(a, b)
    local ka, na, ia, ca = ParseKey(a)
    local _, nb, ib = ParseKey(b)
    if not ka then return a end
    local name = (IsUnknownName(na) and not IsUnknownName(nb)) and nb or na
    local item = (IsUnknownItem(ia) and not IsUnknownItem(ib)) and ib or ia
    return string.format("%s|%s|%s|%d", ka, name, item, ca)
end

-- Signed effect of a line on the bank's contents (item key or "GOLD", amount)
local function Movement(k)
    local kind, _, item, n = ParseKey(k)
    if not kind then return nil, 0 end
    if item == "GOLD" then
        if kind == "D" then return item, n end
        if kind == "W" or kind == "R" or kind == "F" then return item, -n end
        return item, 0   -- B (tab bought: its gold left the bank on the "F" line, if from the bank) and others
    end
    if kind == "D" then return item, n end
    if kind == "W" then return item, -n end
    return item, 0
end

local function TimesMatch(a, b, now)
    a, b = tonumber(a) or 0, tonumber(b) or 0
    return math.abs(a - b) <= VM:LogLineTolerance(math.min(a, b), now)
end

function BankLog:CountLine(rec, sign)
    local s = self:Store()
    local item, n = Movement(rec.k)
    if not item or n == 0 then return end
    if item == "GOLD" then
        s.totals.gold = (s.totals.gold or 0) + sign * n
    else
        s.totals.items[item] = (s.totals.items[item] or 0) + sign * n
    end
end

function BankLog:Touch(rec, stream)
    local s = self:Store()
    local a = tonumber(rec.a) or 0
    if a > s.maxAt then s.maxAt = a end
    if stream ~= "ADD" and a > s.maxLineAt then s.maxLineAt = a end
end

local function Extend(seg, pos)
    seg.lo = seg.lo and math.min(seg.lo, pos) or pos
    seg.head = seg.head and math.max(seg.head, pos) or pos
end

local function CountRecs(seg)
    local n = 0
    for _ in pairs(seg.lines) do n = n + 1 end
    return n
end

-- Net bank movement of the snapshot lines from index first on (the lines a candidate calls new)
local function MovesFrom(snap, first)
    local moves = {}
    for i = math.max(1, first), #snap do
        local item, n = Movement(snap[i].k)
        if item and n ~= 0 then moves[item] = (moves[item] or 0) + n end
    end
    return moves
end

-- How far a candidate's new lines are from the change the bank's contents actually showed
-- (residual: item key or "GOLD" -> change not yet explained by other logs in this scan)
local function MovesMismatch(moves, residual, snap)
    local items = {}
    for _, line in ipairs(snap) do
        local item = Movement(line.k)
        if item then items[item] = true end
    end
    local miss = 0
    for item in pairs(items) do
        miss = miss + math.abs((moves[item] or 0) - (residual[item] or 0))
    end
    return miss
end

-- Position of snap[1] where the visible log lines up with a segment: every line the segment knows at
-- those positions has the same key and a compatible time, and at least one does.
-- Several positions fit only where the overlap is all repeats of the same lines (e.g. [A] known,
-- [A, A] visible: one new A, or an older A never seen; or 25 identical stacks in a row). Then:
-- 1. the fewest lines older than anything known (the log only grows at the new end, and the mirror
--    recorded everything that was visible),
-- 2. the new lines that explain the change in the bank's contents since the last scan (residual),
-- 3. the fewest new lines,
-- 4. the fewest lines matched only because one read lacked a name or item.
-- Returns the position, its overlap and the movement of its new lines.
function BankLog:AlignSnapshot(seg, snap, now, residual)
    local n = #snap
    if n == 0 or not seg.head then return nil end
    local best = nil
    for o = seg.head, seg.lo - n + 1, -1 do
        local ov, fuzzy, ok = 0, 0, true
        for i = 1, n do
            local rec = seg.lines[o + i - 1]
            if rec then
                if not KeysMatch(rec.k, snap[i].k) or not TimesMatch(rec.t, snap[i].t, now) then
                    ok = false
                    break
                end
                ov = ov + 1
                if rec.k ~= snap[i].k then fuzzy = fuzzy + 1 end
            end
        end
        if ok and ov > 0 then
            local cand = {
                o = o, ov = ov, fuzzy = fuzzy,
                below = math.max(0, seg.lo - o),
                new = math.max(0, o + n - 1 - seg.head),
            }
            cand.moves = MovesFrom(snap, seg.head - o + 2)
            cand.miss = residual and MovesMismatch(cand.moves, residual, snap) or 0
            if not best
                or cand.below < best.below
                or (cand.below == best.below and (cand.miss < best.miss
                    or (cand.miss == best.miss and (cand.new < best.new
                        or (cand.new == best.new and cand.fuzzy < best.fuzzy))))) then
                best = cand
            end
        end
    end
    if not best then return nil end
    return best.o, best.ov, best.moves
end

-- Records a visible log (snap: oldest first, each { k = key, t = time }) in the mirror.
-- isCovered(i): only used when the log matches nothing recorded yet (first scan, or more lines
-- passed than the log shows) - true when older Ledger entries already account for line i.
-- residual (optional): change in the bank's contents since the last scan that no log explained yet
-- (item key or "GOLD" -> amount); used to settle repeats and reduced by the new lines found here.
-- Returns newLines (to be booked by the caller: { i, stream, anchor, pos, id, rec }) and recorded
-- (every line recorded now, to be shared once booked).
function BankLog:Ingest(stream, snap, now, isCovered, residual)
    local newLines, recorded = {}, {}
    if not self:Store() or #snap == 0 then return newLines, recorded end
    local segs = self:Segments(stream)
    local bestAnchor, bestO, bestOv, bestMoves = nil, nil, 0, nil
    for anchor, seg in pairs(segs) do
        local o, ov, moves = self:AlignSnapshot(seg, snap, now, residual)
        if o and (ov > bestOv or (ov == bestOv and bestAnchor and anchor < bestAnchor)) then
            bestAnchor, bestO, bestOv, bestMoves = anchor, o, ov, moves
        end
    end
    if residual and bestMoves then
        for item, n in pairs(bestMoves) do residual[item] = (residual[item] or 0) - n end
    end

    local anchor, seg, o, unaligned
    if bestAnchor then
        anchor, seg, o = bestAnchor, segs[bestAnchor], bestO
    else
        anchor = NewAnchor()
        while segs[anchor] do anchor = NewAnchor() end
        seg = { lines = {} }
        segs[anchor] = seg
        o, unaligned = 1, true
        VM:LogDebug(string.format("BankLog: %s starts numbering %s (%d lines)", stream, anchor, #snap))
    end

    local knownHead = seg.head
    for i, line in ipairs(snap) do
        local pos = o + i - 1
        if not seg.lines[pos] then
            local rec = { k = line.k, t = line.t, a = now }
            local id = self:LineId(anchor, stream, pos)
            if VM.db.ledger[id] then
                rec.x, rec.s = id, "new"     -- another client already booked this line
            elseif (knownHead and pos <= knownHead) or (unaligned and isCovered and isCovered(i)) then
                rec.s = "seed"                -- accounted for before (gap inside the known lines, or older entries)
            else
                rec.s = "pending"
                table.insert(newLines, { i = i, stream = stream, anchor = anchor, pos = pos, id = id, rec = rec })
            end
            seg.lines[pos] = rec
            Extend(seg, pos)
            self:CountLine(rec, 1)
            self:Touch(rec, stream)
            table.insert(recorded, { stream = stream, anchor = anchor, pos = pos, rec = rec })
        elseif seg.lines[pos].k ~= line.k then
            -- A line recorded without the name (or item) now shows it
            self:UpgradeLine(stream, anchor, pos, seg.lines[pos], line.k)
        end
    end
    self:Prune(seg, now)
    return newLines, recorded
end

-- Lines older than KEEP_SECONDS, and all but the newest KEEP_LINES, leave the mirror (their effect
-- stays in the totals). Only the newest lines are ever needed to line up the visible log.
local KEEP_LINES = 500
function BankLog:Prune(seg, now)
    if not seg.head then return end
    local cutoff = now - KEEP_SECONDS
    local lo = nil
    for pos, rec in pairs(seg.lines) do
        local old = (tonumber(rec.a) or 0) < cutoff and (tonumber(rec.t) or 0) < cutoff and pos < seg.head - 30
        if old or pos <= seg.head - KEEP_LINES then
            seg.lines[pos] = nil
        elseif not lo or pos < lo then
            lo = pos
        end
    end
    seg.lo = lo or seg.head
end

-- After booking: lines that got no entry were accounted for otherwise; share everything recorded
function BankLog:Share(recorded)
    for _, r in ipairs(recorded) do
        if r.rec.s == "pending" then r.rec.s = "acct" end
        if VM.Comms and VM.Comms.BroadcastBankLine then
            VM.Comms:BroadcastBankLine(r.stream, r.anchor, r.pos, r.rec)
        end
    end
end

-- Re-share the lines recorded after sinceTs (ledger sync with a peer that is behind)
function BankLog:ShareSince(sinceTs)
    local s = self:Store()
    if not s or not (VM.Comms and VM.Comms.BroadcastBankLine) then return end
    local minTs = tonumber(sinceTs) or 0
    for stream, segs in pairs(s.streams) do
        for anchor, seg in pairs(segs) do
            for pos, rec in pairs(seg.lines) do
                if (tonumber(rec.a) or 0) > minTs then
                    VM.Comms:BroadcastBankLine(stream, anchor, pos, rec)
                end
            end
        end
    end
end

function BankLog:GetMaxAt()
    local s = self:Store()
    return s and s.maxAt or 0
end

-- A line shared by another client
function BankLog:ReceiveLine(stream, anchor, pos, t, state, x, a, k)
    local s = self:Store()
    if not s or not stream or not anchor or not pos or not k or k == "" then return end
    if not (stream == "M" or stream == "ADD" or stream:match("^T%d+$")) then return end
    -- A numbering already merged into another one: its lines go to their place there
    local origAnchor = anchor
    anchor, pos = self:ResolveAnchor(stream, anchor, pos)
    local mapped = (anchor ~= origAnchor)
    local segs = self:Segments(stream)
    local seg = segs[anchor]
    if not seg then
        seg = { lines = {} }
        segs[anchor] = seg
    end
    local rec = seg.lines[pos]
    if rec then
        if rec.k ~= k then
            if not KeysMatch(rec.k, k) then
                VM:LogDebug(string.format("BankLog: conflicting line %s/%s/%d ignored", stream, anchor, pos))
                return
            end
            -- The sender read the name (or item) this client's read lacked, or the other way round
            self:UpgradeLine(stream, anchor, pos, rec, k, true)
        end
        if x and x ~= "" and x ~= rec.x then
            if rec.x then
                -- Two entries for one line: the id that sorts first stays (the winning numbering's,
                -- whatever order the lines arrived in), the other is hidden
                self:KeepFirstBooking(rec, x, true)
            elseif mapped then
                -- The merged-into numbering accounted for the line without an entry: this copy is hidden
                self:MarkLineDuplicate(x, nil)
            else
                rec.x, rec.s = x, state
            end
        end
        if (tonumber(a) or 0) > (tonumber(rec.a) or 0) then rec.a = a end
    else
        rec = { k = k, t = tonumber(t) or 0, s = state, x = (x and x ~= "") and x or nil, a = tonumber(a) or 0 }
        seg.lines[pos] = rec
        Extend(seg, pos)
        if stream ~= "ADD" then self:CountLine(rec, 1) end
    end
    self:Touch(rec, stream)
    if stream ~= "ADD" then self:Reconcile(stream, true) end
end

-- Offset d (segment L position p = segment W position p + d) at which two numberings of the same
-- log agree on at least MIN_SEGMENT_OVERLAP shared lines without any contradiction. Only a single
-- best offset counts: lines that fit several offsets (repeats of identical lines) are not enough
-- yet, the merge waits for lines that pin the offset down.
function BankLog:AlignSegments(W, L, now)
    if not (W.head and L.head) then return nil end
    local need = math.min(MIN_SEGMENT_OVERLAP, CountRecs(W), CountRecs(L))
    if need <= 0 then return nil end
    -- Two numberings of one log meet at their newest lines: only those are compared
    local WINDOW = 300
    local wLo, lLo = math.max(W.lo, W.head - WINDOW), math.max(L.lo, L.head - WINDOW)
    local bestD, bestOv, tied = nil, 0, false
    for d = wLo - L.head, W.head - lLo do
        local ov, ok = 0, true
        for p, rec in pairs(L.lines) do
            local w = (p >= lLo) and W.lines[p + d] or nil
            if w then
                if not KeysMatch(w.k, rec.k) or not TimesMatch(w.t, rec.t, now) then
                    ok = false
                    break
                end
                ov = ov + 1
            end
        end
        if ok and ov >= need then
            if ov > bestOv then
                bestD, bestOv, tied = d, ov, false
            elseif ov == bestOv then
                tied = true
            end
        end
    end
    if tied then return nil end
    return bestD
end

-- Where a merged numbering's lines now live: anchor -> { to = anchor, d = offset }
function BankLog:ResolveAnchor(stream, anchor, pos)
    local s = self:Store()
    local map = s.anchorMap and s.anchorMap[stream]
    local guard = 0
    while map and map[anchor] and guard < 10 do
        pos = pos + map[anchor].d
        anchor = map[anchor].to
        guard = guard + 1
    end
    return anchor, pos
end

-- The same line known under two numberings: the smaller anchor's booking stands, the other's entry
-- is hidden (on every client, since every client decides the same way)
function BankLog:MarkLineDuplicate(id, keepId)
    local s = self:Store()
    if not s or not id then return end
    s.lineDups[id] = keepId or true
    local tx = VM.db.ledger[id]
    if tx and not tx.lineDup then
        tx.deleted = true
        tx.dupOf = keepId or id
        tx.lineDup = true
        if VM.UI and VM.UI.RefreshAll then VM.UI:RefreshAll() end
    end
end

-- rec already has entry rec.x; another entry x claims the same line. The id that sorts first stays
-- (the smallest anchor's, the winning numbering), so every client keeps the same one.
function BankLog:KeepFirstBooking(rec, x, quiet)
    if not rec.x or not x or rec.x == x then return end
    local keep, drop = rec.x, x
    if x < rec.x then keep, drop = x, rec.x end
    rec.x = keep
    -- The kept copy was booked without a name (read before the game knew it): it takes the
    -- other copy's attribution, including an officer's reassignment, and the log name it read
    local kt, dt = VM.db.ledger[keep], VM.db.ledger[drop]
    if kt and dt and not dt.lineDup then
        local changed = false
        if kt.player == "UNATTRIBUTED" and dt.player and dt.player ~= "" and dt.player ~= "UNATTRIBUTED" then
            kt.player, kt.attributedTo, kt.guildCategory = dt.player, dt.attributedTo or dt.player, dt.guildCategory
            changed = true
        end
        if (not kt.rawSender or kt.rawSender == "" or kt.rawSender == "UNATTRIBUTED")
            and dt.rawSender and dt.rawSender ~= "" and dt.rawSender ~= "UNATTRIBUTED" then
            kt.rawSender = dt.rawSender
            changed = true
        end
        if changed then
            kt.updatedAt = time()
            if not quiet and VM.Comms then VM.Comms:BroadcastTransaction(kt) end
        end
    end
    self:MarkLineDuplicate(drop, keep)
    -- An entry hidden earlier as a copy of the one now dropped is not un-hidden: both copies of one
    -- line were never both meant to count
end

-- Whether an entry can be the booking of a line (same direction, item and count, or gold)
local function EntryFitsLine(tx, k)
    local kind, _, item, n = ParseKey(k)
    if not kind or not tx then return false end
    local isGold = (tx.itemLink == "GOLD")
    if (item == "GOLD") ~= isGold then return false end
    if kind == "D" and tx.type ~= "IN" then return false end
    if (kind == "W" or kind == "R" or kind == "F" or kind == "B") and tx.type ~= "OUT" then return false end
    if isGold then return true end
    if math.abs(tonumber(tx.count) or 0) ~= math.abs(n) then return false end
    local id = tonumber(tx.itemID) or 0
    if id > 0 and not IsUnknownItem(item) and tostring(id) ~= item then return false end
    return true
end

-- An entry whose line (found through its id, also after its numbering was merged into another)
-- is already claimed by another entry: one line, two entries. The id that sorts first stays, as
-- when two copies meet in Reconcile. Happens when the entry arrives after the merge, or when an
-- earlier build dropped the line (a read with the name met one without it).
function BankLog:CheckLineEntry(tx, quiet)
    if not tx or tx.lineDup or type(tx.id) ~= "string" then return end
    local anchor, stream, pos = tx.id:match("^L(%w+)_(%u%w*)_(%-?%d+)$")
    if not anchor or stream == "ADD" then return end
    local s = self:Store()
    if not s or not s.streams[stream] then return end
    local a2, p2 = self:ResolveAnchor(stream, anchor, tonumber(pos))
    local seg = s.streams[stream][a2]
    local rec = seg and seg.lines[p2]
    if not rec or not rec.x or rec.x == tx.id then return end
    if not EntryFitsLine(tx, rec.k) then
        VM:LogDebug(string.format("BankLog: %s points at %s/%s/%d (%s), which does not fit it", tx.id, stream, a2, p2, tostring(rec.k)))
        return
    end
    self:KeepFirstBooking(rec, tx.id, quiet)
end

function BankLog:CheckLineEntries(quiet)
    if not (VM.db and VM.db.ledger) then return end
    local ids = {}
    for id, tx in pairs(VM.db.ledger) do
        if not tx.lineDup and VM:IsLineTxId(id) then ids[#ids + 1] = id end
    end
    table.sort(ids)
    for _, id in ipairs(ids) do
        local tx = VM.db.ledger[id]
        if tx and not tx.lineDup then self:CheckLineEntry(tx, quiet) end
    end
end

-- Re-apply a line duplicate's hiding after its entry was replaced by a sync update
function BankLog:ApplyLineDup(tx)
    local s = self:Store()
    local keep = s and tx and s.lineDups[tx.id]
    if keep then
        tx.deleted = true
        tx.dupOf = (keep ~= true) and keep or tx.id
        tx.lineDup = true
    end
end

-- A line recorded as key rec.k is read as k (same line, see KeysMatch): fill in what k knows, on the
-- line and on its entry. quiet: the change came from a peer (it shares its own result), only update
-- locally.
function BankLog:UpgradeLine(stream, anchor, pos, rec, k, quiet)
    local merged = MergeKeys(rec.k, k)
    if merged == rec.k then return false end
    local _, oldName, oldItem = ParseKey(rec.k)
    local _, name, item = ParseKey(merged)
    VM:LogDebug(string.format("BankLog: line %s/%s/%d now reads %s (was %s)", stream, anchor, pos, merged, tostring(rec.k)))
    rec.k = merged
    -- Re-shared with peers that are behind; the bank's contents are unaffected (same movement)
    local s = self:Store()
    rec.a = math.max(tonumber(rec.a) or 0, ServerNow())
    if rec.a > s.maxAt then s.maxAt = rec.a end
    if not quiet and VM.Comms and VM.Comms.BroadcastBankLine then
        VM.Comms:BroadcastBankLine(stream, anchor, pos, rec)
    end
    local tx = rec.x and VM.db.ledger[rec.x]
    if tx then
        self:UpgradeEntry(tx, (name ~= oldName) and name or nil, (item ~= oldItem) and item or nil, quiet)
    end
    return true
end

-- Name and link of an item the bank holds (or held), else from the item cache
local function ItemInfoFor(itemID)
    local name, link = nil, nil
    for _, tab in pairs((VM.db and VM.db.inventory and VM.db.inventory.tabs) or {}) do
        for _, it in pairs(tab.items or {}) do
            if type(it) == "table" and tonumber(it.itemID) == itemID then
                name, link = name or it.name, link or it.link or it.itemLink
            end
        end
    end
    if GetItemInfo and not (name and link) then
        local n, l = GetItemInfo(itemID)
        name, link = name or n, link or l
    end
    return name, link
end
BankLog.ItemInfoFor = ItemInfoFor

-- An entry booked from a line read without the name (UNATTRIBUTED) or the item ("Unknown Item")
-- gets them. An officer's reassignment is kept; only the recorded log name changes then.
function BankLog:UpgradeEntry(tx, name, item, quiet)
    local changed = false
    if name and not IsUnknownName(name) then
        local who = VM:CanonicalActor(name)
        if who ~= "UNATTRIBUTED" then
            if not tx.rawSender or tx.rawSender == "" or tx.rawSender == "UNATTRIBUTED" then
                tx.rawSender = who
                changed = true
            end
            if not tx.player or tx.player == "" or tx.player == "UNATTRIBUTED" then
                tx.player, tx.attributedTo = who, who
                changed = true
            end
        end
    end
    local id = tonumber(item)
    if id and id > 0 and (tonumber(tx.itemID) or 0) <= 0 then
        local n, l = ItemInfoFor(id)
        tx.itemID = id
        tx.itemName = n or tx.itemName
        tx.itemLink = l or tx.itemLink
        if (tonumber(tx.unitPriceAtTime) or 0) <= 0 then
            tx.unitPriceAtTime = VM:GetEffectiveLivePrice(id, tx.itemLink, 0)
        end
        changed = true
    end
    if changed then
        tx.updatedAt = time()
        if not quiet and VM.Comms then VM.Comms:BroadcastTransaction(tx) end
        if VM.UI and VM.UI.RefreshAll then VM.UI:RefreshAll() end
    end
    return changed
end

-- Every stream (at login: numberings that could not be lined up before are merged now), then
-- every entry against the line it belongs to
function BankLog:ReconcileAll(quiet)
    local s = self:Store()
    if not s then return end
    for stream in pairs(s.streams) do
        if stream ~= "ADD" then self:Reconcile(stream, quiet) end
    end
    self:CheckLineEntries(quiet)
end

function BankLog:Reconcile(stream, quiet)
    local segs = self:Segments(stream)
    local anchors = {}
    for a in pairs(segs) do anchors[#anchors + 1] = a end
    if #anchors < 2 then return end
    table.sort(anchors)
    local now = ServerNow()
    for i = 1, #anchors do
        local wa = anchors[i]
        local W = segs[wa]
        if W then
            for j = i + 1, #anchors do
                local la = anchors[j]
                local L = segs[la]
                if L then
                    local d = self:AlignSegments(W, L, now)
                    if d then
                        for p, rec in pairs(L.lines) do
                            local q = p + d
                            local w = W.lines[q]
                            if w then
                                self:CountLine(rec, -1)
                                if rec.x and w.x then
                                    if rec.x ~= w.x then self:KeepFirstBooking(w, rec.x, quiet) end
                                elseif rec.x then
                                    self:MarkLineDuplicate(rec.x, nil)
                                end
                                if w.k ~= rec.k then self:UpgradeLine(stream, wa, q, w, rec.k, quiet) end
                            else
                                W.lines[q] = rec
                                Extend(W, q)
                            end
                        end
                        segs[la] = nil
                        local s = self:Store()
                        s.anchorMap = s.anchorMap or {}
                        s.anchorMap[stream] = s.anchorMap[stream] or {}
                        s.anchorMap[stream][la] = { to = wa, d = d }
                        VM:LogDebug(string.format("BankLog: %s numbering %s merged into %s (offset %d)", stream, la, wa, d))
                    end
                end
            end
        end
    end
end

-- The bank's contents per item key (all tabs), from the last vault scan
local function InventoryCounts()
    local inv = VM.db and VM.db.inventory
    if not inv or not inv.tabs then return nil end
    local counts = {}
    for _, tab in pairs(inv.tabs) do
        for key, it in pairs(tab.items or {}) do
            if type(it) == "table" then
                local id = tonumber(it.itemID) or 0
                local k = (id > 0) and tostring(id) or ("n:" .. tostring(it.name or key):lower())
                counts[k] = (counts[k] or 0) + (tonumber(it.count) or 0)
            end
        end
    end
    return counts
end

-- Change in the bank's item contents since the last scan that the logs have not explained yet
-- (nil when the vault was not scanned again since, then repeats are settled conservatively)
function BankLog:ItemResidual()
    local s = self:Store()
    local inv = VM.db and VM.db.inventory
    if not s or not s.expectInv or not inv or (tonumber(inv.lastScan) or 0) <= (s.expectAt or 0) then return nil end
    local counts = InventoryCounts()
    if not counts then return nil end
    local residual = {}
    for k, v in pairs(counts) do residual[k] = v - (s.expectInv[k] or 0) end
    for k, v in pairs(s.expectInv) do
        if counts[k] == nil then residual[k] = -v end
    end
    return residual
end

-- After an item log scan: the expected contents follow the vault scan, or the new lines
function BankLog:AfterItemScan(newMoves)
    local s = self:Store()
    if not s then return end
    local inv = VM.db.inventory
    local counts = InventoryCounts()
    if counts and inv and (tonumber(inv.lastScan) or 0) > (s.expectAt or 0) then
        s.expectInv, s.expectAt = counts, tonumber(inv.lastScan)
    elseif s.expectInv then
        for k, n in pairs(newMoves) do s.expectInv[k] = (s.expectInv[k] or 0) + n end
    end
end

function BankLog:GoldResidual(currentGold)
    local s = self:Store()
    if not s or not s.expectGold or type(currentGold) ~= "number" or currentGold < 0 then return nil end
    return { GOLD = currentGold - s.expectGold }
end

function BankLog:AfterGoldScan(currentGold)
    local s = self:Store()
    if s and type(currentGold) == "number" and currentGold >= 0 then s.expectGold = currentGold end
end

function BankLog:LineMovement(rec)
    return Movement(rec and rec.k)
end

--------------------------------------------------------------------------------
-- Bank check: the bank's contents against what the recorded log lines explain (plus entries added
-- from this check and stock accepted as already in the bank). Silent while everything adds up.
--------------------------------------------------------------------------------
local function ItemDisplayName(key, fallback)
    local id = tonumber(key)
    if id and GetItemInfo then
        local name = GetItemInfo(id)
        if name then return name end
    end
    if fallback then return fallback end
    if tostring(key):sub(1, 2) == "n:" then return tostring(key):sub(3) end
    return "Item " .. tostring(key)
end

-- Returns nil when there is nothing to compare yet, else { stale = bool, rows = { { key, name, diff } },
-- goldDiff } (diff > 0: the bank holds more than the Ledger explains)
function BankLog:GetBankCheck()
    local s = self:Store()
    local inv = VM.db and VM.db.inventory
    if not s or not inv or not inv.lastScan or inv.lastScan == 0 or not inv.tabs then return nil end
    local anyLine = false
    for stream in pairs(s.streams) do
        if stream ~= "ADD" then anyLine = true break end
    end
    if not anyLine then return nil end

    -- Lines recorded after the last look at the bank's contents are not reflected in them yet
    if s.maxLineAt > (tonumber(inv.lastScan) or 0) + 120 then
        return { stale = true, rows = {}, goldDiff = 0 }
    end

    local have, names = {}, {}
    for _, tab in pairs(inv.tabs) do
        for key, it in pairs(tab.items or {}) do
            if type(it) == "table" then
                local id = tonumber(it.itemID) or 0
                local k = (id > 0) and tostring(id) or ("n:" .. tostring(it.name or key):lower())
                have[k] = (have[k] or 0) + (tonumber(it.count) or 0)
                names[k] = it.name
            end
        end
    end

    local expect = {}
    for k, v in pairs(s.totals.items) do expect[k] = (expect[k] or 0) + v end
    for k, v in pairs(s.baseline.items) do expect[k] = (expect[k] or 0) + v end
    local expectGold = (s.totals.gold or 0) + (s.baseline.gold or 0)
    for _, seg in pairs(s.streams.ADD or {}) do
        for _, rec in pairs(seg.lines) do
            local tx = rec.x and VM.db.ledger[rec.x]
            if not (tx and tx.deleted) then
                local item, n = Movement(rec.k)
                if item == "GOLD" then
                    expectGold = expectGold + n
                elseif item then
                    expect[item] = (expect[item] or 0) + n
                end
            end
        end
    end

    local rows, seen = {}, {}
    local function addRow(k)
        if seen[k] then return end
        seen[k] = true
        local diff = (have[k] or 0) - (expect[k] or 0)
        if diff ~= 0 then
            table.insert(rows, { key = k, name = ItemDisplayName(k, names[k]), diff = diff })
        end
    end
    for k in pairs(have) do addRow(k) end
    for k in pairs(expect) do addRow(k) end
    table.sort(rows, function(a, b) return tostring(a.name) < tostring(b.name) end)

    local goldDiff = 0
    if type(inv.gold) == "number" and inv.gold >= 0 then
        goldDiff = inv.gold - expectGold
    end
    return { stale = false, rows = rows, goldDiff = goldDiff }
end

function BankLog:CountIssues()
    local check = self:GetBankCheck()
    if not check or check.stale then return 0 end
    return #check.rows + ((check.goldDiff ~= 0) and 1 or 0)
end

-- Officer: book a transaction the log no longer shows. key = item key or "GOLD"; amount > 0 is a
-- deposit, < 0 a withdrawal (items: count, gold: copper).
function BankLog:AddMissing(key, amount, member)
    local s = self:Store()
    if not s or not VM:IsOfficer() then return nil end
    amount = tonumber(amount) or 0
    local who = VM:NormalizeName(member or "")
    if amount == 0 or who == "" then return nil end
    s.addSeq = (s.addSeq or 0) + 1
    local anchor = VM:GetInstallId()
    local pos = s.addSeq
    local id = self:LineId(anchor, "ADD", pos)
    -- The missing line happened before everything the log still shows: date the entry just before
    -- the oldest recorded line, so it never looks like a return of a later withdrawal
    local now = ServerNow()
    for stream, segs in pairs(s.streams) do
        if (key == "GOLD") == (stream == "M") and stream ~= "ADD" then
            for _, seg in pairs(segs) do
                for _, rec in pairs(seg.lines) do
                    if rec.t and rec.t - 60 < now then now = rec.t - 60 end
                end
            end
        end
    end
    local note = "Added from the bank check"
    local tx
    if key == "GOLD" then
        if amount > 0 then
            tx = VM:WithTxId(id, function() return VM.Ledger:RecordGoldDeposit(who, amount, "BANK_MONEY_LOG", who, who, now, note) end)
        else
            tx = VM:WithTxId(id, function() return VM.Ledger:RecordGoldWithdrawal(who, -amount, "BANK_MONEY_LOG", now, who, who, note) end)
        end
    else
        local itemID = tonumber(key) or 0
        local name, link = nil, nil
        -- The bank holds the item (or held it): its scanned name and link need no item cache
        if itemID > 0 then name, link = ItemInfoFor(itemID) end
        name = name or ItemDisplayName(key)
        link = link or ("[" .. tostring(name) .. "]")
        if amount > 0 then
            tx = VM:WithTxId(id, function() return VM.Ledger:RecordDeposit(who, itemID, link, amount, "BANK_LOG", now, 1, false) end)
        else
            -- Booked like a scanned withdrawal: free on a Free-for-All tab, else at full value
            local isFFA = (VM:GetTabRule(1).mode == "FREE")
            tx = {
                id = id, type = "OUT", player = who, rawSender = who, attributedTo = who,
                itemID = itemID, itemLink = link, itemName = name, count = -amount,
                unitPriceAtTime = VM:GetEffectiveLivePrice(itemID, link, 0), chargedUnitPrice = 0,
                chargedTotalPrice = isFFA and 0 or nil, priceMode = isFFA and "FREE" or "DIRECT",
                timestamp = now, updatedAt = time(), officer = VM:GetPlayerName(),
                source = isFFA and "FFA_SCAN" or "BANK_LOG", isFFA = isFFA, tab = 1, isManual = false, deleted = false,
            }
            VM.db.ledger[id] = tx
        end
    end
    if not tx then return nil end
    tx.note = note
    tx.timestamp = now
    tx.noAutoPair = true   -- a catch-up entry, not a return of anything (synced as state flag 3)
    VM.Comms:BroadcastTransaction(tx)
    local kind = (amount > 0) and "D" or "W"
    local k = (key == "GOLD") and self:MoneyKey(kind, who, math.abs(amount))
        or string.format("%s|%s|%s|%d", kind, who, key, math.abs(amount))
    local rec = { k = k, t = now, s = "new", x = tx.id, a = now }
    local segs = self:Segments("ADD")
    segs[anchor] = segs[anchor] or { lines = {} }
    segs[anchor].lines[pos] = rec
    Extend(segs[anchor], pos)
    self:Touch(rec, "ADD")
    if VM.Comms.BroadcastBankLine then VM.Comms:BroadcastBankLine("ADD", anchor, pos, rec) end
    if VM.UI then VM.UI:RefreshAll() end
    return tx
end

-- Accept a difference as stock the bank had before tracking started (this client only)
function BankLog:AcceptAsStock(key, amount)
    local s = self:Store()
    if not s then return end
    amount = tonumber(amount) or 0
    if key == "GOLD" then
        s.baseline.gold = (s.baseline.gold or 0) + amount
    else
        s.baseline.items[key] = (s.baseline.items[key] or 0) + amount
    end
    if VM.UI then VM.UI:RefreshAll() end
end

--------------------------------------------------------------------------------
-- Booking one new log line
--------------------------------------------------------------------------------
local function AgeSeconds(year, month, day, hour)
    if year == nil and month == nil and day == nil and hour == nil then return nil end
    return (tonumber(year) or 0) * 31536000 + (tonumber(month) or 0) * 2592000
        + (tonumber(day) or 0) * 86400 + (tonumber(hour) or 0) * 3600
end

-- The game lists log lines oldest first (index 1 = oldest, the last index = the newest line).
-- Should a client ever list them the other way round, the lines' ages show it. Returns the indices
-- oldest first.
local function OldestFirst(n, ageOf)
    local order = {}
    local firstAge = (n > 1) and ageOf(1) or nil
    local lastAge = (n > 1) and ageOf(n) or nil
    if firstAge and lastAge and firstAge < lastAge then
        for i = n, 1, -1 do order[#order + 1] = i end
    else
        for i = 1, n do order[#order + 1] = i end
    end
    return order
end

local function TimeFromAge(now, numTx, i, year, month, day, hour)
    if year ~= nil or month ~= nil or day ~= nil or hour ~= nil then
        local ageSec = (tonumber(year) or 0) * 31536000
                     + (tonumber(month) or 0) * 2592000
                     + (tonumber(day) or 0) * 86400
                     + (tonumber(hour) or 0) * 3600
        return now - ageSec
    end
    return now - ((numTx - i) * 1800)
end

-- Books an item deposit/withdrawal line under the line's id; returns the entry (nil when the
-- withdrawal is already accounted for by an officer's request)
local function BookItemLine(entry, id, isOfficer, officerItemPool)
    if entry.isDeposit then
        return VM:WithTxId(id, function()
            return VM.Ledger:RecordDeposit(entry.normName, entry.itemID, entry.cleanLink, entry.count, "BANK_LOG", entry.computedTimestamp, entry.tab, entry.isFFA)
        end)
    end

    local matchedReq = nil
    if isOfficer and VM.Fulfillment and VM.Fulfillment.FindMatchingApprovedRequest then
        matchedReq = VM.Fulfillment:FindMatchingApprovedRequest(entry.normName, entry.itemID, entry.itemName, entry.count, 0, true)
    end

    local ahPrice = VM:GetEffectiveLivePrice(entry.itemID, entry.cleanLink, 0)
    local itemName = entry.itemName or entry.cleanLink:gsub("^%[", ""):gsub("%]$", "")

    if matchedReq then
        local effMode = matchedReq.priceMode or (entry.rule and entry.rule.mode) or "FREE"
        local effPct = matchedReq.pricePercent or (entry.rule and entry.rule.percent) or 50
        -- Locked price from approval (falls back to live price for old requests)
        if tonumber(matchedReq.priceAtRequest) and tonumber(matchedReq.priceAtRequest) > 0 then
            ahPrice = tonumber(matchedReq.priceAtRequest)
        end
        local totalCharged = (matchedReq.quotedTotalPrice ~= nil) and tonumber(matchedReq.quotedTotalPrice)
            or VM:CalculateMemberTotalPrice(ahPrice, entry.count, { mode = effMode, percent = effPct })
        if effMode == "FREE" then totalCharged = 0 end
        local unitCharged = (entry.count > 0) and math.floor(totalCharged / entry.count) or totalCharged
        local targetPlayer = VM:NormalizeName(matchedReq.requester)

        local tx = {
            id = id,
            type = "OUT",
            player = targetPlayer,
            rawSender = entry.normName,
            attributedTo = targetPlayer,
            itemID = entry.itemID,
            itemLink = entry.cleanLink,
            itemName = itemName,
            count = entry.count,
            unitPriceAtTime = ahPrice,
            chargedUnitPrice = unitCharged,
            chargedTotalPrice = totalCharged,
            priceMode = effMode,
            pricePercent = effPct,
            isFFA = (effMode == "FREE"),
            tab = entry.tab,
            timestamp = entry.computedTimestamp,
            updatedAt = time(),
            officer = VM:GetPlayerName(),
            source = "REQUEST",
            fulfillmentId = matchedReq.id,
            recipient = targetPlayer,
            isManual = false,
            deleted = false
        }
        VM.db.ledger[tx.id] = tx
        VM.Comms:BroadcastTransaction(tx)
        VM.Fulfillment:CompleteRequest(matchedReq.id, {
            skipLedger = true,
            completedBy = entry.normName,
            completedAt = entry.computedTimestamp,
            method = "BANK"
        })
        return tx
    elseif ConsumeAccountedOfficerItem(officerItemPool, entry.normName, entry.itemKey, entry.count) then
        -- Already accounted for by an officer's PREPARED or FULFILLED request
        return nil
    end

    local isFFA = entry.isFFA
    local tx = {
        id = id,
        type = "OUT",
        player = entry.normName,
        rawSender = entry.normName,
        attributedTo = entry.normName,
        itemID = entry.itemID,
        itemLink = entry.cleanLink,
        itemName = itemName,
        count = entry.count,
        unitPriceAtTime = ahPrice,
        chargedUnitPrice = 0,
        -- Free-for-All: free withdrawal. Otherwise a direct withdrawal without an approved request,
        -- booked at 100% AH value on the actor (zero GUILD subsidy) so withdraw + redeposit nets to 0g.
        chargedTotalPrice = isFFA and 0 or nil,
        priceMode = isFFA and "FREE" or "DIRECT",
        timestamp = entry.computedTimestamp,
        updatedAt = time(),
        officer = VM:GetPlayerName(),
        source = isFFA and "FFA_SCAN" or "BANK_LOG",
        isFFA = isFFA and true or false,
        tab = entry.tab,
        isManual = false,
        deleted = false
    }
    VM.db.ledger[tx.id] = tx
    VM.Comms:BroadcastTransaction(tx)
    return tx
end

local function NoteScanned()
    local serverTime = ServerNow()
    local pName = UnitName("player") or VM:GetPlayerName()
    if VM.db.inventory then
        if not VM.db.inventory.lastScan or VM.db.inventory.lastScan == 0 then
            VM.db.inventory.lastScan = serverTime
            VM.db.inventory.lastScanTime = serverTime
            VM.db.inventory.lastScanBy = pName
            VM.db.inventory.scannedBy = pName
        end
    end
end

function Scanner:ScanLogs()
    local numTabs = GB_API.GetNumTabs()
    local addedCount = 0
    local now = ServerNow()
    local isOfficer = VM:IsOfficer()
    local officerItemPool = BuildAccountedOfficerItemPool(now)
    local snapshots = {}
    local bookable = {}
    local minLogTs, maxLogTs = nil, nil

    for tab = 1, numTabs do
        local numTx = GB_API.GetNumTransactions(tab)
        local rule = VM:GetTabRule(tab)
        local isFFA = (rule.mode == "FREE")
        local snap = {}

        -- Oldest to newest, every line (moves included: the mirror needs the whole sequence)
        local order = OldestFirst(numTx, function(j)
            local r = { GB_API.GetTransaction(tab, j) }
            return AgeSeconds(r[7], r[8], r[9], r[10])
        end)
        for _, i in ipairs(order) do
            local txType, name, itemLink, count, tab1, tab2, year, month, day, hour = GB_API.GetTransaction(tab, i)
            if name and name:find("%[") and not (itemLink and itemLink:find("%[")) then
                local temp = name
                name = itemLink
                itemLink = temp
            end
            -- Not known to the game yet ("Unknown"): booked unattributed, named once a later read shows it
            if IsUnknownName(name) then name = nil end
            local typeStr = tostring(txType or ""):lower()
            local isDeposit = (typeStr:find("deposit") or typeStr == "1") and true or false
            local isRawWithdraw = (typeStr:find("withdraw") or typeStr == "2" or typeStr:find("take")) and true or false
            local cleanLink = itemLink or "[Unknown Item]"
            local itemID = tonumber(cleanLink and cleanLink:match("item:(%d+)")) or 0
            local extractedName = cleanLink:match("%[(.-)%]") or cleanLink:gsub("^%[", ""):gsub("%]$", "")
            count = tonumber(count) or 1
            local computedTimestamp = TimeFromAge(now, numTx, i, year, month, day, hour)
            local kind = isDeposit and "D" or (isRawWithdraw and "W") or (typeStr:find("move") and "V") or "O"
            local line = { k = BankLog:ItemKey(kind, name, itemID, extractedName, count), t = computedTimestamp }

            if isDeposit or isRawWithdraw then
                local normName = VM:CanonicalActor(name)
                if not minLogTs or computedTimestamp < minLogTs then minLogTs = computedTimestamp end
                if not maxLogTs or computedTimestamp > maxLogTs then maxLogTs = computedTimestamp end
                local txDir = isDeposit and "IN" or "OUT"
                local itemKey = VM:NormalizeItemKey(itemID, cleanLink, extractedName)
                line.entry = {
                    tab = tab,
                    rule = rule,
                    txDir = txDir,
                    isDeposit = isDeposit,
                    normName = normName,
                    itemID = itemID,
                    itemKey = itemKey,
                    cleanLink = cleanLink,
                    itemName = extractedName,
                    count = count,
                    computedTimestamp = computedTimestamp,
                    matchKey = string.format("ITEM:%s:%s:%s:%d", txDir, normName, itemKey, count),
                    seq = #bookable + 1,
                    isFFA = isFFA
                }
                table.insert(bookable, line.entry)
            end
            table.insert(snap, line)
        end
        snapshots[tab] = snap
    end

    -- Older Ledger entries per line: only consulted when a log matches nothing in the mirror yet
    local timedByKey, otherCountByKey = CollectLedgerCoverage(false, minLogTs, maxLogTs, now)
    MarkCoveredLogLines(bookable, timedByKey, otherCountByKey, now)

    -- What the bank's contents say changed since the last scan (settles runs of identical lines)
    local residual = BankLog:ItemResidual()
    local newMoves = {}
    for tab = 1, numTabs do
        local snap = snapshots[tab]
        local stream = "T" .. tab
        local newLines, recorded = BankLog:Ingest(stream, snap, now, function(i)
            local e = snap[i].entry
            return (e == nil) or e.covered
        end, residual)
        for _, nl in ipairs(newLines) do
            local item, n = BankLog:LineMovement(nl.rec)
            if item and n ~= 0 then newMoves[item] = (newMoves[item] or 0) + n end
        end
        for _, nl in ipairs(newLines) do
            local entry = snap[nl.i].entry
            if entry then
                local tx = BookItemLine(entry, nl.id, isOfficer, officerItemPool)
                if tx then
                    nl.rec.x, nl.rec.s = tx.id, "new"
                    addedCount = addedCount + 1
                end
            else
                nl.rec.s = "ign"
            end
        end
        BankLog:Share(recorded)
        BankLog:Reconcile(stream)
    end
    BankLog:AfterItemScan(newMoves)

    if addedCount > 0 then
        NoteScanned()
        if VM.UI then VM.UI:RefreshAll() end
    end
    return addedCount
end

function Scanner:ScanMoneyLogs()
    if GetGuildBankMoney and GetGuildBankMoney() < 0 then
        return 0
    end

    local numMoneyTx = GB_API.GetNumMoneyTransactions()
    local addedCount = 0
    local snap, bookable = {}, {}
    local minLogTs, maxLogTs = nil, nil
    local now = ServerNow()
    local isOfficer = VM:IsOfficer()
    local officerGoldPool = BuildAccountedOfficerGoldPool(now)

    local order = OldestFirst(numMoneyTx, function(j)
        local r = { GB_API.GetMoneyTransaction(j) }
        return AgeSeconds(r[4], r[5], r[6], r[7])
    end)
    for _, i in ipairs(order) do
        local txType, name, amount, year, month, day, hour = GB_API.GetMoneyTransaction(i)
        if IsUnknownName(name) then name = nil end
        local typeStr = tostring(txType or ""):lower()
        local copper = tonumber(amount) or 0
        local computedTimestamp = TimeFromAge(now, numMoneyTx, i, year, month, day, hour)
        local normName = (name and name ~= "") and VM:CanonicalActor(name) or "UNATTRIBUTED"
        local isTabBuy = (typeStr:find("buytab") ~= nil) or (typeStr:find("fortab") ~= nil)
        local isRepair = typeStr:find("repair") ~= nil
        local isDeposit = (not isTabBuy and not isRepair) and (typeStr:find("deposit") or typeStr == "1") and true or false
        local isWithdraw = (not isTabBuy and not isRepair) and (typeStr:find("withdraw") or typeStr == "2") and true or false
        -- A tab bought with the bank's gold logs both "withdrawForTab" (the gold leaving the bank: F)
        -- and "buyTab" (the purchase itself: B, no movement of the bank's gold)
        local kind = (typeStr:find("fortab") and "F") or (isTabBuy and "B") or (isRepair and "R")
            or (isDeposit and "D") or (isWithdraw and "W") or "O"
        local line = { k = BankLog:MoneyKey(kind, name, copper), t = computedTimestamp }

        if copper > 0 and (isDeposit or isWithdraw or isTabBuy) then
            local txDir = (isDeposit and "IN") or "OUT"
            line.entry = {
                index = i,
                txDir = txDir,
                isDeposit = isDeposit,
                isWithdraw = isWithdraw,
                isTabBuy = isTabBuy,
                normName = normName,
                copper = copper,
                computedTimestamp = computedTimestamp,
                matchKey = string.format("GOLD:%s:%s:%d", txDir, normName, copper),
                seq = #bookable + 1
            }
            if not isTabBuy then
                if not minLogTs or computedTimestamp < minLogTs then minLogTs = computedTimestamp end
                if not maxLogTs or computedTimestamp > maxLogTs then maxLogTs = computedTimestamp end
                table.insert(bookable, line.entry)
            end
        end
        table.insert(snap, line)
    end

    local timedByKey, otherCountByKey = CollectLedgerCoverage(true, minLogTs, maxLogTs, now)
    MarkCoveredLogLines(bookable, timedByKey, otherCountByKey, now)

    local currentGold = GetGuildBankMoney and GetGuildBankMoney()
    local newLines, recorded = BankLog:Ingest("M", snap, now, function(i)
        local e = snap[i].entry
        if not e then return true end
        if e.isTabBuy then return false end   -- tab purchases are deduplicated by RecordTabPurchase
        return e.covered
    end, BankLog:GoldResidual(currentGold))
    BankLog:AfterGoldScan(currentGold)

    for _, nl in ipairs(newLines) do
        local entry = snap[nl.i].entry
        local tx = nil
        if not entry then
            nl.rec.s = "ign"
        elseif entry.isTabBuy then
            if VM.Ledger and VM.Ledger.RecordTabPurchase then
                tx = VM:WithTxId(nl.id, function()
                    return VM.Ledger:RecordTabPurchase(entry.copper, entry.normName, entry.computedTimestamp)
                end)
            end
        elseif entry.isDeposit then
            -- Member CoD/Trade payments were already credited to the member at delivery.
            -- The officer's later deposit of that gold is a TRANSFER (not a personal donation).
            local held = (VM.Ledger and VM.Ledger.GetHeldCash) and VM.Ledger:GetHeldCash(entry.normName) or 0
            local transferPart = math.min(held, entry.copper)
            if transferPart > 0 and VM.Ledger.RecordTransferDeposit then
                tx = VM:WithTxId(nl.id, function()
                    return VM.Ledger:RecordTransferDeposit(entry.normName, entry.copper, transferPart, entry.computedTimestamp)
                end)
                if IsSameActor(entry.normName, VM:GetPlayerName()) then
                    VM:Print(string.format("Deposit of %s booked as transfer of collected member payments (%s)%s.",
                        VM:FormatMoney(entry.copper), VM:FormatMoney(transferPart),
                        (entry.copper > transferPart) and (", remainder " .. VM:FormatMoney(entry.copper - transferPart) .. " as your donation") or ""))
                end
            else
                tx = VM:WithTxId(nl.id, function()
                    return VM.Ledger:RecordGoldDeposit(entry.normName, entry.copper, "BANK_MONEY_LOG", entry.normName, entry.normName, entry.computedTimestamp)
                end)
            end
            if tx then
                tx.isFFA = false
                tx.timestamp = entry.computedTimestamp
            end
            if transferPart <= 0 and IsSameActor(entry.normName, VM:GetPlayerName()) and isOfficer then
                VM:Print(string.format("Gold deposit of %s recorded. Use 'Reassign' in the Ledger if this was paid by another member.",
                    VM:FormatMoney(entry.copper)))
            end
        else
            local matchedGoldReq = nil
            if isOfficer and VM.Fulfillment and VM.Fulfillment.FindMatchingApprovedRequest then
                matchedGoldReq = VM.Fulfillment:FindMatchingApprovedRequest(entry.normName, nil, nil, nil, entry.copper)
            end
            if matchedGoldReq then
                tx = VM:WithTxId(nl.id, function()
                    if matchedGoldReq.priceMode == "NEED_PAYOUT" then
                        -- Guild Needs payout: charged to the member who was paid (not a guild expense)
                        return VM.Ledger:RecordNeedPayout(matchedGoldReq, entry.normName, entry.computedTimestamp)
                    end
                    return VM.Ledger:RecordGoldWithdrawal("GUILD", entry.copper, "GOLD_REQUEST", entry.computedTimestamp, entry.normName, "GUILD", matchedGoldReq.reason, matchedGoldReq.guildCategory or "RAID")
                end)
                if tx then
                    tx.isFFA = false
                    tx.timestamp = entry.computedTimestamp
                    tx.fulfillmentId = matchedGoldReq.id
                end
                VM.Fulfillment:CompleteRequest(matchedGoldReq.id, {
                    skipLedger = true,
                    completedBy = entry.normName,
                    completedAt = entry.computedTimestamp,
                    method = "BANK"
                })
            elseif ConsumeAccountedOfficerGold(officerGoldPool, entry.normName, entry.copper) then
                -- Already accounted for by an officer's PREPARED or FULFILLED gold request
            else
                tx = VM:WithTxId(nl.id, function()
                    return VM.Ledger:RecordGoldWithdrawal(entry.normName, entry.copper, "BANK_MONEY_LOG", entry.computedTimestamp, entry.normName, entry.normName)
                end)
                if tx then
                    tx.isFFA = false
                    tx.timestamp = entry.computedTimestamp
                end
            end
        end
        if tx then
            nl.rec.x, nl.rec.s = tx.id, "new"
            addedCount = addedCount + 1
        end
    end
    BankLog:Share(recorded)
    BankLog:Reconcile("M")

    if addedCount > 0 or #recorded > 0 then
        NoteScanned()
        if VM.db.inventory then
            local m = GetGuildBankMoney and GetGuildBankMoney()
            if type(m) == "number" and m >= 0 then
                local changed = (VM.db.inventory.gold ~= m)
                VM.db.inventory.gold = m
                lastObservedBankMoney = m
                -- Gold-only update: never re-broadcast the whole inventory for a money log change
                if changed and VM.Comms.BroadcastInventoryGold then
                    VM.Comms:BroadcastInventoryGold()
                end
            end
        end
        if VM.UI then VM.UI:RefreshAll() end
    end
    return addedCount
end
