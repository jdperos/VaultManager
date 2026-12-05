local _, VM = ...
VM.Comms = {}
local Comms = VM.Comms

-- Three-level send queue: control messages (REQ/HELLO/EPOCH/RULE/...) first, then ledger TX,
-- then bulk inventory (INV_*)
local MSG_QUEUE_URGENT = {} -- everything except TX and INV_*
local MSG_QUEUE = {}        -- TX (ledger sync can be hundreds of messages)
local MSG_QUEUE_LOW = {}    -- INV_META / INV_TAB / INV_ITEM / INV_GOLD
local oversizeWarned = {}

-- The game allows an addon a burst of about 10 messages and then about one per second; anything
-- above that is dropped by the client, and sustained flooding disconnects the chat server.
-- Token bucket: burst of 6, one new message per 1.1s, and a pause when the client reports throttling.
local SEND_BURST = 6
local SEND_REFILL = 1.1
local THROTTLE_BACKOFF = 3
local sendTokens = SEND_BURST
local sendBlockedUntil = 0
Comms.sendStats = { sent = 0, throttled = 0, byCmd = {}, since = 0 }

local uiRefreshNeeded = false
local uiRefreshTimer = 0
local uiRefreshFirstAt = 0
-- Refresh the UI once the incoming stream pauses (1.5s), but at least every 5s during a long sync
local UI_REFRESH_DEBOUNCE = 1.5
local UI_REFRESH_MAX_WAIT = 5

local ZONE_HELLO_INTERVAL = 900 -- 15 min cooldown on regular zone/instance loading screens
local MANUAL_SYNC_COOLDOWN = 10

Comms.lastHelloSentAt = 0
Comms.lastManualSyncAt = 0
Comms.lastDataReceivedAt = 0
Comms.isSyncingUntil = 0
Comms.peerHasNewerData = false
Comms.peerNewerSetAt = 0
local helloTimerPending = false

local pendingHelloSync = nil
local recentPeerBroadcasts = {
    invScan = 0, invAt = 0,
    reqTs = 0, reqAt = 0,
    mainTs = 0, mainAt = 0,
    ruleTs = 0, ruleAt = 0,
    txTs = 0, txAt = 0,
}

local PROTECTED_TX_SOURCES = {
    MANUAL = true,
    MANUAL_GOLD = true,
    MANUAL_ASSIGN = true,
    MANUAL_ASSIGN_PAYMENT = true,
    REQUEST = true,
    GOLD_REQUEST = true,
    RETURN = true,
    COMPACTED = true,
    WRITE_OFF = true,
    TAB_PURCHASE = true,
    GUILD_EXPENSE = true,
    PAYMENT = true,
    DEBT_WRITEOFF = true,
    REFUND = true,
    NEED_PAYOUT = true,
}

local function EscapeStr(s)
    return tostring(s or ""):gsub("%%", "%%25"):gsub("|", "%%7C"):gsub("\n", "%%0A"):gsub("\r", "")
end

local function UnescapeStr(s)
    return tostring(s or ""):gsub("%%0A", "\n"):gsub("%%7C", "|"):gsub("%%25", "%%")
end

local function GetMaxPayloadLen()
    local guildName = GetGuildInfo("player") or ""
    local suffixLen = 1 + #EscapeStr(guildName)
    return math.max(100, 254 - suffixLen)
end

local function ResolveReceivedItemLink(itemID, itemLink, itemName)
    if itemLink and itemLink ~= "" then
        return itemLink
    end
    local numID = tonumber(itemID)
    if numID and numID > 0 and GetItemInfo then
        local _, realLink = GetItemInfo(numID)
        if realLink and realLink ~= "" then
            return realLink
        end
    end
    if itemName and itemName ~= "" then
        return itemName
    end
    return nil
end

local function ScheduleUIRefresh()
    local nowGT = GetTime and GetTime() or 0
    if not uiRefreshNeeded then
        uiRefreshFirstAt = nowGT
    end
    uiRefreshNeeded = true
    -- Trailing debounce, capped so a long sync still refreshes now and then
    local waited = nowGT - uiRefreshFirstAt
    uiRefreshTimer = math.max(0, math.min(UI_REFRESH_DEBOUNCE, UI_REFRESH_MAX_WAIT - waited))
end

Comms.EscapeStr = function(s) return (EscapeStr(s)) end
Comms.UnescapeStr = function(s) return (UnescapeStr(s)) end
Comms.ScheduleUIRefresh = function() ScheduleUIRefresh() end

local function MarkDataReceived()
    local nowGT = GetTime and GetTime() or 0
    Comms.lastDataReceivedAt = time()
    Comms.peerHasNewerData = false
    Comms.isSyncingUntil = math.max(Comms.isSyncingUntil or 0, nowGT + 1.5)
    if C_Timer and C_Timer.After then
        C_Timer.After(1.7, function()
            if VM.UI and VM.UI.UpdateScanStatusButton then
                VM.UI:UpdateScanStatusButton()
            end
        end)
    end
end

local function ScheduleHelloWithDelay(delaySec)
    if helloTimerPending then return end
    helloTimerPending = true
    local function RunHello()
        helloTimerPending = false
        if IsInGuild() and not VM.isUnguilded then
            Comms:SendHello()
        end
    end
    if C_Timer and C_Timer.After then
        C_Timer.After(delaySec, RunHello)
    else
        RunHello()
    end
end

function Comms:GetMaxTimestamp(tbl, field)
    local maxTs = 0
    for _, v in pairs(tbl or {}) do
        local ts = (type(v) == "table" and v[field]) or 0
        if ts > maxTs then maxTs = ts end
    end
    return maxTs
end

function Comms:GetRulesMaxTimestamp(tbl)
    local maxTs = (VM.db and type(VM.db.officerRanks) == "table" and tonumber(VM.db.officerRanks.updatedAt)) or 0
    for _, key in ipairs({ "tabRenames", "tabAliases" }) do
        for _, v in pairs((VM.db and VM.db[key]) or {}) do
            if type(v) == "table" and (tonumber(v.at) or 0) > maxTs then maxTs = tonumber(v.at) end
        end
    end
    for _, v in pairs(tbl or {}) do
        if type(v) == "table" and not v.tampered then
            local ts = v.updatedAt or 0
            if ts > maxTs then maxTs = ts end
        end
    end
    return maxTs
end

function Comms:RequestManualSync()
    if VM.isUnguilded or not IsInGuild() then
        return false, 0
    end
    local nowGT = GetTime and GetTime() or 0
    local elapsed = nowGT - (self.lastManualSyncAt or 0)
    if self.lastManualSyncAt > 0 and elapsed < MANUAL_SYNC_COOLDOWN then
        return false, math.ceil(MANUAL_SYNC_COOLDOWN - elapsed)
    end

    self.lastManualSyncAt = nowGT
    self.isSyncingUntil = nowGT + 4.0
    self:SendHello()
    if VM.UI and VM.UI.UpdateScanStatusButton then
        VM.UI:UpdateScanStatusButton()
    end
    if C_Timer and C_Timer.After then
        C_Timer.After(4.2, function()
            if VM.UI and VM.UI.UpdateScanStatusButton then
                VM.UI:UpdateScanStatusButton()
            end
        end)
    end
    return true, 0
end

-- Members seen with Vault Manager in the last 3 hours, and those whose sync protocol is older than ours
-- (they cannot read all of our data and should update)
-- Members with Vault Manager seen in the last 3 hours (from HELLO and VER), with their version and
-- how their data compared to ours when they last reported it.
-- versionState: "older" / "newer" / "same"; dataState: "reset" (missed a guild reset), "behind",
-- "ahead" (they have something we do not), "current".
function Comms:GetPeerStatusList()
    local list = {}
    local cutoff = time() - 3 * 3600
    local myVer = VM:GetAddonVersion()
    local myEpoch = (VM.db and VM.db.dbEpoch) or 1
    local myInv = (VM.db and VM.db.inventory and VM.db.inventory.lastScan) or 0
    local myReq = self:GetMaxTimestamp(VM.db and VM.db.requests, "updatedAt")
    local myTx = self:GetMaxTimestamp(VM.db and VM.db.ledger, "updatedAt")
    local myLatest = math.max(myInv, myReq, myTx)
    for name, info in pairs(Comms.peerVersions or {}) do
        if (info.at or 0) >= cutoff then
            local vs = "same"
            local cmp = (info.addon and info.addon ~= "") and VM:CompareVersions(info.addon, myVer) or 0
            if (tonumber(info.proto) or 0) < (VM.VERSION or 0) or cmp < 0 then
                vs = "older"
            elseif (tonumber(info.proto) or 0) > (VM.VERSION or 0) or cmp > 0 then
                vs = "newer"
            end
            local ds = "current"
            if (info.epoch or myEpoch) < myEpoch then
                ds = "reset"
            elseif info.txTs then
                local behind = (info.txTs < myTx) or ((info.reqTs or myReq) < myReq) or ((info.invTs or myInv) < myInv)
                local ahead = (info.txTs > myTx) or ((info.reqTs or 0) > myReq) or ((info.invTs or 0) > myInv)
                ds = behind and "behind" or (ahead and "ahead" or "current")
                -- They reported before our latest change: not behind yet, just not confirmed
                if ds == "behind" and (info.at or 0) <= myLatest + 5 then ds = "pending" end
            end
            list[#list + 1] = { name = name, addon = info.addon, build = info.build, proto = info.proto,
                at = info.at, epoch = info.epoch, versionState = vs, dataState = ds }
        end
    end
    table.sort(list, function(a, b) return a.name < b.name end)
    return list
end

function Comms:GetPeerCompatibility()
    local list = self:GetPeerStatusList()
    local outdated = {}
    for _, p in ipairs(list) do
        if p.versionState == "older" then table.insert(outdated, p.name) end
    end
    return #list, outdated
end

local function RememberPeer(sender, fields)
    Comms.peerVersions = Comms.peerVersions or {}
    local p = Comms.peerVersions[sender] or {}
    for k, v in pairs(fields) do p[k] = v end
    p.at = time()
    Comms.peerVersions[sender] = p
    -- Members & Versions updates while it is open
    if VM.UI and VM.UI.RefreshSyncStatus then VM.UI:RefreshSyncStatus() end
end

-- Answer a peer's HELLO with our version (once per peer per 10 min, random delay so a login does
-- not trigger a burst). VER never triggers data syncing; older clients ignore it.
local verReplied = {}
local function ScheduleVersionReply(sender)
    local nowGT = GetTime and GetTime() or 0
    if verReplied[sender] and (nowGT - verReplied[sender]) < 60 then return end
    verReplied[sender] = nowGT
    if C_Timer and C_Timer.After then
        C_Timer.After(2 + math.random() * 10, function() Comms:SendVersion() end)
    end
end

