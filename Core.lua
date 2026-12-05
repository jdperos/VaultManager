local ADDON_NAME, VM = ...
_G.VaultManager = VM

VM.PREFIX = "VMGR_V1"
VM.VERSION = 9
-- Development build marker: set to e.g. "1.6.0-dev.1 (date)" while testing, nil for releases
VM.BUILD = "1.6.2-jdp.9 (2026-12-05)"
VM.OFFICER_MAX_RANK_INDEX = 1
-- Admin ranks (by index, never by name): 0 = Guild Master, 1 = the guild's built-in officer rank.
-- Only admin ranks may change Vault Manager configuration (officer ranks, tab rules, guild reset).
VM.ADMIN_MAX_RANK_INDEX = 1
-- Monthly compaction is paused until P2P ledger state is stable across clients (tombstone purge still runs)
VM.COMPACTION_ENABLED = false
VM.debugLog = {}
VM.pendingTradePayments = {}

function VM:LogDebug(msg)
    local line = string.format("[%s] %s", date("%H:%M:%S"), tostring(msg or ""))
    table.insert(VM.debugLog, line)
    if #VM.debugLog > 50 then
        table.remove(VM.debugLog, 1)
    end
end

local DEFAULT_UI_PREFS = {
    useHistoricalPrices = false,
    showLockedPrices = false,
    rankingPriceMode = "live",
    hideOfficers = false,
    showLegacyRanking = true,
    hideLegacyLedger = false,
    rankingPeriod = "ALL",
    rankingSortBy = "net",
    rankingSortDir = "desc",
    enableChatNotifications = true,
    notifyNewerVersion = true,
    autoOpenAtBank = true,
    memberWhispers = true,
    autoFillNextMail = true,
}

function VM:Print(msg)
    local prefs = self.db and self.db.uiPrefs
    if prefs and prefs.enableChatNotifications == false then
        return
    end
    print(string.format("|cff00ccff[Vault Manager]|r %s", tostring(msg)))
end

function VM:GetAddonVersion()
    local getMeta = (C_AddOns and C_AddOns.GetAddOnMetadata) or GetAddOnMetadata
    local ver = getMeta and getMeta("VaultManager", "Version")
    if not ver or ver == "" then
        ver = "1.6.2"
    end
    ver = tostring(ver):gsub("^[vV]", ""):gsub("^%s*(.-)%s*$", "%1")
    return ver
end

function VM:ParseSemVer(verStr)
    if not verStr then return 0, 0, 0 end
    local clean = tostring(verStr):gsub("^[vV]", "")
    local nums = {}
    for n in clean:gmatch("%d+") do
        table.insert(nums, tonumber(n) or 0)
    end
    return nums[1] or 0, nums[2] or 0, nums[3] or 0
end

function VM:CompareVersions(v1, v2)
    local maj1, min1, pat1 = self:ParseSemVer(v1)
    local maj2, min2, pat2 = self:ParseSemVer(v2)
    if maj1 ~= maj2 then
        return (maj1 > maj2) and 1 or -1
    end
    if min1 ~= min2 then
        return (min1 > min2) and 1 or -1
    end
    if pat1 ~= pat2 then
        return (pat1 > pat2) and 1 or -1
    end
    return 0
end

--------------------------------------------------------------------------------
-- Performance probe (/vm perf): time spent in Vault Manager's heavy functions, and whether frame
-- hitches happened while Vault Manager was busy.
--------------------------------------------------------------------------------
VM.perf = { stats = {}, depth = 0, frameMs = 0, lastFrameMs = 0, hitches = 0, vmHitches = 0, maxFrameMs = 0, since = 0 }
local function PerfNow()
    if debugprofilestop then return debugprofilestop() end
    return (GetTime and GetTime() or 0) * 1000
end

function VM:PerfWrap(obj, method, label)
    if type(obj) ~= "table" or type(obj[method]) ~= "function" or obj["__perf_" .. method] then return end
    local orig = obj[method]
    local st = { calls = 0, total = 0, max = 0 }
    VM.perf.stats[label] = st
    obj["__perf_" .. method] = true
    local function finish(t0, ...)
        local dt = PerfNow() - t0
        local P = VM.perf
        P.depth = P.depth - 1
        st.calls = st.calls + 1
        st.total = st.total + dt
        if dt > st.max then st.max = dt end
        if P.depth == 0 then P.frameMs = P.frameMs + dt end
        return ...
    end
    obj[method] = function(...)
        VM.perf.depth = VM.perf.depth + 1
        return finish(PerfNow(), orig(...))
    end
end

function VM:InstallPerfProbes()
    if self.perfInstalled then return end
    self.perfInstalled = true
    self.perf.since = time()
    local probes = {
        { self.UI, "RefreshInventory", "UI: Vault tab" }, { self.UI, "RefreshRequests", "UI: Requests tab" },
        { self.UI, "RefreshLedger", "UI: Ledger tab" }, { self.UI, "RefreshRanking", "UI: Ranking tab" },
        { self.UI, "RefreshRoster", "UI: Roster tab" }, { self.UI, "RefreshSettings", "UI: Settings tab" },
        { self.Comms, "OnMessageReceived", "Sync: incoming message" },
        { self.BankScanner, "ScanBank", "Bank: scan items" }, { self.BankScanner, "ScanLogs", "Bank: item log" },
        { self.BankScanner, "ScanMoneyLogs", "Bank: money log" },
        { self.Ledger, "GetAggregatedByMain", "Ledger: totals" }, { self.Ledger, "AutoPairReturns", "Ledger: auto-pair" },
        { self.Ledger, "CleanupDuplicates", "Ledger: duplicates" }, { self.Ledger, "GetPaymentCustody", "Ledger: payments" },
        { self.Minimap, "UpdateBadge", "Minimap badge" },
    }
    for _, p in ipairs(probes) do self:PerfWrap(p[1], p[2], p[3]) end
    -- Frame hitches: a frame over 100ms, and how much of the previous frame Vault Manager used
    local f = CreateFrame("Frame")
    f:SetScript("OnUpdate", function(_, elapsed)
        local P = VM.perf
        if elapsed > 0.1 then
            P.hitches = P.hitches + 1
            if P.frameMs > 30 then P.vmHitches = P.vmHitches + 1 end
        end
        if P.frameMs > P.maxFrameMs then P.maxFrameMs = P.frameMs end
        P.lastFrameMs = P.frameMs
        P.frameMs = 0
    end)
end

function VM:PrintPerf()
    local P = self.perf
    local mins = math.max(1, math.floor((time() - (P.since or time())) / 60))
    print(string.format("|cff00ccff[Vault Manager Performance]|r last %d min", mins))
    print(string.format("  Frame hitches over 100ms: |cffffff00%d|r, with Vault Manager busy (>30ms): |cffffff00%d|r, most VM time in one frame: |cffffff00%.0fms|r",
        P.hitches, P.vmHitches, P.maxFrameMs))
    local rows = {}
    for label, st in pairs(P.stats) do
        if st.calls > 0 then rows[#rows + 1] = { label = label, st = st } end
    end
    table.sort(rows, function(a, b) return a.st.total > b.st.total end)
    for i = 1, math.min(10, #rows) do
        local st = rows[i].st
        print(string.format("  %s: %d calls, %.0fms total, avg %.1fms, max %.0fms", rows[i].label, st.calls, st.total, st.total / st.calls, st.max))
    end
    if #rows == 0 then print("  No measurements yet.") end
end

function VM:ResetPerf()
    local P = self.perf
    for _, st in pairs(P.stats) do st.calls, st.total, st.max = 0, 0, 0 end
    P.hitches, P.vmHitches, P.maxFrameMs, P.since = 0, 0, 0, time()
end

function VM:IsNewerVersion(remoteVer, localVer)
    return self:CompareVersions(remoteVer, localVer) > 0
end

local function InitGuildSubTables(db)
    if not db then return end
    db.uiPrefs = db.uiPrefs or {}
    for k, v in pairs(DEFAULT_UI_PREFS) do
        if db.uiPrefs[k] == nil then
            db.uiPrefs[k] = v
        end
    end
    db.minimap = db.minimap or { angle = 220, hide = false }
    if db.minimap.angle == nil then db.minimap.angle = 220 end
    if db.minimap.hide == nil then db.minimap.hide = false end

    db.inventory = db.inventory or { lastScan = 0, scannedBy = "", gold = 0, tabs = {} }
    if db.inventory.gold == nil then db.inventory.gold = 0 end
    db.vault = db.vault or db.inventory
    db.ledger = db.ledger or {}
    db.requests = db.requests or {}
    db.fulfillments = db.fulfillments or db.requests
    db.mains = db.mains or {}
    db.roster = db.roster or db.mains
    db.rosterCache = db.rosterCache or {}
    db.memberClasses = db.memberClasses or {}
    db.rankNames = db.rankNames or {}
    db.archivedMembers = db.archivedMembers or {}
    db.tabRules = db.tabRules or {}
    db.scanMetadata = db.scanMetadata or db.inventory
    db.processedBankLogs = db.processedBankLogs or {}
    db.dbEpoch = db.dbEpoch or 1
    return db
end
VM.InitGuildSubTables = InitGuildSubTables

VM.CLASS_COLORS = {
    WARRIOR = "C79C6E",
    PALADIN = "F58CBA",
    HUNTER = "ABD473",
    ROGUE = "FFF569",
    PRIEST = "FFFFFF",
    SHAMAN = "0070DE",
    MAGE = "69CCF0",
    WARLOCK = "9482C9",
    DRUID = "FF7D0A",
    DEATHKNIGHT = "C41F3B",
    MONK = "00FF96",
    DEMONHUNTER = "A330C9",
    EVOKER = "33937F",
}

function VM:NormalizeClassToken(classStr)
    if not classStr or classStr == "" then return nil end
    local upper = strupper(tostring(classStr)):gsub("%s+", "")
    if self.CLASS_COLORS[upper] or (RAID_CLASS_COLORS and RAID_CLASS_COLORS[upper]) then
        return upper
    end
    local lowerIn = tostring(classStr):lower()
    if LOCALIZED_CLASS_NAMES_MALE then
        for token, locName in pairs(LOCALIZED_CLASS_NAMES_MALE) do
            if type(locName) == "string" and locName:lower() == lowerIn then
                return strupper(token):gsub("%s+", "")
            end
        end
    end
    if LOCALIZED_CLASS_NAMES_FEMALE then
        for token, locName in pairs(LOCALIZED_CLASS_NAMES_FEMALE) do
            if type(locName) == "string" and locName:lower() == lowerIn then
                return strupper(token):gsub("%s+", "")
            end
        end
    end
    return upper
end

function VM:GetHexForClassToken(token)
    if not token or token == "" then return nil end
    local normToken = self:NormalizeClassToken(token)
    if not normToken then return nil end
    if self.CLASS_COLORS[normToken] then
        return self.CLASS_COLORS[normToken]
    end
    if RAID_CLASS_COLORS and RAID_CLASS_COLORS[normToken] then
        local c = RAID_CLASS_COLORS[normToken]
        if c.colorStr and type(c.colorStr) == "string" and #c.colorStr >= 8 then
            return c.colorStr:sub(3, 8)
        elseif c.r and c.g and c.b then
            return string.format("%02X%02X%02X",
                math.floor(c.r * 255 + 0.5),
                math.floor(c.g * 255 + 0.5),
                math.floor(c.b * 255 + 0.5))
        end
    end
    return nil
end

-- Generic name key resolver: exact match -> case-insensitive exact -> unambiguous first-word match
-- Lookup index per name table (lowercase name -> key, first word -> key or false when ambiguous).
-- Built once and reused for a few seconds: a linear scan per lookup made Ledger totals and every
-- incoming sync message scan the whole roster for each entry (stutter when members log in).
local nameIndexCache = setmetatable({}, { __mode = "k" })
local NAME_INDEX_TTL = 5

local function GetNameIndex(tbl)
    local now = (GetTime and GetTime()) or 0
    local idx = nameIndexCache[tbl]
    if idx and (now - idx.at) < NAME_INDEX_TTL then return idx end
    idx = { at = now, lower = {}, first = {} }
    for k in pairs(tbl) do
        if type(k) == "string" then
            local kl = k:lower()
            if idx.lower[kl] == nil then idx.lower[kl] = k end
            local first = kl:match("^(%S+)%s+%S")
            if first then
                if idx.first[first] == nil then idx.first[first] = k else idx.first[first] = false end
            end
        end
    end
    nameIndexCache[tbl] = idx
    return idx
end

function VM:InvalidateNameIndex()
    nameIndexCache = setmetatable({}, { __mode = "k" })
    self.canonicalCache = nil
end

function VM:ResolveNameKey(tbl, charName)
    if type(tbl) ~= "table" then return nil end
    local norm = self:NormalizeName(charName)
    if norm == "" or norm == "GUILD" or norm == "UNATTRIBUTED" then return nil end
    if tbl[norm] ~= nil then return norm end

    local idx = GetNameIndex(tbl)
    local normLower = norm:lower()
    local k = idx.lower[normLower]
    if k ~= nil and tbl[k] ~= nil then return k end

    -- First-word fallback (for servers with two-word character names where logs only record the first name)
    if not norm:find("%s") then
        local fk = idx.first[normLower]
        if fk and tbl[fk] ~= nil then return fk end
    end
    return nil
end

function VM:GetClassHex(charName)
    local norm = self:NormalizeName(charName)
    if norm == "" or norm == "GUILD" or norm == "UNATTRIBUTED" then return nil end
    local classes = self.db and self.db.memberClasses
    if classes then
        local key = self:ResolveNameKey(classes, norm)
        if key then
            local hex = self:GetHexForClassToken(classes[key])
            if hex then return hex end
        end
    end
    if IsInGuild() and GetNumGuildMembers then
        local normLower = norm:lower()
        local allowPrefix = not norm:find("%s")
        local prefix = normLower .. " "
        local prefixLen = #prefix
        local total = GetNumGuildMembers() or 0
        local prefixToken, prefixCount = nil, 0

        for i = 1, total do
            local rName, _, _, _, rClass, _, _, _, _, _, rClassFile = GetGuildRosterInfo(i)
            if rName then
                local rNorm = self:NormalizeName(rName)
                local rLower = rNorm:lower()
                local token = (rClassFile and rClassFile ~= "") and self:NormalizeClassToken(rClassFile) or self:NormalizeClassToken(rClass)
                if rLower == normLower then
                    local hex = self:GetHexForClassToken(token)
                    if hex then
                        if self.db then
                            self.db.memberClasses = self.db.memberClasses or {}
                            self.db.memberClasses[rNorm] = token
                        end
                        return hex
                    end
                    return nil
                elseif allowPrefix and #rLower > prefixLen and rLower:sub(1, prefixLen) == prefix then
                    prefixToken = token
                    prefixCount = prefixCount + 1
                end
            end
        end

        if prefixCount == 1 and prefixToken then
            return self:GetHexForClassToken(prefixToken)
        end
    end
    return nil
end

function VM:ColorizeName(charName, fallbackHex)
    if not charName or charName == "" then return "" end
    local hex = self:GetClassHex(charName)
    if hex then
        return string.format("|cff%s%s|r", hex, charName)
    elseif fallbackHex then
        return string.format("|cff%s%s|r", fallbackHex, charName)
    else
        return charName
    end
end

VM.db = InitGuildSubTables({})

local DEFAULT_DB = {
    dbEpoch = 1,
    guilds = {},
    charGuilds = {},
    uiPrefs = {
        useHistoricalPrices = false,
        rankingPriceMode = "live",
        hideOfficers = false,
        rankingPeriod = "ALL",
        autoOpenAtBank = true,
    }
}

local function DeepCopyDefaults(dst, src)
    for k, v in pairs(src) do
        if type(v) == "table" then
            if type(dst[k]) ~= "table" then dst[k] = {} end
            DeepCopyDefaults(dst[k], v)
        elseif dst[k] == nil then
            dst[k] = v
        end
    end
end

function VM:NormalizeName(name)
    if not name or name == "" then return "" end
    local clean = strtrim(strsplit("-", name))
    if clean == "" then return "" end
    local upper = clean:upper()
    if upper == "GUILD" then return "GUILD" end
    if upper == "UNATTRIBUTED" then return "UNATTRIBUTED" end
    return clean:sub(1, 1):upper() .. clean:sub(2)
end

function VM:NormalizeActor(name)
    if not name or name == "" then return "UNATTRIBUTED" end
    local n = self:NormalizeName(name)
    if n == "" or n == "UNATTRIBUTED" then return "UNATTRIBUTED" end
    return n
end

function VM:NormalizeAction(actionOrType)
    local s = tostring(actionOrType or ""):upper()
    if s:find("OUT") or s:find("WITHDRAW") or s == "2" then
        return "OUT"
    end
    return "IN"
end

function VM:NormalizeItemKey(itemID, itemLink, itemName)
    local id = tonumber(itemID) or 0
    if id == 0 and itemLink and type(itemLink) == "string" then
        id = tonumber(itemLink:match("item:(%d+)")) or 0
    end
    local name = ""
    if itemName and type(itemName) == "string" and itemName ~= "" and not itemName:find("^Item %d+$") then
        name = itemName:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):gsub("^%[", ""):gsub("%]$", ""):match("^%s*(.-)%s*$")
    end
    if (not name or name == "") and itemLink and type(itemLink) == "string" then
        name = itemLink:match("%[(.-)%]")
        if name then
            name = name:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):match("^%s*(.-)%s*$")
        end
    end
    if (not name or name == "") and id > 0 and GetItemInfo then
        local n = GetItemInfo(id)
        if n and n ~= "" then name = n end
    end
    if name and name ~= "" and name:lower() ~= "unknown item" and name:lower() ~= "unknown" then
        return "NAME:" .. name:lower()
    elseif id > 0 then
        return "ID:" .. id
    else
        return "ID:0"
    end