function Comms:SendVersion()
    if VM.isUnguilded or not VM.db or not IsInGuild() then return end
    local nowGT = GetTime and GetTime() or 0
    -- Several peers logging in close together share one reply
    if (nowGT - (self.lastVersionSentAt or -100)) < 10 then return end
    self.lastVersionSentAt = nowGT
    self:SendRaw(string.format("VER|%d|%d|%s|%s|%d|%d|%d",
        VM.VERSION, VM.db.dbEpoch or 1, EscapeStr(VM:GetAddonVersion()), EscapeStr(VM.BUILD and (VM.BUILD:match("^(%S+)") or "") or ""),
        math.floor((VM.db.inventory and VM.db.inventory.lastScan) or 0),
        math.floor(self:GetMaxTimestamp(VM.db.requests, "updatedAt") or 0),
        math.floor(self:GetLedgerSyncTs() or 0)))
end

function Comms:GetSyncButtonStatus()
    if VM.isUnguilded then
        return "NO_GUILD", "No Guild", { 0.35, 0.35, 0.35, 1 }, "Join a guild to sync vault data."
    end
    if VM.BankScanner and VM.BankScanner.scanState == "SCANNING" then
        return "SCANNING", "Scanning...", { 0.70, 0.55, 0.10, 1 }, "Scanning Guild Bank tabs and logs..."
    end

    local nowGT = GetTime and GetTime() or 0
    if nowGT < (self.isSyncingUntil or 0) then
        return "SYNCING", "Syncing...", { 0.70, 0.55, 0.10, 1 }, "Checking online guild members for newer data..."
    end

    -- Expire stale peer-newer hint after 30s if the peer went offline
    if self.peerHasNewerData and (nowGT - (self.peerNewerSetAt or 0)) > 30 then
        self.peerHasNewerData = false
    end

    local lastScan = (VM.db and VM.db.inventory and VM.db.inventory.lastScan) or 0
    if lastScan == 0 then
        return "NEED_SYNC", "Request Sync", { 0.15, 0.50, 0.80, 1 }, "No local bank data. Click to request guild sync from online members."
    end

    if self.peerHasNewerData then
        return "NEED_SYNC", "Sync Data", { 0.15, 0.50, 0.80, 1 }, "An online guild member has newer data. Click to sync."
    end

    local lastRxStr = (self.lastDataReceivedAt and self.lastDataReceivedAt > 0)
        and ("Last guild update: " .. date("%H:%M", self.lastDataReceivedAt))
        or "Up to date with online peers"
    return "SYNCED", "Data Synced", { 0.18, 0.55, 0.28, 1 }, lastRxStr .. "\nClick to check online members for updates."
end