end

-- Canonical actor key for log deduplication: resolves first-word log/UnitName variants
-- (e.g. "Thallock" vs "Thallock Dotcom") to the guild roster name when unambiguous.
function VM:CanonicalActor(name)
    if name == nil then return self:NormalizeActor(name) end
    -- Memoized per name until the roster changes (called for every Ledger entry in sync and scans)
    local memo = self.canonicalCache
    local now = (GetTime and GetTime()) or 0
    if not memo or (now - memo.at) >= NAME_INDEX_TTL then
        memo = { at = now, map = {} }
        self.canonicalCache = memo
    end
    local hit = memo.map[name]
    if hit then return hit end
    local n = self:NormalizeActor(name)
    local result = n
    if n ~= "UNATTRIBUTED" and n ~= "GUILD" then
        local cache = self.db and self.db.rosterCache
        if cache and next(cache) then
            local key = self:ResolveNameKey(cache, n)
            if key then result = key end
        end
    end
    memo.map[name] = result
    return result
end

-- Loose character comparison: exact, case-insensitive, or first-word vs two-word name
function VM:IsSameCharacter(a, b)
    local na, nb = self:NormalizeName(a), self:NormalizeName(b)
    if na == "" or nb == "" then return false end
    local la, lb = na:lower(), nb:lower()
    if la == lb then return true end
    if not la:find("%s") and lb:sub(1, #la + 1) == (la .. " ") then return true end
    if not lb:find("%s") and la:sub(1, #lb + 1) == (lb .. " ") then return true end
    return self:CanonicalActor(na) == self:CanonicalActor(nb)
end

function VM:GetTxMatchKey(tx)
    if not tx then return "" end
    local isGold = (tx.itemID == 0 or tx.itemLink == "GOLD" or tx.source == "BANK_MONEY_LOG" or tx.source == "MANUAL_GOLD" or (tx.itemName and (tx.itemName:find("Gold Deposit") or tx.itemName:find("Gold Withdrawal"))))
    local action = self:NormalizeAction(tx.type)
    local actor = self:CanonicalActor(tx.rawSender or tx.player)
    if isGold then
        local copper = (tx.unitPriceAtTime or 0) * (tx.count or 1)
        return string.format("GOLD:%s:%s:%d", action, actor, copper)
    else
        local itemKey = self:NormalizeItemKey(tx.itemID, tx.itemLink, tx.itemName)
        local count = tonumber(tx.count or 1)
        return string.format("ITEM:%s:%s:%s:%d", action, actor, itemKey, count)
    end
end

--------------------------------------------------------------------------------
-- Bank log line identity
-- Guild Bank log lines carry no id, only "N whole hours ago". Every client stamps a line with
-- now - N hours, which lies within the hour after the real time, so two clients' stamps for one
-- line are less than an hour apart. Lines further apart are different lines, even when they are
-- otherwise identical (e.g. four 20x Silk Cloth withdrawals an hour apart).
--------------------------------------------------------------------------------

-- Entries only the bank scanner creates, stamped with the log line's own time
VM.LOG_TIMED_SOURCES = { BANK_LOG = true, FFA_SCAN = true, BANK_MONEY_LOG = true, TRANSFER = true }
VM.LOG_LINE_TOLERANCE = 3900          -- one hour plus a little clock skew
VM.LOG_LINE_TOLERANCE_OLD = 4 * 86400 -- month/year ages are approximations of a few days
VM.LOG_COPY_WINDOW_UNTIMED = 172800   -- other entry types keep the older 48h window

-- How far apart two clients' timestamps for the same log line can be
function VM:LogLineTolerance(ts, now)
    now = now or (GetServerTime and GetServerTime()) or time()
    local age = now - (tonumber(ts) or now)
    if age >= 25 * 86400 then return VM.LOG_LINE_TOLERANCE_OLD end
    return VM.LOG_LINE_TOLERANCE
end

-- Window for treating two Ledger entries as copies of one bank log line
function VM:LogCopyTolerance(a, b)
    if VM.LOG_TIMED_SOURCES[a.source or ""] and VM.LOG_TIMED_SOURCES[b.source or ""] then
        return self:LogLineTolerance(math.min(a.timestamp or 0, b.timestamp or 0))
    end
    return VM.LOG_COPY_WINDOW_UNTIMED
end

-- Random id of this addon installation (per computer and WoW account), kept across sessions
function VM:GetInstallId()
    if self.installId then return self.installId end
    if type(VaultManagerDB) ~= "table" then return "0000" end
    local id = VaultManagerDB.installId
    if type(id) ~= "string" or not id:match("^%w%w%w%w$") then
        local chars = "0123456789abcdefghijklmnopqrstuvwxyz"
        local t = {}
        for i = 1, 4 do
            local n = math.random(1, 36)
            t[i] = chars:sub(n, n)
        end
        id = table.concat(t)
        VaultManagerDB.installId = id
    end
    self.installId = id
    return id
end

-- Id for an entry imported from the bank log; the suffix names the installation that imported it.
-- While the bank log mirror books a line, the id is the line's own (VM:WithTxId).
function VM:NewLogTxId(prefix)
    local forced = self:TakePendingTxId()
    if forced then return forced end
    return string.format("%s_%d_%d_i%s", prefix, time(), math.random(1000, 99999), self:GetInstallId())
end

-- Run fn so that the first Ledger entry it creates gets the given id (used for bank log lines, whose
-- entry id is derived from the line's position: the same line gets the same id on every client)
function VM:WithTxId(id, fn)
    self.pendingTxId = id
    local ok, a, b = pcall(fn)
    self.pendingTxId = nil
    if not ok then error(a, 0) end
    return a, b
end

function VM:TakePendingTxId()
    local id = self.pendingTxId
    self.pendingTxId = nil
    return id
end

-- Entry ids of bank log lines: "L<anchor>_<stream>_<position>" (see BankLog in BankScanner.lua)
function VM:IsLineTxId(id)
    return type(id) == "string" and id:match("^L%w+_%u%w*_%-?%d+$") ~= nil
end

local function InstallOf(tx)
    return tx and type(tx.id) == "string" and tx.id:match("_i(%w%w%w%w)$") or nil
end

-- Did the same client record both entries? One client never imports the same log line twice, so
-- its identical entries are separate lines. Same character = same client, unless both ids name
-- different installations (the character's second computer). Entries from before installation ids
-- existed carry none, so they always count as the character's own client.
function VM:SameScanner(a, b)
    if self:NormalizeName(a and a.officer or "") ~= self:NormalizeName(b and b.officer or "") then return false end
    local ia, ib = InstallOf(a), InstallOf(b)
    if ia and ib and ia ~= ib then return false end
    return true
end

-- Key recording which client a merged copy came from: "N:<character>" plus "@<installation>" if known
function VM:TxScannerKey(tx)
    local inst = InstallOf(tx)
    return "N:" .. self:NormalizeName(tx and tx.officer or "") .. (inst and ("@" .. inst) or "")
end

-- Has this entry already absorbed a copy from the client that recorded tx? (absorbed = set of keys)
function VM:AbsorbedFrom(absorbed, tx)
    if not absorbed then return false end
    local name = self:NormalizeName(tx and tx.officer or "")
    local inst = InstallOf(tx)
    for key in pairs(absorbed) do
        local kInst = key:match("^I:(%w+)$")   -- keys written by build bb70b4e
        if kInst then
            if inst == kInst then return true end
        else
            local kName, kI = key:match("^N:([^@]*)@?(%w*)$")
            if kName == name and (kI == "" or not inst or kI == inst) then return true end
        end
    end
    return false
end

function VM:GetPlayerName()
    return self:NormalizeName(UnitName("player"))
end

-- Single source of truth for officer ranks (used locally, for peers, for tab rules and P2P trust).
-- Guild Master (rank 0) is always an officer. Other ranks come from the guild-wide officer rank
-- setting (Settings > Officer Ranks, synced between officers); default = ranks 0 and 1.
function VM:IsAdminRank(rankIndex)
    return type(rankIndex) == "number" and rankIndex >= 0 and rankIndex <= VM.ADMIN_MAX_RANK_INDEX
end

function VM:IsAdmin()
    if not IsInGuild() then return false end
    local _, _, rankIndex = GetGuildInfo("player")
    if self:IsAdminRank(rankIndex) then return true end
    return (IsGuildLeader and IsGuildLeader()) and true or false
end

function VM:IsOfficerRank(rankIndex)
    if type(rankIndex) ~= "number" or rankIndex < 0 then return false end
    -- Admin ranks are always officers; delegated ranks come from the admin-managed setting
    if self:IsAdminRank(rankIndex) then return true end
    local cfg = self.db and self.db.officerRanks
    if type(cfg) == "table" and type(cfg.ranks) == "table" then
        return cfg.ranks[rankIndex] == true
    end
    return rankIndex <= VM.OFFICER_MAX_RANK_INDEX
end

-- Guild ranks as { index = 0.., name = "..." } (index 0 = Guild Master)
function VM:GetGuildRankList()
    local list = {}
    local num = (GuildControlGetNumRanks and GuildControlGetNumRanks()) or 0
    if num <= 0 and self.db and self.db.rankNames then
        for idx in pairs(self.db.rankNames) do
            if type(idx) == "number" and idx + 1 > num then num = idx + 1 end
        end
    end
    for i = 0, math.max(0, num - 1) do
        local name = (self.db and self.db.rankNames and self.db.rankNames[i]) or nil
        if (not name or name == "") and GuildControlGetRankName then
            local ok, n = pcall(GuildControlGetRankName, i + 1)
            if ok and n and n ~= "" then name = n end
        end
        table.insert(list, { index = i, name = name or ("Rank " .. i) })
    end
    return list
end

-- Admin (Guild Master / built-in officer rank): choose which additional ranks get officer functions
-- (e.g. "Raid Leader", "Officer Alt"). Delegated ranks can never change this setting themselves.
-- Trust follows the in-game rank: an extra rank only gets Vault Manager's officer functions when it
-- can read the officer chat in Guild Control. Returns true / false, or nil when this client cannot
-- read rank permissions (then the Guild Master's choice is used as is).
local officerChatFlagIndex
local function OfficerChatFlagIndex()
    if officerChatFlagIndex then return officerChatFlagIndex end
    for i = 1, 24 do
        local label = _G["GUILDCONTROL_OPTION" .. i]
        if type(label) == "string" then
            local l = label:lower()
            if l:find("officer") and l:find("listen") then
                officerChatFlagIndex = i
                return i
            end
        end
    end
    officerChatFlagIndex = 3   -- standard order: guild chat listen/speak, officer chat listen
    return officerChatFlagIndex
end

function VM:RankHasOfficerRights(rankIndex)
    if type(rankIndex) ~= "number" then return nil end
    if self:IsAdminRank(rankIndex) then return true end
    if not GuildControlSetRank or not GuildControlGetRankFlags then return nil end
    local ok, flags = pcall(function()
        GuildControlSetRank(rankIndex + 1)
        local first = GuildControlGetRankFlags(rankIndex + 1)
        if type(first) == "table" then return first end
        return { GuildControlGetRankFlags(rankIndex + 1) }
    end)
    if not ok or type(flags) ~= "table" or #flags == 0 then return nil end
    local v = flags[OfficerChatFlagIndex()]
    if v == nil then return nil end
    return (v == true or v == 1) and true or false
end

-- Officer functions follow the game: besides the Guild Master and the officer rank, every rank the
-- Guild Master gave officer rights in Guild Control (Officer Chat) gets them automatically. An admin
-- client that can read rank permissions keeps the shared list (ORANKS) in line with the game.
local lastRankSyncAt = 0
function VM:SyncOfficerRanksFromGame(force)
    if not self.db or not self:IsAdmin() then return end
    local nowGT = (GetTime and GetTime()) or 0
    if not force and (nowGT - lastRankSyncAt) < 60 then return end
    lastRankSyncAt = nowGT
    local ranks, names = {}, {}
    for _, r in ipairs(self:GetGuildRankList()) do
        if not self:IsAdminRank(r.index) then
            local has = self:RankHasOfficerRights(r.index)
            if has == nil then return end   -- this client cannot read rank permissions: change nothing
            if has then
                ranks[r.index] = true
                table.insert(names, r.name)
            end
        end
    end
    local cur = (type(self.db.officerRanks) == "table" and self.db.officerRanks.ranks) or {}
    local same = true
    for idx in pairs(ranks) do if not cur[idx] then same = false end end
    for idx, on in pairs(cur) do if on and not ranks[idx] then same = false end end
    if same then return end
    self.db.officerRanks = { ranks = ranks, updatedAt = time(), updatedBy = self:GetPlayerName() }
    if self.Comms and self.Comms.BroadcastOfficerRanks then self.Comms:BroadcastOfficerRanks() end
    self:ValidateTabRules()
    if #names > 0 then
        self:Print("Officer functions also apply to: " .. table.concat(names, ", ") .. " (officer rights in Guild Control).")
    else
        self:Print("Officer functions apply to the Guild Master and the officer rank (no other rank has officer rights in Guild Control).")
    end
    if self.UI then self.UI:RefreshAll() end
end

function VM:SetOfficerRank(rankIndex, isOfficer)
    if type(rankIndex) ~= "number" or self:IsAdminRank(rankIndex) then return end
    if not self:IsAdmin() then
        self:Print("|cffff4444Only the Guild Master and the guild's officer rank can change officer ranks.|r")
        return
    end
    if isOfficer and self:RankHasOfficerRights(rankIndex) == false then
        self:Print("|cffff4444This rank has no officer rights in the game. Give it Officer Chat in Guild Control first.|r")
        return
    end
    local ranks = {}
    for _, r in ipairs(self:GetGuildRankList()) do
        if not self:IsAdminRank(r.index) and self:IsOfficerRank(r.index) then ranks[r.index] = true end
    end
    ranks[rankIndex] = isOfficer and true or nil
    self.db.officerRanks = { ranks = ranks, updatedAt = time(), updatedBy = self:GetPlayerName() }
    if self.Comms and self.Comms.BroadcastOfficerRanks then self.Comms:BroadcastOfficerRanks() end
    self:ValidateTabRules()
    if self.UI then self.UI:RefreshAll() end
end

function VM:IsOfficer()
    if not IsInGuild() then return false end
    local _, _, rankIndex = GetGuildInfo("player")
    if self:IsOfficerRank(rankIndex) then
        return true
    end
    if IsGuildLeader and IsGuildLeader() then
        return true
    end
    return false
end

-- Guild rank index of a character (roster cache, then live roster incl. first-word match); nil if unknown
function VM:GetRankIndexForName(name)
    local norm = self:NormalizeName(name)
    if norm == "" or norm == "GUILD" or norm == "UNATTRIBUTED" then return nil end

    local key = self:ResolveNameKey(self.db.rosterCache, norm)
    local rankIndex = key and self.db.rosterCache[key] or nil
    if type(rankIndex) == "number" then return rankIndex end

    if IsInGuild() and GetNumGuildMembers then
        local total = GetNumGuildMembers() or 0
        local normLower = norm:lower()
        local allowPrefix = not norm:find("%s")
        local prefix = normLower .. " "
        local prefixLen = #prefix
        local prefixRank, prefixCount = nil, 0

        for i = 1, total do
            local rName, _, rIndex = GetGuildRosterInfo(i)
            if rName then
                local rNorm = self:NormalizeName(rName)
                local rLower = rNorm:lower()
                if rLower == normLower then
                    self.db.rosterCache[rNorm] = rIndex or 99
                    return rIndex
                elseif allowPrefix and #rLower > prefixLen and rLower:sub(1, prefixLen) == prefix then
                    prefixRank = rIndex
                    prefixCount = prefixCount + 1
                end
            end
        end
        if prefixCount == 1 and type(prefixRank) == "number" then
            return prefixRank
        end
    end
    return nil
end

function VM:IsOfficerName(name)
    return self:IsOfficerRank(self:GetRankIndexForName(name))
end

function VM:IsGuildMaster()
    if not IsInGuild() then return false end
    local _, _, rankIndex = GetGuildInfo("player")
    if rankIndex == 0 then return true end
    return (IsGuildLeader and IsGuildLeader()) and true or false
end

function VM:IsGuildMasterName(name)
    return self:GetRankIndexForName(name) == 0
end

-- Roster name of the Guild Master (rank 0), or nil when the roster has not loaded
function VM:GetGuildMasterName()
    local cache = self.db and self.db.rosterCache
    if not cache then return nil end
    local found
    for name, rank in pairs(cache) do
        if rank == 0 and type(name) == "string" then
            if found and found ~= name then return nil end
            found = name
        end
    end
    return found
end

--------------------------------------------------------------------------------
-- Guild-wide data reset (two-step: an admin requests, the Guild Master approves)
-- Data only (ledger, requests, vault cache, pending CoD); configuration (tab rules, officer ranks,
-- alt links) is kept. Everything is rebuilt from the visible Guild Bank logs on the next scan.
--------------------------------------------------------------------------------
VM.RESET_REQUEST_TTL = 24 * 3600

function VM:WipeGuildData()
    if not self.db then return end
    self.db.inventory = { lastScan = 0, scannedBy = "", gold = 0, tabs = {} }
    self.db.vault = self.db.inventory
    self.db.scanMetadata = self.db.inventory
    self.db.ledger = {}
    self.db.txAliases = {}
    self.db.bankLog = nil
    self.db.processedBankLogs = {}
    self.db.requests = {}
    self.db.fulfillments = self.db.requests
    self.db.pendingCod = nil
    self.db.pendingReset = nil
    if self.Needs then self.Needs:Wipe() end
    if self.Fulfillment then self.Fulfillment.fulfillStarted = {} end
end

function VM:GetPendingReset()
    local r = self.db and self.db.pendingReset
    if type(r) ~= "table" then return nil end
    if (time() - (tonumber(r.at) or 0)) > VM.RESET_REQUEST_TTL then
        self.db.pendingReset = nil
        return nil
    end
    return r
end

-- Guild Master only: performs the reset and announces the new epoch to the guild
function VM:ResetGuildData(requestedBy)
    if not self:IsGuildMaster() then
        self:Print("|cffff4444Only the Guild Master can carry out a guild-wide reset.|r")
        return
    end
    local me = self:CanonicalActor(self:GetPlayerName())
    -- Always above any epoch seen in the guild (older 1.4.x clients could have counted it up themselves),
    -- otherwise those clients would ignore this reset
    local seen = (self.Comms and self.Comms.maxSeenEpoch) or 0
    self.db.dbEpoch = math.max(self.db.dbEpoch or 1, seen) + 1
    self:WipeGuildData()
    self.db.epochApprovedBy = me
    self.db.epochAt = time()
    if self.Comms then
        self.Comms:BroadcastEpoch()
        -- Older 1.4.x clients also wipe tab rules and alt links on a reset: re-send the configuration
        -- right away (they accept RULE/MAIN from the Guild Master)
        local comms = self.Comms
        local function ResendConfig()
            comms:BroadcastTabRules(0)
            comms:BroadcastMains(0)
        end
        if C_Timer and C_Timer.After then C_Timer.After(3, ResendConfig) else ResendConfig() end
    end
    self:Print(string.format("|cffffaa00Guild-wide reset done (epoch %d%s). All members' data is cleared; it is rebuilt from the Guild Bank logs on the next scan.|r",
        self.db.dbEpoch, (requestedBy and requestedBy ~= "") and (", requested by " .. requestedBy) or ""))
    if self.BankScanner and self.BankScanner:IsBankOpen() then
        self.BankScanner:SchedulePostWithdrawScan()
    end
    if self.Minimap and self.Minimap.UpdateBadge then self.Minimap:UpdateBadge() end
    if self.UI then self.UI:RefreshAll() end
end

-- Step 1 (admin): the Guild Master resets directly; other admins send a request for GM approval
function VM:RequestGuildReset()
    if not self:IsAdmin() then
        self:Print("|cffff4444Only the Guild Master or the guild's officer rank can request a guild-wide reset.|r")
        return
    end
    if self:IsGuildMaster() then
        self:ResetGuildData()
        return
    end
    local me = self:CanonicalActor(self:GetPlayerName())
    self.db.pendingReset = {
        id = string.format("RST_%d_%d", time(), math.random(1000, 9999)),
        by = me,
        at = time(),
    }
    if self.Comms then self.Comms:BroadcastResetRequest() end
    self:Print("|cffffaa00Guild-wide reset requested. The Guild Master must approve it (valid for 24 hours).|r")
    if self.UI then self.UI:RefreshAll() end
end

-- Step 2 (Guild Master)
function VM:ApproveGuildReset(id)
    local r = self:GetPendingReset()
    if not r or (id and r.id ~= id) then return end
    self:ResetGuildData(r.by)
end

function VM:DeclineGuildReset(id)
    local r = self:GetPendingReset()
    if not r or (id and r.id ~= id) or not self:IsGuildMaster() then return end
    self.db.pendingReset = nil
    if self.Comms then self.Comms:BroadcastResetDecline(r.id) end
    self:Print("Guild-wide reset request declined.")
    if self.UI then self.UI:RefreshAll() end
end

function VM:IsAdminName(name)
    return self:IsAdminRank(self:GetRankIndexForName(name))
end

function VM:UpdateRosterCache()
    if not IsInGuild() then return end
    local total = GetNumGuildMembers()
    if total and total > 0 then
        local fresh = {}
        local levels = {}
        self.db.memberClasses = self.db.memberClasses or {}
        self.db.rankNames = self.db.rankNames or {}
        for i = 1, total do
            local name, rankName, rankIndex, level, class, _, _, _, _, _, classFileName = GetGuildRosterInfo(i)
            if name then
                local norm = self:NormalizeName(name)
                fresh[norm] = rankIndex
                if tonumber(level) then levels[norm] = tonumber(level) end
                if rankIndex ~= nil and rankName and rankName ~= "" then
                    self.db.rankNames[rankIndex] = rankName
                end
                local token = (classFileName and classFileName ~= "") and self:NormalizeClassToken(classFileName) or self:NormalizeClassToken(class)
                if token and token ~= "" then
                    self.db.memberClasses[norm] = token
                end
            end
        end
        self.db.rosterCache = fresh
        self.db.memberLevels = levels
    end
    self:InvalidateNameIndex()
    local pName = self:GetPlayerName()
    if pName ~= "" then
        self.db.memberClasses = self.db.memberClasses or {}
        local _, pClass = UnitClass("player")
        if pClass then
            self.db.memberClasses[pName] = self:NormalizeClassToken(pClass)
        end
    end
end

-- Character level from the guild roster (nil for former members)
function VM:GetMemberLevel(charName)
    local levels = self.db and self.db.memberLevels
    if not levels then return nil end
    local key = self:ResolveNameKey(levels, charName)
    return key and levels[key] or nil
end

function VM:GetMemberRankIndex(charName)
    local norm = self:NormalizeName(charName)
    if norm == "" or not self.db or not self.db.rosterCache then return 999 end
    local key = self:ResolveNameKey(self.db.rosterCache, norm)
    if key and type(self.db.rosterCache[key]) == "number" then
        return self.db.rosterCache[key]
    end
    return 999
end

function VM:GetRankName(rankIndex)
    if type(rankIndex) ~= "number" or rankIndex >= 999 then return "Legacy Members" end
    if self.db and self.db.rankNames and self.db.rankNames[rankIndex] then
        return self.db.rankNames[rankIndex]
    end
    if GuildControlGetRankName then
        local ok, rName = pcall(GuildControlGetRankName, rankIndex + 1)
        if ok and rName and rName ~= "" then return rName end
    end
    return "Rank " .. tostring(rankIndex)
end

function VM:IsLegacyMember(charName)
    local norm = self:NormalizeName(charName)
    if norm == "" or norm == "UNATTRIBUTED" or norm == "GUILD" then return false end
    if not self.db or not self.db.rosterCache or not next(self.db.rosterCache) then return false end
    if self:ResolveNameKey(self.db.rosterCache, norm) ~= nil then
        return false
    end
    return true
end

function VM:MigrateMainsFormat()
    for char, val in pairs(self.db.mains) do
        if type(val) == "string" then
            self.db.mains[char] = { main = val, updatedAt = time() }
        end
    end
end

-- Resolves character to its canonical guild-roster name (merges first-word log names with two-word roster names) and main link
function VM:GetMainFor(charName)
    local norm = self:NormalizeName(charName)
    if norm == "" or norm == "GUILD" or norm == "UNATTRIBUTED" then return norm end

    local function Canonicalize(n)
        if self.db and self.db.rosterCache then
            local rKey = self:ResolveNameKey(self.db.rosterCache, n)
            if rKey then return rKey end
        end
        return n
    end

    local visited = {}
    local curr = norm
    while not visited[curr] do
        visited[curr] = true
        local canonical = Canonicalize(curr)
        visited[canonical] = true

        local entry = self.db and self.db.mains and (self.db.mains[canonical] or self.db.mains[curr])
        if entry and entry.main and entry.main ~= "" then
            curr = self:NormalizeName(entry.main)
        else
            return canonical
        end
    end
    return Canonicalize(curr)
end

function VM:SetMainCharacter(newMain, charsToLink)
    local targetMain = self:NormalizeName(newMain)
    if targetMain == "" or targetMain == "GUILD" or targetMain == "UNATTRIBUTED" then return end

    local now = time()
    local group = { [targetMain] = true }

    local queue = {}
    if charsToLink then
        for _, c in ipairs(charsToLink) do
            local normC = self:NormalizeName(c)
            if normC ~= "" and normC ~= "GUILD" and normC ~= "UNATTRIBUTED" then
                table.insert(queue, normC)
            end
        end
    end

    while #queue > 0 do
        local curr = table.remove(queue, 1)
        if not group[curr] then
            group[curr] = true
            for char, entry in pairs(self.db.mains) do
                local m = type(entry) == "table" and entry.main or entry
                if m == curr and not group[char] then
                    table.insert(queue, char)
                end
            end
        end
    end

    local changed = true
    while changed do
        changed = false
        for char, entry in pairs(self.db.mains) do
            local m = type(entry) == "table" and entry.main or entry
            if m and m ~= "" and (group[char] or group[m]) then
                if not group[char] then group[char] = true; changed = true end
                if not group[m] then group[m] = true; changed = true end
            end
        end
    end

    for char in pairs(group) do
        if char == targetMain then
            self.db.mains[char] = { main = "", updatedAt = now }
        else
            self.db.mains[char] = { main = targetMain, updatedAt = now }
        end
    end

    if self.Comms then self.Comms:BroadcastMains() end
    if self.UI then self.UI:RefreshAll() end
end

function VM:UnlinkCharacter(charName)
    local norm = self:NormalizeName(charName)
    if norm == "" then return end

    local now = time()
    local parentMain = self:GetMainFor(norm)
    for otherChar, entry in pairs(self.db.mains) do
        local m = type(entry) == "table" and entry.main or entry
        if m == norm then
            if parentMain ~= norm then
                self.db.mains[otherChar] = { main = parentMain, updatedAt = now }
            else
                self.db.mains[otherChar] = { main = "", updatedAt = now }
            end
        end
    end

    self.db.mains[norm] = { main = "", updatedAt = now }

    if self.Comms then self.Comms:BroadcastMains() end
    if self.UI then self.UI:RefreshAll() end
end

function VM:MergeCharacter(oldName, newName)
    local oldNorm = self:NormalizeName(oldName)
    local newNorm = self:NormalizeName(newName)
    if oldNorm == "" or newNorm == "" or oldNorm == newNorm then return end

    if self.db.ledger then
        for _, tx in pairs(self.db.ledger) do
            if tx.player and self:NormalizeName(tx.player) == oldNorm then
                tx.player = newNorm
            end
            if tx.rawSender and self:NormalizeName(tx.rawSender) == oldNorm then
                tx.rawSender = newNorm
            end
        end
    end

    if self.db.mains[oldNorm] then
        self.db.mains[newNorm] = self.db.mains[oldNorm]
        self.db.mains[oldNorm] = nil
    end
    for char, entry in pairs(self.db.mains) do
        local m = type(entry) == "table" and entry.main or entry
        if m == oldNorm then
            if type(entry) == "table" then
                entry.main = newNorm
            else
                self.db.mains[char] = { main = newNorm, updatedAt = time() }
            end
        end
    end

    if self.Comms then
        self.Comms:BroadcastMains()
        self.Comms:BroadcastLedgerSync()
    end
    if self.UI then self.UI:RefreshAll() end
end

function VM:ToggleArchiveMember(charName)
    local norm = self:NormalizeName(charName)
    if norm == "" then return end
    if not self.db.archivedMembers then self.db.archivedMembers = {} end
    self.db.archivedMembers[norm] = not self.db.archivedMembers[norm]
    if self.UI then self.UI:RefreshAll() end
end

function VM:IsArchivedMember(charName)
    local norm = self:NormalizeName(charName)
    if norm == "" then return false end
    return self.db.archivedMembers and self.db.archivedMembers[norm] == true
end

function VM:GetGuildRosterNames(includeLegacy)
    self:UpdateRosterCache()
    local active = {}
    local seen = {}

    for name in pairs(self.db.rosterCache) do
        table.insert(active, name)
        seen[name] = true
    end
    table.sort(active)

    if includeLegacy then
        local legacy = {}
        for char in pairs(self.db.mains) do
            if char ~= "UNATTRIBUTED" and char ~= "GUILD" and not seen[char] then
                local canon = self:GetMainFor(char)
                if not seen[canon] then
                    table.insert(legacy, char)
                    seen[char] = true
                end
            end
        end
        for _, tx in pairs(self.db.ledger) do
            if tx.player and tx.player ~= "UNATTRIBUTED" and tx.player ~= "GUILD" and not seen[tx.player] then
                local canon = self:GetMainFor(tx.player)
                if not seen[canon] then
                    table.insert(legacy, tx.player)
                    seen[tx.player] = true
                end
            end
        end
        table.sort(legacy)
        for _, lName in ipairs(legacy) do
            table.insert(active, lName)
        end
    end

    return active
end

function VM:GetRosterHierarchy(includeLegacy)
    local allNames = self:GetGuildRosterNames(includeLegacy)
    local nameSet = {}
    for _, name in ipairs(allNames) do nameSet[name] = true end

    local mainsMap = {}
    for _, name in ipairs(allNames) do
        local main = self:GetMainFor(name)
        if not nameSet[main] then
            main = name
        end
        mainsMap[main] = mainsMap[main] or {}
        if name ~= main then
            table.insert(mainsMap[main], name)
        end
    end

    local hierarchy = {}
    for mainName, alts in pairs(mainsMap) do
        table.sort(alts)
        local isLeg = self:IsLegacyMember(mainName)
        local rankIdx = isLeg and 999 or self:GetMemberRankIndex(mainName)
        local rankName = isLeg and "Legacy Members" or self:GetRankName(rankIdx)
        table.insert(hierarchy, {
            name = mainName,
            isLegacy = isLeg,
            rankIndex = rankIdx,
            rankName = rankName,
            alts = alts
        })
    end

    table.sort(hierarchy, function(a, b)
        if a.isLegacy ~= b.isLegacy then return not a.isLegacy end
        if (a.rankIndex or 999) ~= (b.rankIndex or 999) then
            return (a.rankIndex or 999) < (b.rankIndex or 999)
        end
        return a.name < b.name
    end)

    return hierarchy
end

function VM:HasPriceAddon()
    if Auctionator and Auctionator.API and Auctionator.API.v1 then return true end
    if Atr_GetAuctionBuyout then return true end
    if TSM_API and TSM_API.GetCustomPriceValueFromItemString then return true end
    if aux and aux.history then return true end
    if AucAdvanced and AucAdvanced.API and AucAdvanced.API.GetMarketValue then return true end
    return false
end

-- Prices from the auction addons are remembered for 30s (missing prices for 5s): Ledger and
-- Ranking value every entry, often the same item hundreds of times per refresh.
local priceCache = {}
local priceCacheCount = 0
local PRICE_TTL, PRICE_MISS_TTL = 30, 5
local LookupItemAHPrice

function VM:GetItemAHPrice(itemID, itemLink)
    if not itemID or itemID == 0 then return nil end
    local key = tostring(itemID) .. "|" .. tostring(itemLink or "")
    local now = (GetTime and GetTime()) or 0
    local hit = priceCache[key]
    if hit and now < hit.untilT then
        return hit.price or nil
    end
    local price = LookupItemAHPrice(itemID, itemLink)
    if not hit then
        priceCacheCount = priceCacheCount + 1
        if priceCacheCount > 2000 then priceCache, priceCacheCount = {}, 1 end
    end
    priceCache[key] = { price = price or false, untilT = now + (price and PRICE_TTL or PRICE_MISS_TTL) }
    return price
end

LookupItemAHPrice = function(itemID, itemLink)

    -- 1. TradeSkillMaster (TSM_API)
    if TSM_API and TSM_API.GetCustomPriceValueFromItemString then
        local ok, price = pcall(TSM_API.GetCustomPriceValueFromItemString, "DBMarket", "i:" .. tostring(itemID))
        if ok and type(price) == "number" and price > 0 then
            return price
        end
    end

    -- 2. Auctionator (API v1 or classic Atr_GetAuctionBuyout)
    if Auctionator and Auctionator.API and Auctionator.API.v1 then
        local ok, price = pcall(Auctionator.API.v1.GetAuctionPriceByItemID, ADDON_NAME, itemID)
        if ok and type(price) == "number" and price > 0 then
            return price
        end
    end
    if Atr_GetAuctionBuyout then
        local ok, price = pcall(Atr_GetAuctionBuyout, itemLink or itemID)
        if ok and type(price) == "number" and price > 0 then
            return price
        end
    end

    -- 3. Aux (aux.history)
    if aux and aux.history and aux.history.value then
        local ok, price = pcall(aux.history.value, itemID)
        if ok and type(price) == "number" and price > 0 then
            return price
        end
    end

    -- 4. Auctioneer (AucAdvanced)
    if AucAdvanced and AucAdvanced.API and AucAdvanced.API.GetMarketValue then
        local ok, price = pcall(AucAdvanced.API.GetMarketValue, itemLink or ("item:" .. tostring(itemID)))
        if ok and type(price) == "number" and price > 0 then
            return price
        end
    end

    -- 5. Vendor Sell Price Fallback
    if GetItemInfo then
        local _, _, _, _, _, _, _, _, _, _, sellPrice = GetItemInfo(itemID)
        if type(sellPrice) == "number" and sellPrice > 0 then
            return sellPrice
        end
    end

    return nil
end

-- Max stack size for an item (nil when the item is not cached yet)
function VM:GetItemMaxStack(itemID, itemLink)
    if not GetItemInfo then return nil end
    local lookup = (tonumber(itemID) and tonumber(itemID) > 0) and tonumber(itemID) or itemLink
    if not lookup then return nil end
    local _, _, _, _, _, _, _, stack = GetItemInfo(lookup)
    stack = tonumber(stack)
    if stack and stack > 0 then return stack end
    return nil
end

-- A single request may hold at most 6 stacks (the Trade window limit): 6 items for unstackable gear, 6 x stack size otherwise
VM.MAX_REQUEST_STACKS = 6
function VM:GetMaxRequestQty(itemID, itemLink)
    local stack = self:GetItemMaxStack(itemID, itemLink)
    if not stack then return nil end
    return stack * VM.MAX_REQUEST_STACKS
end

-- Ledger & Ranking always value items at the current (live) AH price, so a withdrawal and a later
-- return of the same item net to 0g. The value stored with a transaction is only a fallback when
-- no current price is available.
function VM:GetValuationMode()
    return "live"
end

function VM:GetEffectiveLivePrice(itemID, itemLink, fallbackScanPrice)
    local livePrice = self:GetItemAHPrice(itemID, itemLink)
    if livePrice and livePrice > 0 then
        return livePrice
    end
    if fallbackScanPrice and type(fallbackScanPrice) == "number" and fallbackScanPrice > 0 then
        return fallbackScanPrice
    end
    return 0
end

function VM:CalculateMemberTotalPrice(unitAHPrice, count, rule)
    local qty = tonumber(count) or 1
    if qty <= 0 then return 0 end
    local mode = rule and rule.mode or "FREE"
    if mode == "FREE" then
        return 0
    elseif mode == "PERCENT" then
        local unit = tonumber(unitAHPrice) or 0
        if unit <= 0 then return 0 end
        local pct = tonumber(rule.percent) or 50
        local rawTotal = unit * (pct / 100) * qty
        return math.max(10000, math.floor((rawTotal + 5000) / 10000) * 10000)
    else
        return math.floor((tonumber(unitAHPrice) or 0) * qty)
    end
end

function VM:FormatMoney(copper)
    if not copper then return "|cff777777N/A|r" end
    if copper == 0 then return "|cffaaaaaa0g|r" end
    local isNeg = copper < 0
    local absCopper = math.floor(math.abs(copper))
    local prefix = isNeg and "-" or ""
    if GetCoinTextureString then
        local ok, res = pcall(GetCoinTextureString, absCopper)
        if ok and res then return prefix .. res end
    end
    local g = math.floor(absCopper / 10000)
    local s = math.floor((absCopper % 10000) / 100)
    local c = absCopper % 100
    local txt = ""
    if g > 0 then txt = txt .. g .. "|cffffd700g|r " end
    if s > 0 or g > 0 then txt = txt .. s .. "|cffc0c0c0s|r " end
    txt = txt .. c .. "|cffcd7f32c|r"
    return prefix .. txt
end

function VM:FormatMoneyShort(copper)
    if not copper or copper == 0 then return "0g" end
    local isNeg = copper < 0
    local absCopper = math.floor(math.abs(copper))
    local prefix = isNeg and "-" or ""
    local g = math.floor(absCopper / 10000)
    local s = math.floor((absCopper % 10000) / 100)
    if g > 0 then
        if s > 0 and g < 100 then
            return string.format("%s%dg %ds", prefix, g, s)
        else
            return string.format("%s%dg", prefix, g)
        end
    elseif s > 0 then
        return string.format("%s%ds", prefix, s)
    else
        return string.format("%s%dc", prefix, absCopper)
    end
end

-- Plain-text currency string safe for SendChatMessage / whispers (no escape codes or textures)
function VM:FormatMoneyPlain(copper)
    if not copper or copper == 0 then return "0g" end
    local isNeg = copper < 0
    local absCopper = math.floor(math.abs(copper))
    local prefix = isNeg and "-" or ""
    local g = math.floor(absCopper / 10000)
    local s = math.floor((absCopper % 10000) / 100)
    local c = absCopper % 100
    local parts = {}
    if g > 0 then table.insert(parts, g .. "g") end
    if s > 0 then table.insert(parts, s .. "s") end
    if c > 0 and g == 0 then table.insert(parts, c .. "c") end
    if #parts == 0 then return "0g" end
    return prefix .. table.concat(parts, " ")
end

function VM:CalculateBankWealth()
    local inv = self.db and self.db.inventory or {}
    local gold = tonumber(inv.gold) or 0
    local tabsResult = {}
    local itemsTotal = 0

    if inv.tabs then
        local tabIndices = {}
        for tabIdx in pairs(inv.tabs) do
            table.insert(tabIndices, tonumber(tabIdx) or tabIdx)
        end
        table.sort(tabIndices, function(a, b) return tostring(a) < tostring(b) end)

        for _, tabIdx in ipairs(tabIndices) do
            local tabData = inv.tabs[tabIdx]
            if tabData and tabData.isPurchased ~= false and self:IsTabPurchased(tabIdx) then
                local tabItemCount = 0
                local tabVal = 0
                if tabData.items then
                    local itemKeys = {}
                    for k in pairs(tabData.items) do table.insert(itemKeys, k) end
                    table.sort(itemKeys, function(a, b) return tostring(a) < tostring(b) end)
                    for _, k in ipairs(itemKeys) do
                        local item = tabData.items[k]
                        if item then
                            local count = tonumber(item.count) or 1
                            tabItemCount = tabItemCount + count
                            local price = self:GetEffectiveLivePrice(item.itemID, item.itemLink or item.link, item.ahPrice) or 0
                            tabVal = tabVal + (price * count)
                        end
                    end
                end
                itemsTotal = itemsTotal + tabVal
                table.insert(tabsResult, {
                    index = tabIdx,
                    name = tabData.name or ("Tab " .. tabIdx),
                    itemCount = tabItemCount,
                    value = tabVal
                })
            end
        end
    end

    local total = gold + itemsTotal
    return {
        total = total,
        gold = gold,
        itemsTotal = itemsTotal,
        tabs = tabsResult
    }
end

function VM:GetTabRule(tabIndex)
    if not self.db.tabRules[tabIndex] then
        self.db.tabRules[tabIndex] = { mode = "FREE", percent = 50, updatedAt = 0 }
    else
        if not self.db.tabRules[tabIndex].percent or self.db.tabRules[tabIndex].percent <= 0 then
            self.db.tabRules[tabIndex].percent = 50
        end
    end
    return self.db.tabRules[tabIndex]
end

function VM:ComputeRuleSignature(guildName, tabIdx, rule)
    if not rule then return "" end
    local gName = tostring(guildName or GetGuildInfo("player") or self:GetActiveGuildKey() or "")
    local tIdx = tonumber(tabIdx) or 1
    local mode = tostring(rule.mode or "FREE")
    local pct = tonumber(rule.percent) or 50
    local uBy = tostring(rule.updatedBy or "")
    local uAt = tonumber(rule.updatedAt) or 0

    local str = string.format("%s:%d:%s:%d:%s:%d",
        gName, tIdx, mode, pct, uBy, uAt
    )
    local hash = 5381
    for i = 1, #str do
        hash = (hash * 33 + str:byte(i)) % 2147483647
    end
    return string.format("%x", hash)
end

--------------------------------------------------------------------------------
-- Guild Bank tab names: an officer suggests a name, the Guild Master approves it at the bank
-- (renamed in the game when possible). Until the game shows the new name, Vault Manager uses it.
--------------------------------------------------------------------------------
local function ScannedTabName(i)
    local t = VM.db and VM.db.inventory and VM.db.inventory.tabs and VM.db.inventory.tabs[i]
    local n = t and t.name
    return (n and n ~= "") and n or nil
end

function VM:GetTabDisplayName(i)
    i = tonumber(i) or 1
    local scanned = ScannedTabName(i)
    local alias = self.db and self.db.tabAliases and self.db.tabAliases[i]
    if alias and alias.name and alias.name ~= "" then
        -- The game name changed since the approval (renamed in the game): the game name wins
        if not scanned or scanned == alias.base or scanned == alias.name then
            return alias.name
        end
    end
    return scanned or ("Tab " .. i)
end

-- "Tab 2" for unnamed tabs, "Tab 2: Consumables" for named ones
function VM:FormatTabLabel(i)
    local name = self:GetTabDisplayName(i)
    if name == ("Tab " .. tostring(i)) then return name end
    return string.format("Tab %d: %s", tonumber(i) or 1, name)
end

function VM:GetPendingTabRename(i)
    local p = self.db and self.db.tabRenames and self.db.tabRenames[tonumber(i) or 0]
    return (p and p.name and p.name ~= "") and p or nil
end

-- Renaming Guild Bank tabs in the game is a Guild Master permission
function VM:CanRenameBankTab(i)
    if CanEditGuildTabInfo then
        local ok, res = pcall(CanEditGuildTabInfo, i)
        if ok and res ~= nil then return res and true or false end
    end
    return (IsGuildLeader and IsGuildLeader()) and true or false
end

function VM:ProposeTabRename(i, name)
    if not self:IsOfficer() then return end
    i = tonumber(i)
    if not i then return end
    name = strtrim(tostring(name or "")):sub(1, 16)
    self.db.tabRenames = self.db.tabRenames or {}
    local now = time()
    self.db.tabRenames[i] = { name = name, by = self:GetPlayerName(), at = now }
    if self.Comms and self.Comms.BroadcastTabRename then self.Comms:BroadcastTabRename(i) end
    if name == "" then
        self:Print(string.format("Rename suggestion for Tab %d removed.", i))
    else
        self:Print(string.format("Suggested renaming Tab %d to \"%s\". The Guild Master is asked to approve it at the Guild Bank.", i, name))
    end
    if self.UI then self.UI:RefreshAll() end
end

-- Guild Master at the bank: approve (rename in the game, use the name in Vault Manager) or reject
function VM:ResolveTabRename(i, approve)
    local p = self:GetPendingTabRename(i)
    if not p or not self:IsAdmin() then return end
    local now = time()
    if approve then
        local scanned = ScannedTabName(i)
        local renamed = false
        if SetGuildBankTabInfo and GetGuildBankTabInfo then
            local _, icon = GetGuildBankTabInfo(i)
            renamed = pcall(SetGuildBankTabInfo, i, p.name, icon)
        end
        self.db.tabAliases = self.db.tabAliases or {}
        self.db.tabAliases[i] = { name = p.name, base = scanned or ("Tab " .. i), at = now, by = self:GetPlayerName() }
        if self.Comms and self.Comms.BroadcastTabAlias then self.Comms:BroadcastTabAlias(i) end
        self:Print(string.format("Tab %d is now called \"%s\"%s.", i, p.name,
            renamed and "" or " in Vault Manager (rename it in the Guild Bank tab settings to change it in the game too)"))
    else
        self:Print(string.format("Rename of Tab %d to \"%s\" rejected.", i, p.name))
    end
    self.db.tabRenames[i] = { name = "", by = self:GetPlayerName(), at = now }
    if self.Comms and self.Comms.BroadcastTabRename then self.Comms:BroadcastTabRename(i) end
    if self.UI then self.UI:RefreshAll() end
end

function VM:SetTabRule(tabIndex, mode, percent)
    if not self:IsAdmin() then return end
    local pName = self:GetPlayerName()
    local pct = tonumber(percent) or 50
    local m = mode or "FREE"
    if m == "PERCENT" and (not pct or pct <= 0) then
        pct = 50
    end
    local guildName = GetGuildInfo("player") or self:GetActiveGuildKey() or ""
    local rule = {
        mode = m,
        percent = pct,
        updatedAt = time(),
        updatedBy = pName ~= "" and pName or UnitName("player") or "Officer",
        tampered = nil
    }
    rule.sig = self:ComputeRuleSignature(guildName, tabIndex, rule)
    self.db.tabRules[tabIndex] = rule
    if self.Comms then self.Comms:BroadcastTabRules() end
    if self.UI then self.UI:RefreshAll() end
end

function VM:IsTabPurchased(tabIdx)
    tabIdx = tonumber(tabIdx)
    if not tabIdx or tabIdx < 1 then return false end
    if GetNumGuildBankTabs then
        local liveTabs = GetNumGuildBankTabs()
        if liveTabs and liveTabs > 0 then
            return tabIdx <= liveTabs
        end
    end
    local inv = self.db and self.db.inventory
    if inv then
        if inv.numTabs and inv.numTabs > 0 then
            return tabIdx <= inv.numTabs
        end
        if inv.tabs and inv.tabs[tabIdx] then
            local t = inv.tabs[tabIdx]
            if t.isPurchased ~= nil then return t.isPurchased end
            if t.name == "Not purchased" then return false end
            return true
        end
    end
    return tabIdx == 1
end

function VM:ValidateTabRules()
    if not self.db or not self.db.tabRules then return end
    if not IsInGuild() or GetNumGuildMembers() == 0 then return end
    self:UpdateRosterCache()
    local guildName = GetGuildInfo("player") or self:GetActiveGuildKey() or ""
    local isLocalOfficer = self:IsAdmin()

    for i, rule in pairs(self.db.tabRules) do
        if rule then
            if not self:IsTabPurchased(i) then
                if rule.updatedBy == "System(TamperReset)" then
                    self.db.tabRules[i] = nil
                end
            else
                local updatedBy = tostring(rule.updatedBy or "")
                local cleanBy = updatedBy:match("^[^-]+") or updatedBy
                cleanBy = self:NormalizeName(cleanBy)

                if cleanBy ~= "" and cleanBy ~= "System(TamperReset)" and cleanBy ~= "Default" then
                    local expectedSig = self:ComputeRuleSignature(guildName, i, rule)
                    local hasInvalidSig = not rule.sig or rule.sig == "" or rule.sig ~= expectedSig

                    local foundInRoster = false
                    local isNonOfficer = false
                    local rKey = self:ResolveNameKey(self.db.rosterCache, cleanBy)
                    local rankIndex = rKey and self.db.rosterCache[rKey] or nil

                    if rankIndex == nil then
                        local total = GetNumGuildMembers() or 0
                        for j = 1, total do
                            local rName, _, rIndex = GetGuildRosterInfo(j)
                            if rName then
                                local rClean = rName:match("^[^-]+") or rName
                                if self:NormalizeName(rClean) == cleanBy then
                                    rankIndex = rIndex
                                    foundInRoster = true
                                    self.db.rosterCache[cleanBy] = rIndex or 99
                                    break
                                end
                            end
                        end
                    else
                        foundInRoster = true
                    end

                    if foundInRoster and rankIndex ~= nil then
                        if not self:IsAdminRank(rankIndex) then
                            isNonOfficer = true
                        end
                    end

                    local isTampered = false
                    if isNonOfficer then
                        isTampered = true
                    elseif hasInvalidSig then
                        if isLocalOfficer then
                            rule.sig = expectedSig
                            rule.tampered = nil
                        else
                            isTampered = true
                        end
                    end

                    if isTampered then
                        local resetRule = {
                            mode = "LOCKED",
                            percent = 50,
                            updatedAt = time(),
                            updatedBy = "System(TamperReset)",
                            tampered = true
                        }
                        resetRule.sig = self:ComputeRuleSignature(guildName, i, resetRule)
                        self.db.tabRules[i] = resetRule
                    else
                        rule.tampered = (rule.updatedBy == "System(TamperReset)") and true or nil
                    end
                end
            end
        end
    end
end

-- PENDING and APPROVED items still sitting in the bank are reserved, so nobody can request more than
-- the bank actually holds; PREPARED items have already been withdrawn
function VM:GetReservedCount(itemID, tabIndex)
    local reserved = 0
    for _, req in pairs(self.db.requests) do
        if (req.status == "APPROVED" or req.status == "PENDING") and not req.isGoldRequest and (req.itemID == itemID or req.itemName == itemID) then
            if not tabIndex or req.tab == tabIndex then
                reserved = reserved + (req.count or 0)
            end
        end
    end
    return reserved
end

function VM:GetRealmName()
    local realm = ""
    if GetNormalizedRealmName then
        local ok, r = pcall(GetNormalizedRealmName)
        if ok and type(r) == "string" and r ~= "" then
            realm = r
        end
    end
    if realm == "" and GetRealmName then
        local ok, r = pcall(GetRealmName)
        if ok and type(r) == "string" and r ~= "" then
            realm = r
        end
    end
    return realm
end

function VM:GetCharKey()
    local pName = self:GetPlayerName()
    if pName == "" then return "" end
    return pName
end

function VM:GetStoredGuildKeyForPlayer()
    if not VaultManagerDB or not VaultManagerDB.charGuilds then return nil end
    local pName = self:GetPlayerName()
    if pName == "" then return nil end

    if VaultManagerDB.charGuilds[pName] and VaultManagerDB.charGuilds[pName] ~= "" then
        local gKey = VaultManagerDB.charGuilds[pName]
        if gKey:sub(1, 1) == "-" then gKey = gKey:sub(2) end
        local ext = gKey:match("^.-%-(.+)$")
        if ext and ext ~= "" then gKey = ext end
        return strtrim(gKey)
    end

    for cKey, gKey in pairs(VaultManagerDB.charGuilds) do
        local cleanC = self:NormalizeName(cKey)
        if cleanC == pName and gKey and gKey ~= "" then
            local cleanG = gKey
            if cleanG:sub(1, 1) == "-" then cleanG = cleanG:sub(2) end
            local ext = cleanG:match("^.-%-(.+)$")
            if ext and ext ~= "" then cleanG = ext end
            cleanG = strtrim(cleanG)

            VaultManagerDB.charGuilds[pName] = cleanG
            if cKey ~= pName then
                VaultManagerDB.charGuilds[cKey] = nil
            end
            return cleanG
        end
    end
    return nil
end

function VM:NormalizeGuildKey(guildName)
    if not guildName or guildName == "" then return nil end
    local clean = strtrim(guildName)
    if clean:sub(1, 1) == "-" then clean = clean:sub(2) end
    local ext = clean:match("^.-%-(.+)$")
    if ext and ext ~= "" then clean = ext end
    clean = strtrim(clean)
    return clean ~= "" and clean or nil
end

function VM:MergeGuildData(target, source)
    if not target or not source or target == source then return target end

    -- 1. inventory (and vault / scanMetadata)
    local tScan = (target.inventory and target.inventory.lastScan) or 0
    local sScan = (source.inventory and source.inventory.lastScan) or 0
    local tHasTabs = target.inventory and target.inventory.tabs and next(target.inventory.tabs)
    local sHasTabs = source.inventory and source.inventory.tabs and next(source.inventory.tabs)

    if sScan > tScan or (not tHasTabs and sHasTabs) then
        target.inventory = source.inventory
    elseif tHasTabs and sHasTabs then
        target.inventory = target.inventory or { lastScan = 0, scannedBy = "", tabs = {} }
        target.inventory.tabs = target.inventory.tabs or {}
        for tabIdx, tabData in pairs(source.inventory.tabs) do
            if not target.inventory.tabs[tabIdx] then
                target.inventory.tabs[tabIdx] = tabData
            end
        end
    end
    target.vault = target.inventory
    target.scanMetadata = target.inventory

    -- 2. ledger & processedBankLogs
    target.ledger = target.ledger or {}
    if source.ledger then
        for id, tx in pairs(source.ledger) do
            if not target.ledger[id] then
                target.ledger[id] = tx
            end
        end
    end

    target.processedBankLogs = target.processedBankLogs or {}
    if source.processedBankLogs then
        for sig, val in pairs(source.processedBankLogs) do
            if not target.processedBankLogs[sig] then
                target.processedBankLogs[sig] = val
            end
        end
    end

    -- 3. mains & roster
    target.mains = target.mains or {}
    if source.mains then
        for char, entry in pairs(source.mains) do
            if not target.mains[char] then
                target.mains[char] = entry
            else
                local tUp = (type(target.mains[char]) == "table" and target.mains[char].updatedAt) or 0
                local sUp = (type(entry) == "table" and entry.updatedAt) or 0
                if sUp > tUp then
                    target.mains[char] = entry
                end
            end
        end
    end
    target.roster = target.mains

    -- 4. archivedMembers, memberClasses & rankNames
    target.archivedMembers = target.archivedMembers or {}
    if source.archivedMembers then
        for char, isArchived in pairs(source.archivedMembers) do
            if target.archivedMembers[char] == nil then
                target.archivedMembers[char] = isArchived
            end
        end
    end

    target.memberClasses = target.memberClasses or {}
    if source.memberClasses then
        for char, token in pairs(source.memberClasses) do
            if not target.memberClasses[char] then
                target.memberClasses[char] = token
            end
        end
    end

    target.rankNames = target.rankNames or {}
    if source.rankNames then
        for rIdx, rName in pairs(source.rankNames) do
            if not target.rankNames[rIdx] then
                target.rankNames[rIdx] = rName
            end
        end
    end

    -- 5. requests & fulfillments
    target.requests = target.requests or {}
    if source.requests then
        for id, req in pairs(source.requests) do
            if not target.requests[id] then
                target.requests[id] = req
            end
        end
    end
    target.fulfillments = target.requests

    -- 6. tabRules
    target.tabRules = target.tabRules or {}
    if source.tabRules then
        for i, rule in pairs(source.tabRules) do
            if not target.tabRules[i] then
                target.tabRules[i] = rule
            else
                local tUp = (target.tabRules[i] and target.tabRules[i].updatedAt) or 0
                local sUp = (rule and rule.updatedAt) or 0
                if sUp > tUp then
                    target.tabRules[i] = rule
                end
            end
        end
    end

    -- 7. uiPrefs
    target.uiPrefs = target.uiPrefs or {}
    if source.uiPrefs then
        for k, v in pairs(source.uiPrefs) do
            if target.uiPrefs[k] == nil then
                target.uiPrefs[k] = v
            end
        end
    end

    -- 8. dbEpoch
    target.dbEpoch = math.max(target.dbEpoch or 1, (source and source.dbEpoch) or 1)

    InitGuildSubTables(target)
    return target
end

function VM:MergeSplitBucketsForGuild(guildName)
    if not guildName or guildName == "" or not VaultManagerDB or not VaultManagerDB.guilds then
        return
    end
    local canonicalKey = self:NormalizeGuildKey(guildName)
    if not canonicalKey or canonicalKey == "" then return end

    local suffix = "-" .. canonicalKey
    local canonicalBucket = VaultManagerDB.guilds[canonicalKey]

    local keysToMerge = {}
    for k in pairs(VaultManagerDB.guilds) do
        if k ~= canonicalKey then
            local cleanK = k
            if cleanK:sub(1, 1) == "-" then cleanK = cleanK:sub(2) end
            local ext = cleanK:match("^.-%-(.+)$")
            if ext and ext ~= "" then cleanK = ext end
            cleanK = strtrim(cleanK)

            if cleanK == canonicalKey or k == suffix or (k:len() >= #suffix and k:sub(-#suffix) == suffix) then
                table.insert(keysToMerge, k)
            end
        end
    end

    for _, oldKey in ipairs(keysToMerge) do
        local oldBucket = VaultManagerDB.guilds[oldKey]
        if oldBucket then
            if not canonicalBucket then
                VaultManagerDB.guilds[canonicalKey] = oldBucket
                canonicalBucket = VaultManagerDB.guilds[canonicalKey]
            else
                self:MergeGuildData(canonicalBucket, oldBucket)
            end
            VaultManagerDB.guilds[oldKey] = nil

            if VaultManagerDB.charGuilds then
                for c, g in pairs(VaultManagerDB.charGuilds) do
                    local cleanG = g
                    if cleanG:sub(1, 1) == "-" then cleanG = cleanG:sub(2) end
                    local ext = cleanG:match("^.-%-(.+)$")
                    if ext and ext ~= "" then cleanG = ext end
                    cleanG = strtrim(cleanG)
                    if g == oldKey or cleanG == canonicalKey then
                        VaultManagerDB.charGuilds[c] = canonicalKey
                    end
                end
            end
        end
    end

    if canonicalBucket then
        InitGuildSubTables(canonicalBucket)
    end
end

function VM:MergeAllSplitBuckets()
    if not VaultManagerDB or not VaultManagerDB.guilds then return end
    local guildsToProcess = {}
    for k in pairs(VaultManagerDB.guilds) do
        if k and k ~= "" then
            local gName = k
            if gName:sub(1, 1) == "-" then gName = gName:sub(2) end
            local ext = gName:match("^.-%-(.+)$")
            if ext and ext ~= "" then gName = ext end
            gName = strtrim(gName)
            if gName ~= "" then
                guildsToProcess[gName] = true
            end
        end
    end

    for gName in pairs(guildsToProcess) do
        self:MergeSplitBucketsForGuild(gName)
    end
end

function VM:GetActiveGuildKey()
    VaultManagerDB = VaultManagerDB or {}
    VaultManagerDB.charGuilds = VaultManagerDB.charGuilds or {}
    VaultManagerDB.guilds = VaultManagerDB.guilds or {}

    local liveGuildName = GetGuildInfo("player")
    if liveGuildName and liveGuildName ~= "" then
        return self:NormalizeGuildKey(liveGuildName)
    end

    local storedKey = self:GetStoredGuildKeyForPlayer()
    if storedKey and storedKey ~= "" then
        return self:NormalizeGuildKey(storedKey)
    end

    return nil
end

function VM:SwitchGuildContext(triggerEvent)
    VaultManagerDB = VaultManagerDB or {}
    VaultManagerDB.guilds = VaultManagerDB.guilds or {}
    VaultManagerDB.charGuilds = VaultManagerDB.charGuilds or {}
    VaultManagerDB.uiPrefs = VaultManagerDB.uiPrefs or {}
    for k, v in pairs(DEFAULT_UI_PREFS) do
        if VaultManagerDB.uiPrefs[k] == nil then
            VaultManagerDB.uiPrefs[k] = v
        end
    end

    local pName = self:GetPlayerName()
    local charKey = pName

    if pName ~= "" then
        for cKey, gKey in pairs(VaultManagerDB.charGuilds) do
            local cleanC = self:NormalizeName(cKey)
            if cleanC == pName then
                local cleanG = gKey
                if cleanG:sub(1, 1) == "-" then cleanG = cleanG:sub(2) end
                local ext = cleanG:match("^.-%-(.+)$")
                if ext and ext ~= "" then cleanG = ext end
                cleanG = strtrim(cleanG)

                if not VaultManagerDB.charGuilds[pName] or VaultManagerDB.charGuilds[pName] == "" then
                    VaultManagerDB.charGuilds[pName] = cleanG
                end
                if cKey ~= pName then
                    VaultManagerDB.charGuilds[cKey] = nil
                end
            end
        end
    end

    self:MergeAllSplitBuckets()

    local liveGuildName = GetGuildInfo("player")
    local guildKey = nil

    if liveGuildName and liveGuildName ~= "" then
        local gName = strtrim(liveGuildName)
        if gName ~= "" then
            self:MergeSplitBucketsForGuild(gName)
            guildKey = self:NormalizeGuildKey(gName)
        end
    else
        local storedKey = self:GetStoredGuildKeyForPlayer()
        if storedKey and storedKey ~= "" then
            local gName = storedKey
            if gName:sub(1, 1) == "-" then gName = gName:sub(2) end
            local ext = gName:match("^.-%-(.+)$")
            if ext and ext ~= "" then gName = ext end
            gName = strtrim(gName)
            if gName ~= "" then
                self:MergeSplitBucketsForGuild(gName)
                guildKey = self:NormalizeGuildKey(gName)
            end
        end
    end

    local isLoginEvent = (triggerEvent == "ADDON_LOADED" or triggerEvent == "PLAYER_LOGIN" or triggerEvent == "PLAYER_ENTERING_WORLD")

    if not guildKey or guildKey == "" then
        if not isLoginEvent and triggerEvent == "PLAYER_GUILD_UPDATE" and not IsInGuild() then
            if charKey ~= "" then
                VaultManagerDB.charGuilds[charKey] = nil
            end
        end

        if isLoginEvent and not guildKey then
            for gK, _ in pairs(VaultManagerDB.guilds) do
                if gK and gK ~= "" then
                    local gName = gK
                    if gName:sub(1, 1) == "-" then gName = gName:sub(2) end
                    local ext = gName:match("^.-%-(.+)$")
                    if ext and ext ~= "" then gName = ext end
                    guildKey = strtrim(gName)
                    break
                end
            end
        end

        if not guildKey or guildKey == "" then
            VM.isUnguilded = true
            VM.db = {
                inventory = { lastScan = 0, scannedBy = "", tabs = {} },
                vault = { lastScan = 0, scannedBy = "", tabs = {} },
                tabRules = {},
                requests = {},
                fulfillments = {},
                ledger = {},
                processedBankLogs = {},
                mains = {},
                roster = {},
                rosterCache = {},
                memberClasses = {},
                rankNames = {},
                archivedMembers = {},
                dbEpoch = 1,
                uiPrefs = VaultManagerDB.uiPrefs,
                scanMetadata = { lastScan = 0, scannedBy = "", tabs = {} },
            }
            InitGuildSubTables(VM.db)
            if self.Minimap and self.Minimap.SyncVisibility then self.Minimap:SyncVisibility() end
            if self.UI then self.UI:RefreshAll() end
            return
        end
    end

    VM.isUnguilded = false
    if charKey ~= "" then
        VaultManagerDB.charGuilds[charKey] = guildKey
    end

    if not VaultManagerDB.guilds[guildKey] then
        if VaultManagerDB.inventory and (VaultManagerDB.inventory.lastScan > 0 or (VaultManagerDB.inventory.tabs and next(VaultManagerDB.inventory.tabs))) then
            VaultManagerDB.guilds[guildKey] = {
                dbEpoch = VaultManagerDB.dbEpoch or 1,
                inventory = VaultManagerDB.inventory,
                vault = VaultManagerDB.vault or VaultManagerDB.inventory,
                tabRules = VaultManagerDB.tabRules or {},
                requests = VaultManagerDB.requests or {},
                fulfillments = VaultManagerDB.fulfillments or VaultManagerDB.requests,
                ledger = VaultManagerDB.ledger or {},
                processedBankLogs = VaultManagerDB.processedBankLogs or {},
                mains = VaultManagerDB.mains or {},
                roster = VaultManagerDB.roster or VaultManagerDB.mains,
                rosterCache = VaultManagerDB.rosterCache or {},
                archivedMembers = VaultManagerDB.archivedMembers or {},
                activeReturn = VaultManagerDB.activeReturn,
                uiPrefs = VaultManagerDB.uiPrefs,
                scanMetadata = VaultManagerDB.scanMetadata or VaultManagerDB.inventory,
            }
            VaultManagerDB.inventory = nil
            VaultManagerDB.vault = nil
            VaultManagerDB.ledger = nil
            VaultManagerDB.requests = nil
            VaultManagerDB.fulfillments = nil
            VaultManagerDB.tabRules = nil
            VaultManagerDB.mains = nil
            VaultManagerDB.roster = nil
            VaultManagerDB.processedBankLogs = nil
            VaultManagerDB.rosterCache = nil
            VaultManagerDB.scanMetadata = nil
        else
            VaultManagerDB.guilds[guildKey] = {
                dbEpoch = 1,
                inventory = { lastScan = 0, scannedBy = "", tabs = {} },
                vault = { lastScan = 0, scannedBy = "", tabs = {} },
                tabRules = {},
                requests = {},
                fulfillments = {},
                ledger = {},
                processedBankLogs = {},
                mains = {},
                roster = {},
                rosterCache = {},
                archivedMembers = {},
                uiPrefs = VaultManagerDB.uiPrefs,
                scanMetadata = { lastScan = 0, scannedBy = "", tabs = {} },
            }
        end
        InitGuildSubTables(VaultManagerDB.guilds[guildKey])
    end

    VM.db = VaultManagerDB.guilds[guildKey]
    InitGuildSubTables(VM.db)
    self:InvalidateNameIndex()
    self:ValidateTabRules()
    if self.Ledger and self.Ledger.CleanupDuplicates then
        self.Ledger:CleanupDuplicates()
    end
    if self.Minimap and self.Minimap.SyncVisibility then
        self.Minimap:SyncVisibility()
    end
    if self.UI then self.UI:RefreshAll() end
end

-- Top-level slash command registration before UI:Init()
SLASH_VAULTMANAGER1 = "/vm"
SLASH_VAULTMANAGER2 = "/vaultmanager"
SlashCmdList["VAULTMANAGER"] = function(msg)
    local args = { strsplit(" ", strtrim(msg or "")) }
    local cmd = (args[1] or ""):lower()
    if cmd == "scan" then
        if VM.BankScanner then VM.BankScanner:ForceScan() end
        print("|cff00ccff[Vault Manager]|r Manual Guild Bank scan triggered.")
    elseif cmd == "diag" then
        local S = VM.BankScanner
        local p = function(k, v) print(string.format("  %s: |cffffff00%s|r", k, tostring(v))) end
        print("|cff00ccff[Vault Manager Diagnostics]|r")
        p("Build", VM.BUILD or ("release " .. tostring(VM:GetAddonVersion())))
        p("Item API", string.format("GetItemInfo %s, C_Item.GetItemInfo %s, GetItemInfoInstant %s, C_Item.RequestLoad %s, ChatEdit_InsertLink %s, ChatFrameUtil %s",
            tostring(GetItemInfo ~= nil), tostring(C_Item ~= nil and C_Item.GetItemInfo ~= nil), tostring(GetItemInfoInstant ~= nil),
            tostring(C_Item ~= nil and C_Item.RequestLoadItemDataByID ~= nil), tostring(ChatEdit_InsertLink ~= nil), tostring(ChatFrameUtil ~= nil)))
        p("Bank open (detected)", S and S:IsBankOpen())
        p("Bank open reason", S and S.bankOpenReason)
        p("Last bank activity (s ago)", S and S.lastBankActivityAt and string.format("%.1f", GetTime() - S.lastBankActivityAt) or "never")
        p("Scan state", S and S.scanState)
        p("Withdrawing", VM.Fulfillment and VM.Fulfillment.isWithdrawing)
        p("Officer / Admin / GM", tostring(VM:IsOfficer()) .. " / " .. tostring(VM:IsAdmin()) .. " / " .. tostring(VM:IsGuildMaster()))
        local approver = VM.Comms and VM.Comms.GetEpochApprover and VM.Comms:GetEpochApprover()
        p("Data epoch", string.format("%s (reset approved by %s)", tostring(VM.db and VM.db.dbEpoch), approver or "|cffff5555nobody stored|r"))
        p("Player / canonical", VM:GetPlayerName() .. " / " .. VM:CanonicalActor(VM:GetPlayerName()))
        p("Sync protocol", "v" .. tostring(VM.VERSION))
        p("Tabs / money log index", tostring(GetNumGuildBankTabs and GetNumGuildBankTabs()) .. " / " .. tostring((MAX_GUILDBANK_TABS or 8) + 1))
        p("Comms queue (high/low)", VM.Comms and VM.Comms.GetQueueSizes and string.format("%d/%d", VM.Comms:GetQueueSizes()) or "?")
        if VM.Comms and VM.Comms.sendStats then
            local st = VM.Comms.sendStats
            local parts = {}
            for cmd, n in pairs(st.byCmd) do parts[#parts + 1] = cmd .. " " .. n end
            table.sort(parts)
            local mins = (st.since > 0) and math.max(1, math.floor((time() - st.since) / 60)) or 0
            p("Sync messages sent", string.format("%d in %d min (throttled %d): %s", st.sent, mins, st.throttled, table.concat(parts, ", ")))
        end
        if VM.Ledger and VM.Ledger.GetHeldCash then
            p("Held member payments", VM:FormatMoneyPlain(VM.Ledger:GetHeldCash(VM:GetPlayerName())))
        end
    elseif cmd == "perf" then
        if (args[2] or ""):lower() == "reset" then
            VM:ResetPerf()
            print("|cff00ccff[Vault Manager]|r Performance counters reset.")
        else
            VM:PrintPerf()
        end
    elseif cmd == "debug" then
        print("|cff00ccff[Vault Manager Debug Log (last 15)]|r")
        local startIdx = math.max(1, #VM.debugLog - 14)
        for i = startIdx, #VM.debugLog do
            print("  " .. VM.debugLog[i])
        end
    elseif cmd == "reset" then
        if VM.db and VM.db.uiPrefs then
            VM.db.uiPrefs.uiScale = 1.0
            VM.db.uiPrefs.windowPos = nil
            VM.db.uiPrefs.showMinimap = true
        end
        if VM.Minimap and VM.Minimap.ResetPosition then
            VM.Minimap:ResetPosition()
        end
        local f = _G["VaultManagerMainFrame"]
        if f then
            f:SetScale(1.0)
            f:ClearAllPoints()
            f:SetPoint("CENTER", UIParent, "CENTER", 0, 0)
            if not f:IsShown() then
                f:Show()
            end
        end
        if VM.UI and VM.UI.RefreshAll then
            VM.UI:RefreshAll()
        end
        print("|cff00ccff[Vault Manager]|r UI scale, window position, and minimap button reset.")
    elseif cmd == "resetlocal" then
        if VM.db then
            VM.db.inventory = { lastScan = 0, scannedBy = "", tabs = {} }
            VM.db.vault = VM.db.inventory
            VM.db.ledger = {}
            VM.db.txAliases = {}
            VM.db.bankLog = nil
            VM.db.processedBankLogs = {}
            VM.db.requests = {}
            VM.db.fulfillments = VM.db.requests
        end
        print("|cff00ccff[Vault Manager]|r Local cache reset. (Not broadcasted to guild).")
        if VM.UI then VM.UI:RefreshAll() end
    elseif cmd == "bankcheck" then
        if VM.UI and VM.UI.OpenBankCheck then VM.UI:OpenBankCheck() end
    elseif cmd == "hidden" or cmd == "deleted" then
        -- List Ledger entries officers hid recently, numbered for /vm restore (also: Ledger > Show hidden)
        local hours = tonumber(args[2]) or 24
        local list = VM.Ledger:GetRecentlyDeleted(hours)
        VM.lastDeletedList = list
        print(string.format("|cff00ccff[Vault Manager]|r %d Ledger entries hidden in the last %d hours:", #list, hours))
        for i, tx in ipairs(list) do
            local what
            if tx.itemLink == "GOLD" or tx.itemID == 0 then
                what = VM:FormatMoney((tx.unitPriceAtTime or 0) * (tx.count or 1))
            else
                what = string.format("%dx %s", tonumber(tx.count) or 1, tx.itemName or "?")
            end
            print(string.format("  |cffffff00%d.|r %s %s %s: %s |cff999999(hidden %s)|r", i,
                date("%d/%m %H:%M", tx.timestamp or 0), tx.type or "?", tostring(tx.player), what,
                date("%d/%m %H:%M", tx.updatedAt or 0)))
        end
        if #list > 0 then
            print("  Type |cffffff00/vm restore <number>|r to bring an entry back for everyone.")
        end
    elseif cmd == "restore" then
        local n = tonumber(args[2])
        local tx = VM.lastDeletedList and n and VM.lastDeletedList[n]
        if not VM:IsOfficer() then
            print("|cff00ccff[Vault Manager]|r Only officers can restore Ledger entries.")
        elseif not tx then
            print("|cff00ccff[Vault Manager]|r Run |cffffff00/vm hidden|r first, then |cffffff00/vm restore <number>|r.")
        elseif VM.Ledger:RestoreTransaction(tx.id) then
            print(string.format("|cff00ccff[Vault Manager]|r Restored entry %d (%s %s).", n, tx.type or "?", tx.itemName or ""))
        else
            print("|cff00ccff[Vault Manager]|r That entry is no longer hidden.")
        end
    elseif cmd == "resetguild" then
        -- Same two-step flow as Settings: typed confirmation, then Guild Master approval
        if VM.UI and VM.UI.ShowResetGuildConfirm then
            VM.UI:ShowResetGuildConfirm()
        else
            VM:RequestGuildReset()
        end
    else
        if VM.UI then VM.UI:Toggle() end
    end
end

local guildEventFrame = CreateFrame("Frame")
guildEventFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
guildEventFrame:RegisterEvent("PLAYER_GUILD_UPDATE")
guildEventFrame:SetScript("OnEvent", function(_, event)
    if event == "PLAYER_ENTERING_WORLD" then
        VM:UpdateRosterCache()
    end
    if event == "PLAYER_GUILD_UPDATE" and VM.SwitchGuildContext then
        VM:SwitchGuildContext(event)
    end
    if C_Timer and C_Timer.After then
        C_Timer.After(0.5, function()
            VM:UpdateRosterCache()
            if VM.SwitchGuildContext then
                VM:SwitchGuildContext(event)
            end
        end)
    else
        VM:UpdateRosterCache()
        if VM.SwitchGuildContext then
            VM:SwitchGuildContext(event)
        end
    end
end)

local rosterUpdatePending = false

local initFrame = CreateFrame("Frame")
initFrame:RegisterEvent("ADDON_LOADED")
initFrame:RegisterEvent("PLAYER_LOGIN")
initFrame:RegisterEvent("GUILD_ROSTER_UPDATE")
initFrame:SetScript("OnEvent", function(_, event, arg1)
    if event == "ADDON_LOADED" and arg1 == ADDON_NAME then
        VaultManagerDB = VaultManagerDB or {}
        DeepCopyDefaults(VaultManagerDB, DEFAULT_DB)
        VaultManagerDB.guilds = VaultManagerDB.guilds or {}
        for _, gTable in pairs(VaultManagerDB.guilds) do
            InitGuildSubTables(gTable)
        end
        VM:SwitchGuildContext("ADDON_LOADED")
        VM:MigrateMainsFormat()

        -- Purge any old 0g or invalid unattributed gold ledger entries
        if VM.db.ledger then
            for id, tx in pairs(VM.db.ledger) do
                if tx and (tx.itemLink == "GOLD" or tx.itemID == 0) and (not tx.unitPriceAtTime or tx.unitPriceAtTime <= 0 or tx.count == 0) then
                    VM.db.ledger[id] = nil
                end
            end
        end

        -- v1.3.0 Migration: Purge duplicate Guild Bank log entries sharing same tab, type, player, item/gold, count, and calendar day
        if not VM.db.migrationVersion or VM.db.migrationVersion < 130 then
            if VM.db.ledger then
                local seenLogs = {}
                for id, tx in pairs(VM.db.ledger) do
                    if tx and tx.timestamp then
                        local dayKey = date("%Y-%m-%d", tx.timestamp)
                        local isGold = (tx.itemID == 0 or tx.itemLink == "GOLD")
                        local itemKey = isGold and ("GOLD:" .. tostring((tx.unitPriceAtTime or 0) * (tx.count or 1))) or ((tx.itemID and tx.itemID > 0) and tostring(tx.itemID) or tostring(tx.itemLink or "GOLD"))
                        local sig = string.format("%s:%s:%s:%s:%s:%s", tostring(tx.tab or 1), tostring(tx.type or "IN"), tostring(tx.player or ""), itemKey, tostring(tx.count or 1), dayKey)
                        if seenLogs[sig] then
                            VM.db.ledger[id] = nil
                        else
                            seenLogs[sig] = id
                        end
                    end
                end
            end
            VM.db.migrationVersion = 130
        end

        -- v1.3.1 Migration (v131): Purge duplicate Guild Bank entries within 48-hour rolling window, keeping earliest entry
        if not VM.db.migrationVersion or VM.db.migrationVersion < 131 then
            if VM.db.ledger then
                local groups = {}
                for id, tx in pairs(VM.db.ledger) do
                    if tx and tx.type == "IN" and tx.timestamp then
                        local isGold = (tx.itemID == 0 or tx.itemLink == "GOLD")
                        local itemKey = isGold and ("GOLD:" .. tostring((tx.unitPriceAtTime or 0) * (tx.count or 1))) or ((tx.itemID and tx.itemID > 0) and tostring(tx.itemID) or tostring(tx.itemLink or tx.itemName or "GOLD"))
                        local groupKey = string.format("%s:%s:%s:%s:%d", tostring(tx.tab or 1), tostring(tx.type), tostring(tx.player or ""), itemKey, tonumber(tx.count or 1))
                        groups[groupKey] = groups[groupKey] or {}
                        table.insert(groups[groupKey], { id = id, tx = tx })
                    end
                end

                for _, entries in pairs(groups) do
                    table.sort(entries, function(a, b) return (a.tx.timestamp or 0) < (b.tx.timestamp or 0) end)
                    local kept = {}
                    for _, entry in ipairs(entries) do
                        local isDuplicate = false
                        for _, keptTx in ipairs(kept) do
                            if math.abs((entry.tx.timestamp or 0) - (keptTx.timestamp or 0)) <= 172800 then
                                isDuplicate = true
                                break
                            end
                        end
                        if isDuplicate then
                            VM.db.ledger[entry.id] = nil
                        else
                            table.insert(kept, entry.tx)
                        end
                    end
                end
            end
            VM.db.migrationVersion = 131
        end

        -- 48-hour rolling ledger duplication cleanup across all transaction types
        if VM.Ledger and VM.Ledger.CleanupDuplicates then
            VM.Ledger:CleanupDuplicates()
        end
    elseif event == "PLAYER_LOGIN" then
        if C_ChatInfo and C_ChatInfo.RegisterAddonMessagePrefix then
            C_ChatInfo.RegisterAddonMessagePrefix(VM.PREFIX)
        elseif RegisterAddonMessagePrefix then
            RegisterAddonMessagePrefix(VM.PREFIX)
        end

        VM:SwitchGuildContext("PLAYER_LOGIN")
        -- Bank log numberings that could not be lined up before (e.g. a line first read without the
        -- player's name) are merged now; peers learn the result through the normal sync
        if VM.BankLog and VM.BankLog.ReconcileAll and VM.db then
            pcall(function() VM.BankLog:ReconcileAll(true) end)
        end
        if VM.Ledger and VM.Ledger.CleanupDuplicates then
            VM.Ledger:CleanupDuplicates()
        end
        -- Officers: book a tab purchase only once (also cleans up older double entries)
        if C_Timer and C_Timer.After then
            C_Timer.After(20, function()
                -- Again once the guild's data is surely loaded (idempotent)
                if VM.db and VM.BankLog and VM.BankLog.ReconcileAll then
                    pcall(function() VM.BankLog:ReconcileAll(true) end)
                end
                if VM.db and VM.Ledger and VM.Ledger.MergeTabPurchaseDuplicates then
                    pcall(function() VM.Ledger:MergeTabPurchaseDuplicates() end)
                end
                if VM.db and VM.Ledger and VM.Ledger.ReconcileHeldDeposits then
                    pcall(function() VM.Ledger:ReconcileHeldDeposits() end)
                end
            end)
        end

        if IsInGuild() then
            if C_GuildInfo and C_GuildInfo.GuildRoster then
                C_GuildInfo.GuildRoster()
            elseif GuildRoster then
                GuildRoster()
            end
        end

        VM.BankScanner:Init()
        VM.Comms:Init()
        VM.Fulfillment:Init()
        if VM.Needs then VM.Needs:Init() end
        VM.UI:Init()
        pcall(function() VM:InstallPerfProbes() end)

        if VM.Ledger and VM.Ledger.CompactMonthlyHistory then
            VM.Ledger:CompactMonthlyHistory()
        end

        if VM.BUILD then
            print("|cff00ccff[Vault Manager]|r Loaded (build " .. tostring(VM.BUILD) .. "). Type |cffffff00/vm|r to open.")
        end
    elseif event == "GUILD_ROSTER_UPDATE" then
        if not rosterUpdatePending then
            rosterUpdatePending = true
            local function HandleRosterUpdate()
                rosterUpdatePending = false
                if VM.isUnguilded and IsInGuild() and VM.SwitchGuildContext then
                    VM:SwitchGuildContext("GUILD_ROSTER_UPDATE")
                end
                VM:UpdateRosterCache()
                VM:ValidateTabRules()
                VM:SyncOfficerRanksFromGame()
                local f = _G["VaultManagerMainFrame"]
                if f and f:IsShown() and VM.UI then
                    VM.UI:RefreshAll()
                end
            end
            if C_Timer and C_Timer.After then
                C_Timer.After(0.5, HandleRosterUpdate)
            else
                HandleRosterUpdate()
            end
        end
    end
end)