function Comms:Init()
    local f = CreateFrame("Frame")
    f:RegisterEvent("CHAT_MSG_ADDON")
    f:RegisterEvent("PLAYER_ENTERING_WORLD")

    f:SetScript("OnEvent", function(_, event, arg1, arg2, arg3, arg4)
        if event == "CHAT_MSG_ADDON" then
            local prefix, msg, channel, sender = arg1, arg2, arg3, arg4
            if prefix == VM.PREFIX and channel == "GUILD" then
                self:OnMessageReceived(msg, VM:NormalizeName(sender))
            end
        elseif event == "PLAYER_ENTERING_WORLD" then
            local isInitialLogin, isReloadingUi = arg1, arg2
            local emptyCache = (not VM.db or not VM.db.inventory or (VM.db.inventory.lastScan or 0) == 0)
            if isInitialLogin or isReloadingUi or emptyCache then
                -- Randomized 3-8s delay on login/reload to prevent guild-wide spikes
                ScheduleHelloWithDelay(3 + (math.random() * 5))
            else
                -- Regular zone/instance loading screens: only sync if 15+ min elapsed
                local now = time()
                if (now - (self.lastHelloSentAt or 0)) >= ZONE_HELLO_INTERVAL then
                    ScheduleHelloWithDelay(4 + (math.random() * 8))
                end
            end
        end
    end)

    f:SetScript("OnUpdate", function(_, elapsed)
        if uiRefreshNeeded then
            uiRefreshTimer = uiRefreshTimer - elapsed
            if uiRefreshTimer <= 0 then
                uiRefreshNeeded = false
                if VM.UI and VM.UI.RefreshAll then
                    VM.UI:RefreshAll()
                end
            end
        end

        sendTokens = math.min(SEND_BURST, sendTokens + elapsed / SEND_REFILL)
        local nowGT = GetTime and GetTime() or 0
        if sendTokens >= 1 and nowGT >= sendBlockedUntil
            and (#MSG_QUEUE_URGENT > 0 or #MSG_QUEUE > 0 or #MSG_QUEUE_LOW > 0) then
            local queue = (#MSG_QUEUE_URGENT > 0 and MSG_QUEUE_URGENT) or (#MSG_QUEUE > 0 and MSG_QUEUE) or MSG_QUEUE_LOW
            local payload = table.remove(queue, 1)
            if IsInGuild() then
                local result
                if C_ChatInfo and C_ChatInfo.SendAddonMessage then
                    result = C_ChatInfo.SendAddonMessage(VM.PREFIX, payload, "GUILD")
                elseif SendAddonMessage then
                    result = SendAddonMessage(VM.PREFIX, payload, "GUILD")
                end
                -- Newer clients return Enum.SendAddonMessageResult (0 = success, 3/8 = throttled),
                -- older ones a boolean or nothing
                local throttled = (result == 3 or result == 8 or result == false)
                if throttled then
                    table.insert(queue, 1, payload)
                    sendBlockedUntil = nowGT + THROTTLE_BACKOFF
                    sendTokens = 0
                    Comms.sendStats.throttled = Comms.sendStats.throttled + 1
                else
                    sendTokens = sendTokens - 1
                    local st = Comms.sendStats
                    if st.since == 0 then st.since = time() end
                    st.sent = st.sent + 1
                    local cmd = payload:match("^([%u_]+)") or "?"
                    st.byCmd[cmd] = (st.byCmd[cmd] or 0) + 1
                end
            end
        end
    end)
end

local function QueueFor(payload)
    if payload:sub(1, 4) == "INV_" then return MSG_QUEUE_LOW end
    if payload:sub(1, 3) == "TX|" or payload:sub(1, 5) == "NEED|" or payload:sub(1, 7) == "NOFFER|" then return MSG_QUEUE end
    return MSG_QUEUE_URGENT
end

function Comms:GetQueueSizes()
    return #MSG_QUEUE_URGENT + #MSG_QUEUE, #MSG_QUEUE_LOW
end

function Comms:SendRaw(payload)
    if VM.isUnguilded then return false end
    local guildName = GetGuildInfo("player") or ""
    if guildName == "" then return false end
    local fullPayload = payload .. "|" .. EscapeStr(guildName)
    if #fullPayload > 255 then
        local cmd = tostring(payload):match("^([%u_]+)") or "?"
        VM:LogDebug(string.format("Comms:SendRaw skipped oversized payload (%d bytes): %s", #fullPayload, tostring(payload):sub(1, 32)))
        if not oversizeWarned[cmd] then
            oversizeWarned[cmd] = true
            VM:Print(string.format("|cffffaa00A %s sync message was too long to send (%d bytes) and was skipped. Type /vm debug for details.|r", cmd, #fullPayload))
        end
        return false
    end
    local queue = QueueFor(payload)
    -- A newer version of the same transaction/request replaces the queued one (no stale double sends)
    local key = payload:match("^(TX|[^|]+)|") or payload:match("^(REQ|[^|]+)|")
        or payload:match("^(NEED|[^|]+)|") or payload:match("^(NOFFER|[^|]+)|")
    for i, existing in ipairs(queue) do
        if existing == fullPayload then return true end
        if key and existing:sub(1, #key + 1) == key .. "|" then
            queue[i] = fullPayload
            return true
        end
    end
    table.insert(queue, fullPayload)
    return true
end

-- Who approved the current data epoch. A Guild Master can vouch for it themselves when the name was
-- never stored on this client (receivers only accept an epoch approved by the Guild Master).
function Comms:GetEpochApprover()
    local by = VM.db and VM.db.epochApprovedBy
    if by and by ~= "" then return by end
    if not (VM.db and (VM.db.dbEpoch or 1) > 1) then return nil end
    -- Resets made before the approver was stored (all characters of an account share this data):
    -- the current Guild Master vouches for the epoch. Receivers still verify the name is rank 0.
    local gm
    if VM:IsGuildMaster() then
        gm = VM:CanonicalActor(VM:GetPlayerName())
    elseif VM:IsAdmin() then
        gm = VM:GetGuildMasterName()
    end
    if gm and gm ~= "" then
        VM.db.epochApprovedBy = gm
        return gm
    end
    return nil
end

function Comms:BroadcastEpoch()
    self:SendRaw(string.format("EPOCH|%d|%s|%d", VM.db.dbEpoch or 1, EscapeStr(self:GetEpochApprover() or ""), math.floor(tonumber(VM.db.epochAt) or 0)))
end

-- After re-sending a reset, ask for status again once peers may answer (they reply to the same
-- sender at most once a minute), so Members & Versions shows who caught up
function Comms:ScheduleStatusRecheck()
    if self.statusRecheckPending or not (C_Timer and C_Timer.After) then return end
    self.statusRecheckPending = true
    C_Timer.After(65, function()
        Comms.statusRecheckPending = nil
        Comms:SendHello()
    end)
end

function Comms:BroadcastResetRequest()
    local r = VM:GetPendingReset()
    if not r then return end
    self:SendRaw(string.format("RESETREQ|%s|%s|%d", EscapeStr(r.id), EscapeStr(r.by or ""), math.floor(tonumber(r.at) or 0)))
end

function Comms:BroadcastResetDecline(id)
    self:SendRaw(string.format("RESETDECLINE|%s", EscapeStr(id or "")))
end

function Comms:SendHello()
    if VM.isUnguilded or not IsInGuild() then return end
    self.lastHelloSentAt = time()
    local epoch = VM.db.dbEpoch or 1
    local invTs = (VM.db.inventory and VM.db.inventory.lastScan) or 0
    local reqTs = self:GetMaxTimestamp(VM.db.requests, "updatedAt")
    local mainTs = self:GetMaxTimestamp(VM.db.mains, "updatedAt")
    local ruleTs = self:GetRulesMaxTimestamp(VM.db.tabRules)
    local txTs = self:GetLedgerSyncTs()
    local addonVer = VM:GetAddonVersion()
    local build = VM.BUILD and (VM.BUILD:match("^(%S+)") or "") or ""
    local needTs = (VM.Needs and VM.Needs.GetMaxTimestamp) and VM.Needs.GetMaxTimestamp() or 0
    self:SendRaw(string.format("HELLO|%d|%d|%d|%d|%d|%d|%d|%s|%s|%d",
        VM.VERSION, epoch, invTs, reqTs, mainTs, ruleTs, txTs, EscapeStr(addonVer), EscapeStr(build), needTs))
end

-- Peers' data epochs (from HELLO); messages from clients still on an older epoch are ignored so
-- wiped data can never be pushed back after a guild-wide reset
local peerEpochs = {}
Comms.maxSeenEpoch = 0     -- highest data epoch seen from any peer (incl. old 1.4.x resets)
local lastEpochRelayAt = 0
local lastResetRelayAt = 0

-- Only called for verified EPOCH messages (admin sender, Guild Master approval)
local function CheckAndAdoptEpoch(peerEpoch, approvedBy, approvedAt)
    if peerEpoch and peerEpoch > (VM.db.dbEpoch or 1) then
        VM.db.dbEpoch = peerEpoch
        VM:WipeGuildData()
        VM.db.epochApprovedBy = approvedBy
        VM.db.epochAt = approvedAt
        VM:Print(string.format("|cffffaa00Guild-wide reset by %s (epoch %d). Local data cleared; it is rebuilt from the Guild Bank logs.|r",
            approvedBy or "the Guild Master", peerEpoch))
        if VM.Minimap and VM.Minimap.UpdateBadge then VM.Minimap:UpdateBadge() end
        ScheduleUIRefresh()
        return true
    end
    return false
end

local function ExecutePendingHelloSync()
    local req = pendingHelloSync
    pendingHelloSync = nil
    if not req or VM.isUnguilded or not VM.db then return end

    local nowGT = GetTime and GetTime() or 0
    local SUPPRESS_WINDOW = 10

    local myInvTs = (VM.db.inventory and VM.db.inventory.lastScan) or 0
    if myInvTs > req.invTs then
        local peerCovered = (recentPeerBroadcasts.invScan >= myInvTs) and ((nowGT - recentPeerBroadcasts.invAt) < SUPPRESS_WINDOW)
        if not peerCovered then
            Comms:BroadcastInventory()
        end
    end

    local myReqTs = Comms:GetMaxTimestamp(VM.db.requests, "updatedAt")
    if myReqTs > req.reqTs then
        local peerCovered = (recentPeerBroadcasts.reqTs >= myReqTs) and ((nowGT - recentPeerBroadcasts.reqAt) < SUPPRESS_WINDOW)
        if not peerCovered then
            local cutoff = time() - (30 * 86400)
            for _, r in pairs(VM.db.requests or {}) do
                local rUpd = r.updatedAt or r.createdAt or 0
                local isActive = (r.status == "PENDING" or r.status == "APPROVED" or r.status == "PREPARED")
                if rUpd > req.reqTs and (isActive or rUpd > cutoff) then
                    Comms:BroadcastRequest(r)
                end
            end
        end
    end

    local myMainTs = Comms:GetMaxTimestamp(VM.db.mains, "updatedAt")
    if myMainTs > req.mainTs then
        local peerCovered = (recentPeerBroadcasts.mainTs >= myMainTs) and ((nowGT - recentPeerBroadcasts.mainAt) < SUPPRESS_WINDOW)
        if not peerCovered then
            Comms:BroadcastMains(req.mainTs)
        end
    end

    local myRuleTs = Comms:GetRulesMaxTimestamp(VM.db.tabRules)
    if myRuleTs > req.ruleTs then
        local peerCovered = (recentPeerBroadcasts.ruleTs >= myRuleTs) and ((nowGT - recentPeerBroadcasts.ruleAt) < SUPPRESS_WINDOW)
        if not peerCovered then
            Comms:BroadcastTabRules(req.ruleTs)
        end
    end

    local myTxTs = Comms:GetLedgerSyncTs()
    if myTxTs > req.txTs then
        local peerCovered = (recentPeerBroadcasts.txTs >= myTxTs) and ((nowGT - recentPeerBroadcasts.txAt) < SUPPRESS_WINDOW)
        if not peerCovered then
            Comms:BroadcastLedgerSync(req.txTs)
        end
    end
end

function Comms:ScheduleHelloResponse(peerInvTs, peerReqTs, peerMainTs, peerRuleTs, peerTxTs)
    if pendingHelloSync then
        pendingHelloSync.invTs = math.min(pendingHelloSync.invTs, peerInvTs)
        pendingHelloSync.reqTs = math.min(pendingHelloSync.reqTs, peerReqTs)
        pendingHelloSync.mainTs = math.min(pendingHelloSync.mainTs, peerMainTs)
        pendingHelloSync.ruleTs = math.min(pendingHelloSync.ruleTs, peerRuleTs)
        pendingHelloSync.txTs = math.min(pendingHelloSync.txTs, peerTxTs)
        return
    end

    pendingHelloSync = {
        invTs = peerInvTs,
        reqTs = peerReqTs,
        mainTs = peerMainTs,
        ruleTs = peerRuleTs,
        txTs = peerTxTs,
    }

    local delay
    if VM:IsOfficer() then
        delay = 0.4 + (math.random() * 1.1)
    else
        delay = 1.5 + (math.random() * 2.0)
    end

    if C_Timer and C_Timer.After then
        C_Timer.After(delay, ExecutePendingHelloSync)
    else
        ExecutePendingHelloSync()
    end
end

function Comms:OnMessageReceived(msg, sender)
    if sender == VM:GetPlayerName() then return end
    -- Our own messages echo back with the full two-word name while UnitName gives only the first word
    if sender and sender:find(" ") and VM:CanonicalActor(sender) == VM:CanonicalActor(VM:GetPlayerName()) then return end
    if VM.isUnguilded then return end

    local parts = { strsplit("|", msg) }
    if #parts < 2 then return end
    local incomingGuild = UnescapeStr(parts[#parts])
    local playerGuild = GetGuildInfo("player") or ""
    if not playerGuild or playerGuild == "" or incomingGuild ~= playerGuild then
        return -- Drop mismatched payloads silently
    end
    table.remove(parts, #parts)

    local cmd = parts[1]
    local fromOfficer = VM:IsOfficerName(sender)
    local nowGT = GetTime and GetTime() or 0

    if cmd == "VER" then
        -- A member still on an older data epoch missed a guild reset: admins re-announce it
        local verEpoch = tonumber(parts[3]) or 1
        if verEpoch < (VM.db.dbEpoch or 1) and VM:IsAdmin() then
            if not self:GetEpochApprover() then
                VM:LogDebug("Cannot re-send the guild reset: no Guild Master approval stored on this client")
            elseif (GetTime() - lastEpochRelayAt) > 60 then
                lastEpochRelayAt = GetTime()
                self:BroadcastEpoch()
                VM:Print(string.format("%s missed the guild reset: re-sent it (epoch %d).", sender, VM.db.dbEpoch or 1))
                self:ScheduleStatusRecheck()
            end
        end
        RememberPeer(sender, {
            proto = tonumber(parts[2]) or 0,
            epoch = tonumber(parts[3]) or 1,
            addon = UnescapeStr(parts[4] or ""),
            build = (parts[5] and parts[5] ~= "") and UnescapeStr(parts[5]) or nil,
            invTs = tonumber(parts[6]) or 0,
            reqTs = tonumber(parts[7]) or 0,
            txTs = tonumber(parts[8]) or 0,
        })
        local peerVer = UnescapeStr(parts[4] or "")
        if peerVer ~= "" and VM:IsNewerVersion(peerVer, VM:GetAddonVersion()) then
            VM.newerVersionAvailable = true
        end
        ScheduleUIRefresh()
        return
    end

    if cmd == "EPOCH" then
        -- Accepted only from an admin-rank sender (server-verified) and approved by the Guild Master
        local peerEpoch = tonumber(parts[2]) or 1
        if peerEpoch > (Comms.maxSeenEpoch or 0) then Comms.maxSeenEpoch = peerEpoch end
        local approvedBy = UnescapeStr(parts[3] or "")
        local approvedAt = tonumber(parts[4]) or 0
        if not VM:IsAdminName(sender) then return end
        if approvedBy == "" or not VM:IsGuildMasterName(approvedBy) then return end
        peerEpochs[sender] = peerEpoch
        CheckAndAdoptEpoch(peerEpoch, approvedBy, approvedAt)
        return
    end

    if cmd == "RESETREQ" then
        local id = UnescapeStr(parts[2] or "")
        local by = UnescapeStr(parts[3] or "")
        local at = tonumber(parts[4]) or 0
        if id == "" or not VM:IsAdminName(sender) or not VM:IsAdminName(by) then return end
        if (time() - at) > VM.RESET_REQUEST_TTL then return end
        local cur = VM:GetPendingReset()
        if not cur or cur.id ~= id then
            VM.db.pendingReset = { id = id, by = by, at = at }
            if VM:IsGuildMaster() then
                if VM.UI and VM.UI.ShowResetApproval then VM.UI:ShowResetApproval(VM.db.pendingReset) end
            elseif VM:IsAdmin() then
                VM:Print(string.format("|cffffaa00%s requested a guild-wide Vault Manager reset. Waiting for the Guild Master.|r", by))
            end
            ScheduleUIRefresh()
        end
        return
    end

    if cmd == "RESETDECLINE" then
        local id = UnescapeStr(parts[2] or "")
        if not VM:IsGuildMasterName(sender) then return end
        local cur = VM:GetPendingReset()
        if cur and cur.id == id then
            VM.db.pendingReset = nil
            if VM:IsAdmin() then VM:Print("The Guild Master declined the guild-wide reset request.") end
            ScheduleUIRefresh()
        end
        return
    end

    -- Ignore data from clients that are still on an older data epoch (not reset yet)
    if peerEpochs[sender] and peerEpochs[sender] < (VM.db.dbEpoch or 1) and cmd ~= "HELLO" then
        return
    end

    if cmd == "NEED" or cmd == "NOFFER" then
        if VM.Needs then
            VM.Needs:NoteNeedTraffic()
            VM.Needs:OnMessage(cmd, parts, sender, fromOfficer)
        end
        return
    end

    if cmd == "HELLO" then
        local peerVersion = 2
        local peerEpoch = 1
        local peerInvTs, peerReqTs, peerMainTs, peerRuleTs, peerTxTs = 0, 0, 0, 0, 0
        local peerAddonVer = nil

        if #parts >= 9 then
            peerVersion = tonumber(parts[2]) or 2
            peerEpoch = tonumber(parts[3]) or 1
            peerInvTs = tonumber(parts[4]) or 0
            peerReqTs = tonumber(parts[5]) or 0
            peerMainTs = tonumber(parts[6]) or 0
            peerRuleTs = tonumber(parts[7]) or 0
            peerTxTs = tonumber(parts[8]) or 0
            peerAddonVer = UnescapeStr(parts[9])
        elseif #parts >= 8 then
            peerVersion = tonumber(parts[2]) or 2
            peerEpoch = tonumber(parts[3]) or 1
            peerInvTs = tonumber(parts[4]) or 0
            peerReqTs = tonumber(parts[5]) or 0
            peerMainTs = tonumber(parts[6]) or 0
            peerRuleTs = tonumber(parts[7]) or 0
            peerTxTs = tonumber(parts[8]) or 0
        elseif #parts >= 7 then
            peerVersion = tonumber(parts[2]) or 2
            peerInvTs = tonumber(parts[3]) or 0
            peerReqTs = tonumber(parts[4]) or 0
            peerMainTs = tonumber(parts[5]) or 0
            peerRuleTs = tonumber(parts[6]) or 0
            peerTxTs = tonumber(parts[7]) or 0
        else
            peerInvTs = tonumber(parts[2]) or 0
            peerReqTs = tonumber(parts[3]) or 0
            peerMainTs = tonumber(parts[4]) or 0
            peerRuleTs = tonumber(parts[5]) or 0
            peerTxTs = tonumber(parts[6]) or 0
        end

        peerEpochs[sender] = peerEpoch
        if peerEpoch > (Comms.maxSeenEpoch or 0) then Comms.maxSeenEpoch = peerEpoch end
        -- Remember which version each member runs and how current their data is (Settings > Members & Versions)
        RememberPeer(sender, { proto = peerVersion, addon = peerAddonVer, epoch = peerEpoch,
            build = (#parts >= 10 and parts[10] ~= "") and UnescapeStr(parts[10]) or nil,
            invTs = peerInvTs, reqTs = peerReqTs, txTs = peerTxTs })
        ScheduleVersionReply(sender)
        local myEpoch = VM.db.dbEpoch or 1
        -- Guild Needs (1.6.0+ peers send their newest need/offer time as field 11)
        if #parts >= 11 and peerEpoch == myEpoch and VM.Needs then
            VM.Needs:OnPeerHello(tonumber(parts[11]) or 0)
        end
        if peerEpoch < myEpoch then
            -- Peer missed a reset: admins re-announce the GM-approved epoch so it can catch up
            if VM:IsAdmin() and self:GetEpochApprover() and (GetTime() - lastEpochRelayAt) > 60 then
                lastEpochRelayAt = GetTime()
                self:BroadcastEpoch()
                VM:Print(string.format("%s missed the guild reset: re-sent it (epoch %d).", sender, VM.db.dbEpoch or 1))
                self:ScheduleStatusRecheck()
            end
            return
        end
        if peerEpoch > myEpoch then
            -- A newer epoch is only adopted from a verified EPOCH message; don't sync old data to them
            return
        end
        -- Guild Master came online: re-announce a pending reset request so they can approve it
        if VM:GetPendingReset() and VM:IsAdmin() and VM:IsGuildMasterName(sender) and (GetTime() - lastResetRelayAt) > 60 then
            lastResetRelayAt = GetTime()
            self:BroadcastResetRequest()
        end

        local hasNewerAddon = peerAddonVer and (peerAddonVer ~= "") and VM:IsNewerVersion(peerAddonVer, VM:GetAddonVersion())
        local hasNewerProto = (peerVersion > VM.VERSION)

        if hasNewerAddon or hasNewerProto then
            VM.newerVersionAvailable = true
            local prefs = VM.db and VM.db.uiPrefs
            local notifyEnabled = (prefs == nil or prefs.notifyNewerVersion ~= false)
            if notifyEnabled and not Comms.notifiedNewVersion then
                Comms.notifiedNewVersion = true
                local displayVer = (peerAddonVer and peerAddonVer ~= "") and ("v" .. peerAddonVer) or ("protocol v" .. peerVersion)
                print(string.format("|cff00ccff[Vault Manager]|r A newer version of Vault Manager (%s) is available on CurseForge. Please update your addon!", displayVer))
            end
            ScheduleUIRefresh()
        end

        local myInvTs = (VM.db.inventory and VM.db.inventory.lastScan) or 0
        local myReqTs = self:GetMaxTimestamp(VM.db.requests, "updatedAt")
        local myMainTs = self:GetMaxTimestamp(VM.db.mains, "updatedAt")
        local myRuleTs = self:GetRulesMaxTimestamp(VM.db.tabRules)
        local myTxTs = self:GetLedgerSyncTs()

        local iHaveNewer =
            (myInvTs > peerInvTs)
            or (myReqTs > peerReqTs)
            or (myMainTs > peerMainTs)
            or (myRuleTs > peerRuleTs)
            or (myTxTs > peerTxTs)

        if iHaveNewer then
            self:ScheduleHelloResponse(peerInvTs, peerReqTs, peerMainTs, peerRuleTs, peerTxTs)
        end

        -- If the peer has newer data than us, automatically send our HELLO back (throttled) so they push the delta
        local peerHasNewer =
            (peerInvTs > myInvTs)
            or (peerReqTs > myReqTs)
            or (peerMainTs > myMainTs)
            or (peerRuleTs > myRuleTs)
            or (peerTxTs > myTxTs)

        if peerHasNewer then
            self.peerHasNewerData = true
            self.peerNewerSetAt = nowGT
            if (time() - (self.lastHelloSentAt or 0)) >= 30 then
                ScheduleHelloWithDelay(1.5 + (math.random() * 2.5))
            end
            ScheduleUIRefresh()
        end

    elseif cmd == "INV_META" then
        local scanTime = tonumber(parts[2]) or 0
        local scannedBy = UnescapeStr(parts[3])
        local gold = tonumber(parts[4]) or 0
        local numTabs = tonumber(parts[5]) or 0
        if scanTime == 0 then return end

        if scanTime >= recentPeerBroadcasts.invScan then
            recentPeerBroadcasts.invScan = scanTime
            recentPeerBroadcasts.invAt = nowGT
        end

        local prevLastScan = (VM.db.inventory and VM.db.inventory.lastScan) or 0
        if scanTime < prevLastScan then return end

        local nowServer = (GetServerTime and GetServerTime()) or time()
        if scanTime > nowServer + 60 then
            scanTime = nowServer
        end

        if scanTime > prevLastScan then
            VM.db.inventory.lastScan = scanTime
            VM.db.inventory.lastScanTime = scanTime
            VM.db.inventory.lastScanBy = scannedBy
            VM.db.inventory.scannedBy = scannedBy
            VM.db.inventory.lastSyncedFrom = sender
            VM.db.inventory.gold = gold
            if numTabs > 0 then VM.db.inventory.numTabs = numTabs end
            VM.db.inventory.tabs = {}
            VM.db.vault = VM.db.inventory
            if VM.db.scanMetadata then
                VM.db.scanMetadata.lastScan = scanTime
                VM.db.scanMetadata.lastScanTime = scanTime
                VM.db.scanMetadata.lastScanBy = scannedBy
                VM.db.scanMetadata.scannedBy = scannedBy
            end
        elseif scanTime == prevLastScan then
            VM.db.inventory.lastSyncedFrom = sender
            if gold > 0 then VM.db.inventory.gold = gold end
            if numTabs > 0 and (not VM.db.inventory.numTabs or VM.db.inventory.numTabs == 0) then
                VM.db.inventory.numTabs = numTabs
            end
        end
        if VM.BankScanner then
            VM.BankScanner.scanState = "COMPLETE"
        end
        MarkDataReceived()
        ScheduleUIRefresh()

    elseif cmd == "INV_GOLD" then
        -- Gold-only inventory update for the same scan snapshot (no tab wipe)
        local scanTime = tonumber(parts[2]) or 0
        local gold = tonumber(parts[3]) or 0
        if scanTime > 0 and scanTime == (VM.db.inventory.lastScan or 0) and gold >= 0 then
            VM.db.inventory.gold = gold
            MarkDataReceived()
            ScheduleUIRefresh()
        end

    elseif cmd == "INV_DELTA" then
        local base = tonumber(parts[2]) or 0
        local newTs = tonumber(parts[3]) or 0
        local scanBy = UnescapeStr(parts[4] or "")
        local gold = tonumber(parts[5]) or 0
        local tabIdx = tonumber(parts[6]) or 0
        local keyStr = UnescapeStr(parts[7] or "")
        local count = tonumber(parts[8]) or 0
        local inv = VM.db.inventory
        if not inv or base == 0 or newTs == 0 then return end
        if newTs >= recentPeerBroadcasts.invScan then
            recentPeerBroadcasts.invScan = newTs
            recentPeerBroadcasts.invAt = nowGT
        end
        if inv.lastScan == base then
            inv.lastScan, inv.lastScanTime = newTs, newTs
            inv.lastScanBy, inv.scannedBy = scanBy, scanBy
            inv.lastSyncedFrom = sender
            inv.deltaBase = base
            if gold > 0 then inv.gold = gold end
        elseif not (inv.lastScan == newTs and inv.deltaBase == base) then
            -- Built on a snapshot this client does not have: wait for the full snapshot via HELLO sync
            if newTs > (inv.lastScan or 0) then
                self.peerHasNewerData = true
                self.peerNewerSetAt = nowGT
            end
            return
        end
        if tabIdx > 0 and keyStr ~= "" then
            inv.tabs = inv.tabs or {}
            local tab = inv.tabs[tabIdx]
            if not tab then
                tab = { name = "Tab " .. tabIdx, isPurchased = true, items = {} }
                inv.tabs[tabIdx] = tab
            end
            tab.items = tab.items or {}
            local key = tonumber(keyStr) or keyStr
            if count <= 0 then
                tab.items[key] = nil
            else
                local itemID = tonumber(keyStr) or 0
                local it = tab.items[key]
                if not it then
                    local link = ResolveReceivedItemLink(itemID, "", UnescapeStr(parts[9] or ""))
                    it = { itemID = itemID, link = link, itemLink = link }
                    tab.items[key] = it
                end
                it.count = count
                local nm = UnescapeStr(parts[9] or "")
                if nm ~= "" then it.name = nm end
                local icon = UnescapeStr(parts[10] or "")
                if icon ~= "" then it.icon = icon end
                local ah = tonumber(parts[11]) or 0
                if ah > 0 then it.ahPrice = ah end
                local iType = UnescapeStr(parts[12] or "")
                if iType ~= "" and iType ~= "Other" and not it.itemType then it.itemType = iType end
                local eq = UnescapeStr(parts[13] or "")
                if eq ~= "" and not it.equipSlot then it.equipSlot = eq end
            end
        end
        MarkDataReceived()
        ScheduleUIRefresh()

    elseif cmd == "INV_TAB" then
        local scanTime = tonumber(parts[2]) or 0
        local tabIdx = tonumber(parts[3])
        local tabName = UnescapeStr(parts[4])
        local tabIcon = UnescapeStr(parts[5])
        local isPurchasedNum = tonumber(parts[6])
        local isPurchased = (isPurchasedNum == nil) or (isPurchasedNum == 1)
        if tabName == "Not purchased" then isPurchased = false end
        if VM.db.inventory.lastScan == 0 then return end
        if scanTime < (VM.db.inventory.lastScan or 0) then return end
        if tabIdx then
            local localTab = VM.db.inventory.tabs[tabIdx]
            if localTab and localTab.items and next(localTab.items) and (not isPurchased or tabName == "Not purchased") then
                local hasUnaccountedItems = false
                for _, lItem in pairs(localTab.items) do
                    local foundOut = false
                    for _, tx in pairs(VM.db.ledger) do
                        if not tx.deleted and tx.type == "OUT" and (tx.tab or 1) == tabIdx then
                            local txItemKey = (tx.itemID and tx.itemID > 0) and tostring(tx.itemID) or tostring(tx.itemLink or tx.itemName or "")
                            local lItemKey = (lItem.itemID and lItem.itemID > 0) and tostring(lItem.itemID) or tostring(lItem.link or lItem.name or "")
                            if txItemKey == lItemKey and math.abs((tx.timestamp or 0) - scanTime) <= 86400 then
                                foundOut = true
                                break
                            end
                        end
                    end
                    if not foundOut then
                        hasUnaccountedItems = true
                        break
                    end
                end
                if hasUnaccountedItems then
                    return
                end
            end
            VM.db.inventory.tabs[tabIdx] = VM.db.inventory.tabs[tabIdx] or { items = {} }
            VM.db.inventory.tabs[tabIdx].name = tabName
            VM.db.inventory.tabs[tabIdx].icon = tabIcon
            VM.db.inventory.tabs[tabIdx].isPurchased = isPurchased
            if not isPurchased then
                VM.db.inventory.tabs[tabIdx].items = {}
            end
            MarkDataReceived()
            ScheduleUIRefresh()
        end

    elseif cmd == "INV_ITEM" then
        local scanTime = tonumber(parts[2]) or 0
        local tabIdx = tonumber(parts[3])
        local itemID = tonumber(parts[4])
        local count = tonumber(parts[5])
        local itemName = UnescapeStr(parts[6])
        local rawItemLink = UnescapeStr(parts[7])
        local icon = UnescapeStr(parts[8])
        local ahPrice = tonumber(parts[9]) or 0
        local itemType = (#parts >= 10) and UnescapeStr(parts[10]) or ""
        local equipSlot = (#parts >= 11) and UnescapeStr(parts[11]) or ""
        if VM.db.inventory.lastScan == 0 then return end
        if scanTime < (VM.db.inventory.lastScan or 0) then return end
        if not tabIdx then return end

        local resolvedLink = ResolveReceivedItemLink(itemID, rawItemLink, itemName)
        local key = (itemID and itemID ~= 0) and itemID or itemName
        VM.db.inventory.tabs[tabIdx] = VM.db.inventory.tabs[tabIdx] or { name = "Tab " .. tabIdx, isPurchased = true, items = {} }
        -- "Other" is a fallback for missing item data on the sender, not a real item type
        local syncItemType = (itemType ~= "" and itemType ~= "Other") and itemType or nil
        local syncEquipSlot = (equipSlot ~= "") and equipSlot or nil
        if (not syncItemType or not syncEquipSlot) and GetItemInfo then
            local lookup = (rawItemLink ~= "") and rawItemLink or (itemID and itemID ~= 0 and itemID)
            if lookup then
                local r1, r2, r3, r4, r5, r6, r7, r8, r9 = GetItemInfo(lookup)
                if not syncItemType then
                    if type(r5) == "string" and not tonumber(r5) then
                        syncItemType = r5
                    elseif type(r6) == "string" and not tonumber(r6) then
                        syncItemType = r6
                    end
                end
                if not syncEquipSlot then
                    if type(r8) == "string" and r8:find("^INVTYPE_") then
                        syncEquipSlot = r8
                    elseif type(r9) == "string" and r9:find("^INVTYPE_") then
                        syncEquipSlot = r9
                    end
                end
            end
        end
        VM.db.inventory.tabs[tabIdx].items[key] = {
            itemID = itemID or 0,
            count = count,
            name = itemName,
            link = resolvedLink,
            itemLink = resolvedLink,
            icon = icon,
            ahPrice = ahPrice,
            itemType = syncItemType,
            equipSlot = syncEquipSlot
        }
        MarkDataReceived()
        ScheduleUIRefresh()

    elseif cmd == "REQ" then
        local approvedAt = (#parts >= 17) and (tonumber(parts[17]) or 0) or 0
        local completedAt = (#parts >= 18) and (tonumber(parts[18]) or 0) or 0
        local quotedTotalPrice = (#parts >= 19 and parts[19] ~= "") and tonumber(parts[19]) or nil
        local isGoldRequest = (#parts >= 20) and (tonumber(parts[20]) == 1) or false
        local reason = (#parts >= 21) and UnescapeStr(parts[21]) or ""
        local completedMethod = (#parts >= 22) and UnescapeStr(parts[22]) or ""
       local preparedBy = (#parts >= 23) and UnescapeStr(parts[23]) or ""
        local preparedAt = (#parts >= 24) and (tonumber(parts[24]) or 0) or 0
        local guildCategory = nil
        if #parts >= 25 and parts[25] ~= "" then
            local rawCat = UnescapeStr(parts[25])
            guildCategory = (VM.Ledger and VM.Ledger.NormalizeGuildCategory) and VM.Ledger:NormalizeGuildCategory(rawCat) or rawCat
        end
        local deliveryPref = (#parts >= 26 and parts[26] ~= "") and UnescapeStr(parts[26]) or nil

        local rawItemID = UnescapeStr(parts[4])
        local parsedItemID = isGoldRequest and 0 or (tonumber(rawItemID) or rawItemID)
        local itemName = UnescapeStr(parts[15])
        local rawItemLink = UnescapeStr(parts[16])
        local resolvedLink = isGoldRequest and "GOLD" or ResolveReceivedItemLink(parsedItemID, rawItemLink, itemName)

        local req = {
            id = UnescapeStr(parts[2]),
            requester = UnescapeStr(parts[3]),
            isGoldRequest = isGoldRequest,
            guildCategory = guildCategory,
            itemID = parsedItemID,
            count = tonumber(parts[5]) or 1,
            tab = tonumber(parts[6]) or 0,
            status = UnescapeStr(parts[7]),
            createdAt = tonumber(parts[8]) or 0,
            updatedAt = tonumber(parts[9]) or 0,
            approvedBy = UnescapeStr(parts[10]),
            approvedAt = approvedAt,
            preparedBy = preparedBy,
            preparedAt = preparedAt,
            fulfilledBy = UnescapeStr(parts[11]),
            completedAt = completedAt,
            completedMethod = completedMethod,
            quotedUnitPrice = tonumber(parts[12]) or 0,
            quotedTotalPrice = quotedTotalPrice,
            priceMode = UnescapeStr(parts[13]),
            pricePercent = tonumber(parts[14]) or 0,
            itemName = itemName,
            itemLink = resolvedLink,
            reason = reason,
            deliveryPref = deliveryPref,
        }
        if req.isGoldRequest then
            req.itemLink = "GOLD"
            req.goldAmount = req.quotedTotalPrice or req.quotedUnitPrice or 0
        end

        -- Requests created before the last guild-wide reset are obsolete: never bring them back
        local resetAt = tonumber(VM.db.epochAt) or 0
        if resetAt > 0 and req.createdAt > 0 and req.createdAt < resetAt then
            return
        end

        if req.updatedAt >= recentPeerBroadcasts.reqTs then
            recentPeerBroadcasts.reqTs = req.updatedAt
            recentPeerBroadcasts.reqAt = nowGT
        end

        local existing = VM.db.requests[req.id]
        if not fromOfficer then
            -- Members may create their own PENDING requests and cancel their own PENDING/APPROVED ones
            local isOwn = VM:IsSameCharacter(req.requester, sender)
            local isNewOwn = (not existing) and req.status == "PENDING" and isOwn
            local isOwnCancel = existing and isOwn and VM:IsSameCharacter(existing.requester, sender)
                and (existing.status == "PENDING" or existing.status == "APPROVED")
                and req.status == "REJECTED" and req.completedMethod == "CANCELLED"
                and not (VM.Fulfillment and VM.Fulfillment:GetActiveClaim(existing))
            if not isNewOwn and not isOwnCancel then return end
        end
        -- Withdraw claims (APPROVED + preparedBy) racing in the same second: lowest name wins everywhere
        local tieWin = existing and req.updatedAt == (existing.updatedAt or 0)
            and req.status == "APPROVED" and existing.status == "APPROVED"
            and (req.preparedBy or "") ~= "" and (existing.preparedBy or "") ~= ""
            and req.preparedBy < existing.preparedBy
        if not existing or req.updatedAt > (existing.updatedAt or 0) or tieWin then
            VM.db.requests[req.id] = req
            if VM.Delivery and VM.Delivery.OnRequestUpdated then
                VM.Delivery:OnRequestUpdated(existing, req)
            end
            if VM:IsOfficer() and req.status == "PENDING" and not existing then
                if req.isGoldRequest then
                    VM:Print(string.format("New gold request from |cffffff00%s|r: %s (%s)",
                        req.requester, VM:FormatMoney(req.goldAmount or 0), req.reason or "Guild expense"))
                else
                    VM:Print(string.format("New request from |cffffff00%s|r: %dx %s",
                        req.requester, req.count, req.itemLink or req.itemName))
                end
            end
            if VM.Minimap and VM.Minimap.UpdateBadge then VM.Minimap:UpdateBadge() end
            MarkDataReceived()
            ScheduleUIRefresh()
        end

    elseif cmd == "TABREN" then
        -- Rename suggestions come from officers; newest wins
        if not fromOfficer then return end
        local i = tonumber(parts[2])
        local at = tonumber(parts[5]) or 0
        if not i then return end
        VM.db.tabRenames = VM.db.tabRenames or {}
        local cur = VM.db.tabRenames[i]
        if not cur or at > (tonumber(cur.at) or 0) then
            VM.db.tabRenames[i] = { name = UnescapeStr(parts[3] or ""), by = UnescapeStr(parts[4] or ""), at = at }
            ScheduleUIRefresh()
        end
        return

    elseif cmd == "TABALIAS" then
        -- Approved names come only from the Guild Master / officer rank
        if not VM:IsAdminName(sender) then return end
        local i = tonumber(parts[2])
        local at = tonumber(parts[5]) or 0
        if not i then return end
        VM.db.tabAliases = VM.db.tabAliases or {}
        local cur = VM.db.tabAliases[i]
        if not cur or at > (tonumber(cur.at) or 0) then
            VM.db.tabAliases[i] = { name = UnescapeStr(parts[3] or ""), base = UnescapeStr(parts[4] or ""), at = at, by = UnescapeStr(parts[6] or "") }
            ScheduleUIRefresh()
        end
        return

    elseif cmd == "RULE" then
        local tabIdx = tonumber(parts[2])
        local mode = UnescapeStr(parts[3])
        local pct = tonumber(parts[4]) or 50
        local updatedAt = tonumber(parts[5]) or 0
        local updatedBy = (#parts >= 6) and UnescapeStr(parts[6]) or sender
        local sig = (#parts >= 7) and UnescapeStr(parts[7]) or ""

        if not tabIdx then return end

        if updatedAt >= recentPeerBroadcasts.ruleTs then
            recentPeerBroadcasts.ruleTs = updatedAt
            recentPeerBroadcasts.ruleAt = nowGT
        end

        local cleanBy = updatedBy:match("^[^-]+") or updatedBy
        cleanBy = VM:NormalizeName(cleanBy)

        if cleanBy == "System(TamperReset)" or not VM:IsAdminName(cleanBy) then
            return
        end

        VM:UpdateRosterCache()
        local normBy = VM:NormalizeName(updatedBy)
        if VM.db.rosterCache and next(VM.db.rosterCache) then
            local rKey = VM:ResolveNameKey(VM.db.rosterCache, normBy)
            local rankIdx = rKey and VM.db.rosterCache[rKey] or nil
            if rankIdx ~= nil and not VM:IsAdminRank(rankIdx) then
                return
            end
        end

        local ruleData = {
            mode = mode,
            percent = pct,
            updatedAt = updatedAt,
            updatedBy = updatedBy
        }
        local guildName = incomingGuild or GetGuildInfo("player") or ""
        local expectedSig = VM:ComputeRuleSignature(guildName, tabIdx, ruleData)
        if sig == "" or sig ~= expectedSig then
            return
        end
        ruleData.sig = sig
        ruleData.tampered = nil

        local existing = VM.db.tabRules[tabIdx]
        if existing and (existing.updatedAt or 0) >= updatedAt then
            return
        end

        VM.db.tabRules[tabIdx] = ruleData
        MarkDataReceived()
        ScheduleUIRefresh()

    elseif cmd == "ORANKS" then
        -- Guild-wide officer rank set; only accepted from an admin rank (Guild Master / officer rank)
        if not VM:IsAdminName(sender) then return end
        local csv = UnescapeStr(parts[2] or "")
        local updatedAt = tonumber(parts[3]) or 0
        local updatedBy = UnescapeStr(parts[4] or sender)
        if updatedAt >= recentPeerBroadcasts.ruleTs then
            recentPeerBroadcasts.ruleTs = updatedAt
            recentPeerBroadcasts.ruleAt = nowGT
        end
        local existing = VM.db.officerRanks
        if type(existing) == "table" and (tonumber(existing.updatedAt) or 0) >= updatedAt then return end
        local ranks = {}
        for idx in csv:gmatch("%d+") do
            local n = tonumber(idx)
            if n and n > 0 then ranks[n] = true end
        end
        VM.db.officerRanks = { ranks = ranks, updatedAt = updatedAt, updatedBy = updatedBy }
        VM:ValidateTabRules()
        MarkDataReceived()
        ScheduleUIRefresh()

    elseif cmd == "MAIN" then
        if not fromOfficer then return end
        local alt = UnescapeStr(parts[2])
        local main = UnescapeStr(parts[3])
        local updatedAt = tonumber(parts[4]) or 0

        if updatedAt >= recentPeerBroadcasts.mainTs then
            recentPeerBroadcasts.mainTs = updatedAt
            recentPeerBroadcasts.mainAt = nowGT
        end

        local existing = VM.db.mains[alt]
        local existingTs = (type(existing) == "table" and existing.updatedAt) or 0
        if alt ~= "" and updatedAt > existingTs then
            VM.db.mains[alt] = { main = main, updatedAt = updatedAt }
            MarkDataReceived()
            ScheduleUIRefresh()
        end

    elseif cmd == "BLOG" then
        -- A line of another client's bank log mirror (BLOG|stream|anchor|pos|time|state|entry|recorded|key)
        if not VM.BankLog then return end
        local recAt = tonumber(parts[8]) or 0
        if recAt >= recentPeerBroadcasts.txTs then
            recentPeerBroadcasts.txTs = recAt
            recentPeerBroadcasts.txAt = nowGT
        end
        VM.BankLog:ReceiveLine(UnescapeStr(parts[2] or ""), UnescapeStr(parts[3] or ""), tonumber(parts[4]),
            tonumber(parts[5]) or 0, UnescapeStr(parts[6] or ""), UnescapeStr(parts[7] or ""), recAt, UnescapeStr(parts[9] or ""))
        MarkDataReceived()

    elseif cmd == "TX" then
        local isNewFormat = (#parts >= 15)
        local rawType = UnescapeStr(parts[3])
        if rawType == "SUMMARY" then return end

        local player = VM:NormalizeName(UnescapeStr(parts[4]))
        local itemID = tonumber(parts[5]) or 0
        local count = tonumber(parts[6]) or 1
        local copper = tonumber(parts[7]) or 0
        local charged = tonumber(parts[8]) or 0
        local timestamp = tonumber(parts[9]) or 0
        local officer = UnescapeStr(parts[10])
        local source = UnescapeStr(parts[11])
        local itemName = UnescapeStr(parts[12])
        local rawItemLink = UnescapeStr(parts[13])
        local stateFlag = isNewFormat and (tonumber(parts[14]) or 0) or 0
        local deleted = (stateFlag == 1)
        local voided = (stateFlag == 2)
        local noAutoPair = (stateFlag == 3)
        local pairId = (#parts >= 25 and parts[25] ~= "") and UnescapeStr(parts[25]) or nil
        local fulfillmentId = (#parts >= 26 and parts[26] ~= "") and UnescapeStr(parts[26]) or nil
        local updatedAt = tonumber(isNewFormat and parts[15] or parts[14]) or timestamp or 0
        local rawSender = (#parts >= 16 and parts[16] ~= "") and VM:NormalizeName(UnescapeStr(parts[16])) or player
        local attributedTo = (#parts >= 17 and parts[17] ~= "") and VM:NormalizeName(UnescapeStr(parts[17])) or player
        local chargedTotalPrice = (#parts >= 18 and parts[18] ~= "") and tonumber(parts[18]) or nil
        local note = (#parts >= 19) and UnescapeStr(parts[19]) or ""
        local priceMode = (#parts >= 20 and parts[20] ~= "") and UnescapeStr(parts[20]) or nil
        local pricePercent = (#parts >= 21 and parts[21] ~= "") and tonumber(parts[21]) or nil
        local tab = (#parts >= 22 and parts[22] ~= "") and tonumber(parts[22]) or nil
        local txId = UnescapeStr(parts[2])

        if updatedAt >= recentPeerBroadcasts.txTs then
            recentPeerBroadcasts.txTs = updatedAt
            recentPeerBroadcasts.txAt = nowGT
        end

        if copper == 0 and charged > 0 and (rawItemLink == "GOLD" or rawType:find("GOLD")) then
            copper = charged
        end

        local isGold = (rawItemLink == "GOLD" or rawItemLink:find("GOLD"))
            or (itemID == 0 and (copper > 0 or rawType:find("GOLD") or txId:find("^GOLD") or source:find("GOLD") or source == "BANK_MONEY_LOG" or source == "MANUAL_ASSIGN_PAYMENT" or source == "GOLD_REQUEST" or source == "TAB_PURCHASE" or source == "GUILD_EXPENSE"))
            or (txId:find("^GOLD_"))
            or (rawType:find("GOLD"))

        local txType = rawType
        local itemLink = rawItemLink
        if isGold then
            itemID = 0
            itemLink = "GOLD"
            if rawType:find("OUT") or txId:find("^GOLD_OUT") or source:find("OUT") or source == "GOLD_REQUEST" or source == "TAB_PURCHASE" or source == "GUILD_EXPENSE" or source == "WRITE_OFF" then
                txType = "OUT"
                if itemName == "" or itemName == "Gold Deposit" then itemName = "Gold Withdrawal" end
            else
                txType = "IN"
                if itemName == "" or itemName == "Gold Withdrawal" then itemName = "Gold Deposit" end
            end
        elseif rawType == "GOLD_IN" or (itemID == 0 and rawType == "IN" and (source == "BANK_MONEY_LOG" or rawItemLink == "GOLD")) then
            txType = "IN"
            itemLink = "GOLD"
            isGold = true
        elseif rawType == "GOLD_OUT" or (itemID == 0 and rawType == "OUT" and (source == "BANK_MONEY_LOG" or rawItemLink == "GOLD")) then
            txType = "OUT"
            itemLink = "GOLD"
            isGold = true
        else
            itemLink = ResolveReceivedItemLink(itemID, rawItemLink, itemName)
        end

        local isFFA = nil
        if #parts >= 23 and parts[23] ~= "" then
            isFFA = (tonumber(parts[23]) == 1)
        elseif isGold then
            isFFA = false
        end

        local guildCategory = nil
        if #parts >= 24 and parts[24] ~= "" then
            local rawCat = UnescapeStr(parts[24])
            guildCategory = (VM.Ledger and VM.Ledger.NormalizeGuildCategory) and VM.Ledger:NormalizeGuildCategory(rawCat) or rawCat
        end

        if (source == "GOLD_REQUEST" or source == "WRITE_OFF" or source == "GUILD_EXPENSE" or source == "PAYMENT" or source == "DEBT_WRITEOFF" or source == "REFUND" or source == "NEED_PAYOUT") and not fromOfficer then return end
        -- Only officers may delete or void ledger entries
        if (deleted or voided) and not fromOfficer then return end
        if not fromOfficer and not isGold and (source ~= "BANK_LOG" and source ~= "BANK_MONEY_LOG" and source ~= "TAB_PURCHASE" and source ~= "FFA_SCAN" and source ~= "GOLD_IN" and source ~= "GOLD_OUT" and source ~= "MANUAL_GOLD" and itemLink ~= "GOLD") then
            return
        end

        if not deleted and VM.Ledger and VM.Ledger.HasCompactedMonth and VM.Ledger:HasCompactedMonth(player, timestamp) then
            return
        end

        local tx = {
            id = txId,
            type = txType,
            player = player,
            itemID = itemID,
            count = count,
            unitPriceAtTime = copper,
            chargedUnitPrice = charged,
            chargedTotalPrice = chargedTotalPrice,
            priceMode = priceMode,
            pricePercent = pricePercent,
            tab = tab,
            note = note,
            guildCategory = guildCategory,
            timestamp = timestamp,
            officer = officer,
            source = source,
            itemName = itemName,
            itemLink = itemLink,
            deleted = deleted,
            updatedAt = updatedAt,
            rawSender = rawSender,
            attributedTo = attributedTo,
            isFFA = isFFA,
            voided = voided or nil,
            pairId = voided and pairId or nil,
            noAutoPair = (noAutoPair and fromOfficer) or nil,
            fulfillmentId = fulfillmentId,
            isManual = (source == "MANUAL_GOLD" or source == "MANUAL" or source == "MANUAL_ASSIGN" or source == "GUILD_EXPENSE")
        }
        local existing = VM.db.ledger[tx.id]

        -- A copy merged earlier keeps mapping to the same entry when it is sent again
        local aliases = VM.db.txAliases
        if not existing and aliases and aliases[txId] then
            existing = VM.db.ledger[aliases[txId]]
            if existing then
                tx.id = existing.id
            else
                aliases[txId] = nil
            end
        end

        -- Two clients that import the same bank log line create two ids. Map a copy onto the
        -- existing entry for that line: same match key, recorded by a different client (one client
        -- never imports a line twice, so its identical entries are separate lines, e.g. four
        -- 20x Silk Cloth withdrawals), stamped within an hour for log imports (VM:LogCopyTolerance),
        -- and each existing entry absorbs at most one copy per client (closest in time wins).
        -- Tombstones are valid matches too: a peer's re-import of a deleted line maps onto it.
        -- Entries of bank log lines (VM:IsLineTxId) have the same id on every client: two different
        -- line ids are two different lines and are never merged with each other.
        local incomingIsLine = VM:IsLineTxId(txId)
        if not existing and not PROTECTED_TX_SOURCES[source or ""] then
            local txKey = VM:GetTxMatchKey(tx)
            local txScanner = VM:TxScannerKey(tx)
            local txAction = VM:NormalizeAction(tx.type)
            local best, bestGap = nil, nil
            for _, exTx in pairs(VM.db.ledger) do
                if not exTx.dupOf and not PROTECTED_TX_SOURCES[exTx.source or ""]
                    and not (incomingIsLine and VM:IsLineTxId(exTx.id))
                    and VM:NormalizeAction(exTx.type) == txAction
                    and not VM:AbsorbedFrom(exTx.absorbed, tx)
                    and not VM:SameScanner(exTx, tx)
                    and VM:GetTxMatchKey(exTx) == txKey then
                    local gap = math.abs((exTx.timestamp or 0) - (tx.timestamp or 0))
                    if gap <= VM:LogCopyTolerance(exTx, tx) and (not bestGap or gap < bestGap) then
                        best, bestGap = exTx, gap
                    end
                end
            end
            if best then
                existing = best
                tx.id = best.id
                best.absorbed = best.absorbed or {}
                best.absorbed[txScanner] = true
                VM.db.txAliases = VM.db.txAliases or {}
                VM.db.txAliases[txId] = best.id
                if (best.timestamp or 0) > 0 and ((tx.timestamp or 0) == 0 or best.timestamp < tx.timestamp) then
                    tx.timestamp = best.timestamp
                end
            end
        end

        -- Also deduplicate TAB_PURCHASE by copper amount within 48h across clients
        if not existing and source == "TAB_PURCHASE" then
            local txCopper = (tx.unitPriceAtTime or 0) * (tx.count or 1)
            for _, exTx in pairs(VM.db.ledger) do
                if not exTx.deleted and exTx.source == "TAB_PURCHASE" then
                    local exCopper = (exTx.unitPriceAtTime or 0) * (exTx.count or 1)
                    if exCopper == txCopper and math.abs((exTx.timestamp or 0) - (tx.timestamp or 0)) <= 172800 then
                        existing = exTx
                        tx.id = exTx.id
                        if (exTx.timestamp or 0) > 0 and ((tx.timestamp or 0) == 0 or exTx.timestamp < tx.timestamp) then
                            tx.timestamp = exTx.timestamp
                        end
                        break
                    end
                end
            end
        end

        if existing and existing.unitPriceAtTime and existing.unitPriceAtTime > 0 and (tx.itemLink == "GOLD" or tx.itemID == 0) then
            tx.unitPriceAtTime = existing.unitPriceAtTime
        end
        -- A tombstone always wins against a re-import of the same bank-log line under a different id
        if existing and existing.deleted and not tx.deleted and existing.id ~= txId then
            return
        end
        if tx.id ~= "" and (not existing or tx.updatedAt > (existing.updatedAt or existing.timestamp or 0)) then
            -- Local bookkeeping of merged copies survives the update
            if existing and existing.absorbed then tx.absorbed = existing.absorbed end
            VM.db.ledger[tx.id] = tx
            -- A copy of a bank log line known under two numberings stays hidden (BankLog:Reconcile)
            if VM.BankLog and VM.BankLog.ApplyLineDup then VM.BankLog:ApplyLineDup(tx) end
            -- ... also when its line is already claimed by another entry (it arrived after the merge)
            if VM.BankLog and VM.BankLog.CheckLineEntry then VM.BankLog:CheckLineEntry(tx, true) end
            if VM.Ledger and VM.Ledger.InvalidateRequestIndex then VM.Ledger:InvalidateRequestIndex() end
            MarkDataReceived()
            ScheduleUIRefresh()
        end
    end
end

function Comms:BroadcastInventoryGold()
    local inv = VM.db.inventory
    if not inv or not inv.lastScan or inv.lastScan == 0 then return end
    self:SendRaw(string.format("INV_GOLD|%d|%d", math.floor(inv.lastScan), math.floor(tonumber(inv.gold) or 0)))
end

-- Peers seen in the last 3 hours all understand INV_DELTA (protocol 8+)
function Comms:PeersSupportDelta()
    local cutoff = time() - 3 * 3600
    for _, info in pairs(Comms.peerVersions or {}) do
        if (info.at or 0) >= cutoff and (tonumber(info.proto) or 0) < 8 then return false end
    end
    return true
end

local DELTA_MAX_CHANGES = 20

-- Only the items that changed since the previous snapshot (base). Receivers that show exactly the
-- base snapshot apply it; everyone else gets the full snapshot through the normal HELLO sync.
function Comms:BroadcastInventoryDelta(delta)
    local inv = VM.db.inventory
    local scanBy = inv.lastScanBy or inv.scannedBy or UnitName("player") or ""
    local gold = math.floor(tonumber(inv.gold) or 0)
    if #delta.changes == 0 then
        self:SendRaw(string.format("INV_DELTA|%d|%d|%s|%d|0|0|0||||||", math.floor(delta.base), math.floor(inv.lastScan), EscapeStr(scanBy), gold))
        return
    end
    for _, ch in ipairs(delta.changes) do
        local it = ch.item or {}
        local itemIDNum = math.floor(tonumber(it.itemID) or 0)
        local keyStr = (itemIDNum > 0) and tostring(itemIDNum) or tostring(ch.key)
        self:SendRaw(string.format("INV_DELTA|%d|%d|%s|%d|%d|%s|%d|%s|%s|%d|%s|%s",
            math.floor(delta.base), math.floor(inv.lastScan), EscapeStr(scanBy), gold,
            tonumber(ch.tab) or 1, EscapeStr(keyStr), ch.removed and 0 or math.floor(tonumber(it.count) or 1),
            EscapeStr(it.name or ""), EscapeStr(it.icon or ""), math.floor(tonumber(it.ahPrice) or 0),
            EscapeStr(it.itemType or ""), EscapeStr(it.equipSlot or "")))
    end
end

function Comms:BroadcastInventory(delta)
    local inv = VM.db.inventory
    if not inv or not inv.lastScan or inv.lastScan == 0 then return end
    if delta and delta.base and delta.base > 0 and #delta.changes <= DELTA_MAX_CHANGES and self:PeersSupportDelta() then
        self:BroadcastInventoryDelta(delta)
        return
    end
    -- A newer snapshot supersedes any inventory messages still waiting in the queue
    if #MSG_QUEUE_LOW > 0 then
        MSG_QUEUE_LOW = {}
    end
    local maxLen = GetMaxPayloadLen()
    local scanBy = inv.lastScanBy or inv.scannedBy or UnitName("player")
    local gold = math.floor(tonumber(inv.gold) or 0)
    local numTabs = math.floor(tonumber(inv.numTabs) or 1)
    self:SendRaw(string.format("INV_META|%d|%s|%d|%d", math.floor(inv.lastScan), EscapeStr(scanBy), gold, numTabs))
    for tabIdx, tabData in pairs(inv.tabs or {}) do
        local isPurchased = (tabData.isPurchased ~= false) and 1 or 0
        self:SendRaw(string.format("INV_TAB|%d|%d|%s|%s|%d",
            math.floor(inv.lastScan), tonumber(tabIdx) or 1, EscapeStr(tabData.name), EscapeStr(tabData.icon), isPurchased))
        if isPurchased == 1 then
            for _, item in pairs(tabData.items or {}) do
                local itemIDNum = math.floor(tonumber(item.itemID) or 0)
                local function BuildInvItem(linkStr)
                    return string.format("INV_ITEM|%d|%d|%d|%d|%s|%s|%s|%d|%s|%s",
                        math.floor(inv.lastScan), tonumber(tabIdx) or 1,
                        itemIDNum, math.floor(tonumber(item.count) or 1),
                        EscapeStr(item.name), EscapeStr(linkStr), EscapeStr(item.icon),
                        math.floor(tonumber(item.ahPrice) or 0),
                        EscapeStr(item.itemType or ""), EscapeStr(item.equipSlot or ""))
                end
                local payload = BuildInvItem(item.link or "")
                if #payload > maxLen and itemIDNum > 0 then
                    payload = BuildInvItem("")
                end
                self:SendRaw(payload)
            end
        end
    end
end

function Comms:BroadcastRequest(req)
    if not req then return end
    local maxLen = GetMaxPayloadLen()
    local qTotalStr = (req.quotedTotalPrice ~= nil) and tostring(math.floor(tonumber(req.quotedTotalPrice) or 0)) or ""
    local isGoldVal = req.isGoldRequest and 1 or 0
    local numItemID = tonumber(req.itemID) or 0

    local nameStr = req.itemName or ""
    local function BuildReqPayload(linkStr, reasonStr)
        return string.format("REQ|%s|%s|%s|%d|%d|%s|%d|%d|%s|%s|%d|%s|%d|%s|%s|%d|%d|%s|%d|%s|%s|%s|%d|%s",
            EscapeStr(req.id),
            EscapeStr(req.requester),
            EscapeStr(tostring(req.itemID or 0)),
            math.floor(tonumber(req.count) or 1),
            math.floor(tonumber(req.tab) or 0),
            EscapeStr(req.status),
            math.floor(tonumber(req.createdAt) or 0),
            math.floor(tonumber(req.updatedAt) or 0),
            EscapeStr(req.approvedBy or ""),
            EscapeStr(req.fulfilledBy or ""),
            math.floor(tonumber(req.quotedUnitPrice) or 0),
            EscapeStr(req.priceMode or ""),
            math.floor(tonumber(req.pricePercent) or 0),
            EscapeStr(nameStr),
            EscapeStr(linkStr),
            math.floor(tonumber(req.approvedAt) or 0),
            math.floor(tonumber(req.completedAt) or 0),
            qTotalStr,
            isGoldVal,
            EscapeStr(reasonStr),
            EscapeStr(req.completedMethod or ""),
            EscapeStr(req.preparedBy or ""),
            math.floor(tonumber(req.preparedAt) or 0),
            EscapeStr(req.guildCategory or ""))
            .. ((req.deliveryPref and req.deliveryPref ~= "") and ("|" .. EscapeStr(req.deliveryPref)) or "")
    end

    local linkStr = req.itemLink or ""
    local reasonStr = req.reason or ""
    local payload = BuildReqPayload(linkStr, reasonStr)

    if #payload > maxLen and not req.isGoldRequest and numItemID > 0 and linkStr ~= "" then
        linkStr = ""
        payload = BuildReqPayload(linkStr, reasonStr)
    end
    while #payload > maxLen and #reasonStr > 0 do
        reasonStr = reasonStr:sub(1, math.max(0, #reasonStr - 4))
        payload = BuildReqPayload(linkStr, reasonStr)
    end
    -- Item name is recoverable from the item ID on the receiving side
    while #payload > maxLen and numItemID > 0 and #nameStr > 8 do
        nameStr = nameStr:sub(1, #nameStr - 4)
        payload = BuildReqPayload(linkStr, reasonStr)
    end

    self:SendRaw(payload)
end

function Comms:BroadcastOfficerRanks(sinceTs)
    local cfg = VM.db and VM.db.officerRanks
    if type(cfg) ~= "table" or type(cfg.ranks) ~= "table" then return end
    local minTs = tonumber(sinceTs) or 0
    if minTs > 0 and (tonumber(cfg.updatedAt) or 0) <= minTs then return end
    local idx = {}
    for r, on in pairs(cfg.ranks) do
        if on then table.insert(idx, tonumber(r)) end
    end
    table.sort(idx)
    self:SendRaw(string.format("ORANKS|%s|%d|%s", table.concat(idx, ","), math.floor(tonumber(cfg.updatedAt) or 0), EscapeStr(cfg.updatedBy or "")))
end

function Comms:BroadcastTabRename(i)
    local p = VM.db.tabRenames and VM.db.tabRenames[i]
    if not p then return end
    self:SendRaw(string.format("TABREN|%d|%s|%s|%d", i, EscapeStr(p.name or ""), EscapeStr(p.by or ""), math.floor(tonumber(p.at) or 0)))
end

function Comms:BroadcastTabAlias(i)
    local a = VM.db.tabAliases and VM.db.tabAliases[i]
    if not a then return end
    self:SendRaw(string.format("TABALIAS|%d|%s|%s|%d|%s", i, EscapeStr(a.name or ""), EscapeStr(a.base or ""),
        math.floor(tonumber(a.at) or 0), EscapeStr(a.by or "")))
end

function Comms:BroadcastTabRules(sinceTs)
    if not VM.db or not VM.db.tabRules then return end
    self:BroadcastOfficerRanks(sinceTs)
    local minTs = tonumber(sinceTs) or 0
    for i, p in pairs(VM.db.tabRenames or {}) do
        if (tonumber(p.at) or 0) > minTs then self:BroadcastTabRename(i) end
    end
    for i, a in pairs(VM.db.tabAliases or {}) do
        if (tonumber(a.at) or 0) > minTs then self:BroadcastTabAlias(i) end
    end
    local guildName = GetGuildInfo("player") or VM:GetActiveGuildKey() or ""
    for tabIdx, rule in pairs(VM.db.tabRules) do
        if rule and not rule.tampered and (minTs == 0 or (rule.updatedAt or 0) > minTs) then
            local uBy = rule.updatedBy or VM:GetPlayerName()
            local sig = rule.sig or VM:ComputeRuleSignature(guildName, tabIdx, rule)
            rule.sig = sig
            self:SendRaw(string.format("RULE|%d|%s|%d|%d|%s|%s",
                tonumber(tabIdx) or 1, EscapeStr(rule.mode), math.floor(tonumber(rule.percent) or 50),
                math.floor(tonumber(rule.updatedAt) or 0), EscapeStr(uBy), EscapeStr(sig)))
        end
    end
end

function Comms:BroadcastMains(sinceTs)
    local minTs = tonumber(sinceTs) or 0
    for alt, entry in pairs(VM.db.mains or {}) do
        local main = type(entry) == "table" and entry.main or entry
        local ts = type(entry) == "table" and entry.updatedAt or 0
        if minTs == 0 or ts > minTs then
            self:SendRaw(string.format("MAIN|%s|%s|%d", EscapeStr(alt), EscapeStr(main), math.floor(ts)))
        end
    end
end

function Comms:BroadcastTransaction(tx)
    -- Every local Ledger change is broadcast: drop derived per-request caches
    if VM.Ledger and VM.Ledger.InvalidateRequestIndex then VM.Ledger:InvalidateRequestIndex() end
    if not tx or tx.type == "SUMMARY" or tx.isDerived then return end

    local maxLen = GetMaxPayloadLen()
    -- State flag: 0 = active, 1 = deleted (tombstone), 2 = voided (Pair/Void Return),
    -- 3 = active but manually unpaired (never auto-paired again; older clients read it as active)
    local stateVal = tx.deleted and 1 or (tx.voided and 2 or (tx.noAutoPair and 3 or 0))
    local cTotalStr = (tx.chargedTotalPrice ~= nil) and tostring(math.floor(tonumber(tx.chargedTotalPrice) or 0)) or ""
    local pPctStr = (tx.pricePercent ~= nil) and tostring(math.floor(tonumber(tx.pricePercent) or 0)) or ""
    local tabStr = (tx.tab ~= nil) and tostring(math.floor(tonumber(tx.tab) or 0)) or ""
    local ffaStr = (tx.isFFA == true and "1") or (tx.isFFA == false and "0") or ""
    local guildCatStr = tostring(tx.guildCategory or "")
    local numItemID = tonumber(tx.itemID) or 0
    local player = tx.player or ""
    -- Receivers default rawSender/attributedTo to player when empty (saves bytes for two-word names)
    local rawStr = (tx.rawSender and tx.rawSender ~= player) and tx.rawSender or ""
    local attrStr = (tx.attributedTo and tx.attributedTo ~= player) and tx.attributedTo or ""

    local linkStr = tx.itemLink or ""
    local noteStr = tx.note or ""
    local nameStr = tx.itemName or ""
    local pairStr = (tx.voided and tx.pairId) or ""
    local fulfillStr = tx.fulfillmentId or ""

    local function BuildTxPayload()
        local p = string.format("TX|%s|%s|%s|%s|%d|%d|%d|%d|%s|%s|%s|%s|%d|%d|%s|%s|%s|%s|%s|%s|%s|%s|%s",
            EscapeStr(tx.id),
            EscapeStr(tx.type),
            EscapeStr(player),
            EscapeStr(tostring(tx.itemID or 0)),
            math.floor(tonumber(tx.count) or 1),
            math.floor(tonumber(tx.unitPriceAtTime) or 0),
            math.floor(tonumber(tx.chargedUnitPrice) or 0),
            math.floor(tonumber(tx.timestamp) or 0),
            EscapeStr(tx.officer or ""),
            EscapeStr(tx.source or ""),
            EscapeStr(nameStr),
            EscapeStr(linkStr),
            stateVal,
            math.floor(tonumber(tx.updatedAt or tx.timestamp) or 0),
            EscapeStr(rawStr),
            EscapeStr(attrStr),
            cTotalStr,
            EscapeStr(noteStr),
            EscapeStr(tx.priceMode or ""),
            pPctStr,
            tabStr,
            ffaStr,
            EscapeStr(guildCatStr))
        if pairStr ~= "" or fulfillStr ~= "" then
            p = p .. "|" .. EscapeStr(pairStr) .. "|" .. EscapeStr(fulfillStr)
        end
        return p
    end

    local payload = BuildTxPayload()

    -- Byte budget: drop/shorten the least important fields first
    if #payload > maxLen and numItemID > 0 and linkStr ~= "" and linkStr ~= "GOLD" then
        linkStr = ""
        payload = BuildTxPayload()
    end
    -- Payments/debt write-offs need their request link (debt tracking): shorten the note first
    local keepFulfill = (tx.source == "PAYMENT" or tx.source == "DEBT_WRITEOFF")
    if keepFulfill then
        while #payload > maxLen and #noteStr > 0 do
            noteStr = noteStr:sub(1, math.max(0, #noteStr - 4))
            payload = BuildTxPayload()
        end
    end
    if #payload > maxLen and fulfillStr ~= "" then
        fulfillStr = ""
        payload = BuildTxPayload()
    end
    while #payload > maxLen and #noteStr > 0 do
        noteStr = noteStr:sub(1, math.max(0, #noteStr - 4))
        payload = BuildTxPayload()
    end
    while #payload > maxLen and numItemID > 0 and #nameStr > 8 do
        nameStr = nameStr:sub(1, #nameStr - 4)
        payload = BuildTxPayload()
    end

    self:SendRaw(payload)
end

function Comms:BroadcastLedgerSync(sinceTs)
    if not VM.db or not VM.db.ledger then return end
    local minTs = tonumber(sinceTs) or 0
    local cutoff = time() - (60 * 86400)
    for _, tx in pairs(VM.db.ledger) do
        if tx and tx.type ~= "SUMMARY" and not tx.isDerived and not tx.dupOf then
            local upd = tx.updatedAt or tx.timestamp or 0
            if upd > cutoff and (minTs == 0 or upd > minTs) then
                self:BroadcastTransaction(tx)
            end
        end
    end
    -- The bank log mirror travels with the Ledger: peers line their scans up against it
    if VM.BankLog and VM.BankLog.ShareSince then VM.BankLog:ShareSince(minTs) end
end

-- Newest change of the Ledger or the bank log mirror (HELLO / VER and the catch-up comparison)
function Comms:GetLedgerSyncTs()
    local ts = self:GetMaxTimestamp(VM.db and VM.db.ledger, "updatedAt") or 0
    local mirrorTs = (VM.BankLog and VM.BankLog.GetMaxAt) and VM.BankLog:GetMaxAt() or 0
    return math.max(ts, mirrorTs)
end

-- One bank log line of the mirror (see BankLog in BankScanner.lua)
function Comms:BroadcastBankLine(stream, anchor, pos, rec)
    if not rec or not rec.k then return end
    self:SendRaw(string.format("BLOG|%s|%s|%d|%d|%s|%s|%d|%s",
        EscapeStr(stream), EscapeStr(anchor), tonumber(pos) or 0, math.floor(tonumber(rec.t) or 0),
        EscapeStr(rec.s or ""), EscapeStr(rec.x or ""), math.floor(tonumber(rec.a) or 0), EscapeStr(rec.k)))
end
