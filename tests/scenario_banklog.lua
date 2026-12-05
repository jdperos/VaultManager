-- Bank log mirror: the visible log is lined up with the lines already recorded (by position, like a
-- diff), so identical stacks are never confused; the same line gets the same entry on every client.
local M = dofile((arg[0]:match("^(.*[/\\])") or "") .. "wowmock.lua")
local function say(...) io.write(table.concat({...}, " "), "\n") end
local function check(label, cond) say(cond and "  OK  " or "  FAIL", label) end
local VM = M.load(arg[1], { "Core.lua", "BankScanner.lua", "Comms.lua", "Ledger.lua", "Fulfillment.lua", "Delivery.lua", "Ranking.lua", "Minimap.lua", "UI.lua" })
M.fire("ADDON_LOADED", "VaultManager"); M.fire("PLAYER_LOGIN"); M.fire("PLAYER_ENTERING_WORLD", true, false); M.advance(6)
VM:SetOfficerRank(2, true)
VM.db.inventory.lastScan = 1
local HOUR, DAY = 3600, 86400

local SILK = "|cffffffff|Hitem:4306::::::::60:::::|h[Silk Cloth]|h|r"
local BOLT = "|cffffffff|Hitem:4339::::::::60:::::|h[Bolt of Silk Cloth]|h|r"
local WOOL = "|cffffffff|Hitem:2592::::::::60:::::|h[Wool Cloth]|h|r"
local SHARD = "|cff1eff00|Hitem:10978::::::::60:::::|h[Small Glimmering Shard]|h|r"
local ME = "Pruddlebuns Lomax"

-- What the bank really holds, and a vault scan of it (as the scanner does before reading the logs)
local trueInv, invScans = {}, 0
local function put(kind, who, link, count)
    table.insert(M.bank.log[1], { type = kind, name = who, link = link, count = count, at = M.epoch })
    local id = tonumber(link:match("item:(%d+)"))
    trueInv[id] = (trueInv[id] or 0) + ((kind == "deposit") and count or -count)
end
local function vaultScan()
    invScans = invScans + 1
    local list = {}
    for id, n in pairs(trueInv) do list[id] = { itemID = id, name = "Item " .. id, count = n } end
    VM.db.inventory = { lastScan = M.epoch + invScans, gold = 0, tabs = { [1] = { items = list } } }
end
local function putGold(kind, who, amount) table.insert(M.bank.moneylog, { type = kind, name = who, amount = amount, at = M.epoch }) end
-- The game lists the log oldest first and keeps only the newest lines
local function cap(n) while #M.bank.log[1] > n do table.remove(M.bank.log[1], 1) end end
local function scan() VM.BankScanner:ScanLogs(); VM.BankScanner:ScanMoneyLogs() end
local function live(pred) local n = 0 for _, tx in pairs(VM.db.ledger) do if not tx.deleted and pred(tx) then n = n + 1 end end return n end
local function items(id, typ) return live(function(tx) return tx.itemID == id and tx.type == typ end) end
local function allLineIds() for _, tx in pairs(VM.db.ledger) do if tx.itemID == 4306 and not VM:IsLineTxId(tx.id) then return false end end return true end

-- 1) Your Silk sequence: seven deposits over several scans, four withdrawals, the bolt
local t0 = M.epoch
put("deposit", ME, SILK, 20); scan()
put("deposit", ME, SILK, 20); put("deposit", ME, SILK, 20); scan()
put("deposit", ME, SILK, 20); put("deposit", ME, SILK, 20); scan()
put("deposit", ME, WOOL, 20); put("deposit", ME, SILK, 20); put("deposit", ME, SILK, 20); scan()
check("seven identical silk deposits recorded", items(4306, "IN") == 7)
M.epoch = M.epoch + 600
for i = 1, 4 do put("withdraw", ME, SILK, 20) end
scan()
put("deposit", ME, BOLT, 20); scan()
check("four withdrawals and the bolt recorded", items(4306, "OUT") == 4 and items(4339, "IN") == 1)
check("entries carry their line's id", allLineIds())
for _, later in ipairs({ 30 * 60, 1 * HOUR + 59 * 60, 2 * HOUR + 1, DAY, 3 * DAY }) do
    M.epoch = t0 + later
    scan()
end
check("rescans minutes, hours and days later add nothing", items(4306, "IN") == 7 and items(4306, "OUT") == 4 and items(2592, "IN") == 1)

-- 2) The same deposit again, identical to the newest line: one more, not zero
M.epoch = M.epoch + 60
put("deposit", ME, SILK, 20); scan()
put("deposit", ME, SILK, 20); scan()
check("identical deposits in a row each recorded", items(4306, "IN") == 9)

-- 3) The log scrolls (25 lines) while more identical stacks arrive: soon the whole visible log is
--    one repeating pattern, and only the bank's contents tell how many lines are new
vaultScan(); scan()
for i = 1, 30 do
    put("deposit", ME, SHARD, 9)
    put("withdraw", ME, SILK, 20)
    cap(25)
    if i % 3 == 0 then vaultScan(); scan() end
end
vaultScan(); scan()
check("scrolling log: every one of 30 shard deposits recorded once", items(10978, "IN") == 30)
check("scrolling log: every one of 30 identical silk withdrawals recorded once", items(4306, "OUT") == 34)

-- 4) Gold: the same amount twice in a row
putGold("deposit", ME, 100000); scan()
putGold("deposit", ME, 100000); scan()
check("two identical gold deposits recorded", live(function(tx) return tx.itemLink == "GOLD" and tx.type == "IN" end) == 2)

-- 5) Hide an entry: it stays hidden and is not imported again; restore brings it back
local someId
for id, tx in pairs(VM.db.ledger) do if tx.itemID == 4339 then someId = id end end
VM.Ledger:DeleteTransaction(someId)
M.epoch = M.epoch + 60
scan()
check("hidden line not re-imported", items(4339, "IN") == 0)
VM.Ledger:RestoreTransaction(someId)
check("restored", items(4339, "IN") == 1)

-- 6) A second client learns the mirror by sync, then scans the same log: nothing new
-- Run fn and collect everything it sends, waiting until the throttled send queue is empty
local function captureSent(fn)
    M.sent = {}
    fn()
    local last, quiet = -1, 0
    while quiet < 3 do
        M.advance(15)
        if #M.sent == last then quiet = quiet + 1 else quiet = 0 end
        last = #M.sent
    end
    local out = M.sent
    M.sent = {}
    return out
end
local function replay(msgs, sender)
    for _, m in ipairs(msgs) do M.fire("CHAT_MSG_ADDON", "VMGR_V1", m, "GUILD", sender) end
end
local function freshClient()
    VM.db.ledger = {}; VM.db.txAliases = {}; VM.db.bankLog = nil
end
local snapshotCounts = { items(4306, "IN"), items(4306, "OUT"), items(10978, "IN") }
local all = captureSent(function() VM.Comms:BroadcastLedgerSync(0) end)
freshClient()
replay(all, "Raidboss Lead")
check("second client received everything", items(4306, "IN") == snapshotCounts[1] and items(4306, "OUT") == snapshotCounts[2])
local before = 0 for _ in pairs(VM.db.ledger) do before = before + 1 end
scan()
local after = 0 for _ in pairs(VM.db.ledger) do after = after + 1 end
check("second client's scan adds nothing", after == before and items(10978, "IN") == snapshotCounts[3])

-- 7) Two clients start numbering the same log independently (both scan before any sync):
--    once their lines meet, the copies under one numbering are hidden and the counts are right
M.bank.log[1] = {}
M.bank.moneylog = {}
freshClient()
for i = 1, 5 do put("deposit", ME, SILK, 20) end
put("withdraw", "Raidboss Lead", WOOL, 20)
for i = 1, 3 do put("deposit", ME, SHARD, 9) end
local msgsA = captureSent(function() scan() end)
local idsA = {} for id in pairs(VM.db.ledger) do idsA[id] = true end
freshClient()
local msgsB = captureSent(function() scan() end)
check("client B booked its own copies", items(4306, "IN") == 5)
replay(msgsA, "Raidboss Lead")
check("after meeting: silk counted once", items(4306, "IN") == 5)
check("after meeting: shards and wool counted once", items(10978, "IN") == 3 and items(2592, "OUT") == 1)
local streams = 0 for _ in pairs(VM.db.bankLog.streams.T1) do streams = streams + 1 end
check("one numbering left", streams == 1)
-- The other side reaches the same result when B's lines reach A
local liveB = {} for id, tx in pairs(VM.db.ledger) do if not tx.deleted then liveB[id] = true end end
freshClient()
replay(msgsA, "Raidboss Lead")
replay(msgsB, "Kaiju Peer")
local same = true
for id, tx in pairs(VM.db.ledger) do if (not tx.deleted) ~= (liveB[id] == true) then same = false end end
for id in pairs(liveB) do if not VM.db.ledger[id] or VM.db.ledger[id].deleted then same = false end end
check("both clients keep the same entries", same and items(4306, "IN") == 5)
-- Any arrival order gives the same result
local function liveSet() local t = {} for id, tx in pairs(VM.db.ledger) do if not tx.deleted then t[id] = true end end return t end
local function sameSet(a, b) for k in pairs(a) do if not b[k] then return false end end for k in pairs(b) do if not a[k] then return false end end return true end
local reference = liveSet()
freshClient(); replay(msgsB, "Kaiju Peer"); replay(msgsA, "Raidboss Lead")
check("reverse arrival order: same entries", sameSet(liveSet(), reference))
freshClient()
for i = 1, math.max(#msgsA, #msgsB) do
    if msgsA[i] then replay({ msgsA[i] }, "Raidboss Lead") end
    if msgsB[i] then replay({ msgsB[i] }, "Kaiju Peer") end
end
check("interleaved arrival order: same entries", sameSet(liveSet(), reference))
freshClient()
for i = #msgsA, 1, -1 do replay({ msgsA[i] }, "Raidboss Lead") end
for i = #msgsB, 1, -1 do replay({ msgsB[i] }, "Kaiju Peer") end
check("each client's messages backwards: same entries", sameSet(liveSet(), reference))

-- The second client scanned later and saw three more lines: those stay, nothing is doubled
M.bank.log[1] = {}
freshClient()
for i = 1, 4 do put("deposit", ME, SILK, 20) end
put("deposit", ME, BOLT, 20)
local early = captureSent(function() scan() end)
freshClient()
put("deposit", ME, SILK, 20); put("withdraw", ME, SILK, 20); put("deposit", ME, SILK, 20)
local late = captureSent(function() scan() end)
replay(early, "Raidboss Lead")
check("later client keeps the extra lines: 6 silk in, 1 out", items(4306, "IN") == 6 and items(4306, "OUT") == 1 and items(4339, "IN") == 1)
freshClient(); replay(late, "Kaiju Peer"); replay(early, "Raidboss Lead")
check("same from a third client", items(4306, "IN") == 6 and items(4306, "OUT") == 1 and items(4339, "IN") == 1)

-- 8) Bank check: your real log after a guild reset (early cloth lines already scrolled off)
freshClient()
M.bank.log[1] = {}; M.bank.moneylog = {}
local LME = "|cff1eff00|Hitem:10938::::::::60:::::|h[Lesser Magic Essence]|h|r"
for _, l in ipairs({
    { "deposit", SHARD, 9 }, { "deposit", LME, 5 }, { "withdraw", SILK, 20 }, { "withdraw", SILK, 20 },
    { "withdraw", SILK, 20 }, { "withdraw", SILK, 20 }, { "deposit", BOLT, 20 }, { "deposit", SILK, 20 },
    { "withdraw", SILK, 20 }, { "deposit", SILK, 20 } }) do
    put(l[1], ME, l[2], l[3])
end
scan()
VM.db.inventory = { lastScan = M.epoch, gold = 0, tabs = { [1] = { items = {
    [4306] = { itemID = 4306, name = "Silk Cloth", count = 80 },
    [4339] = { itemID = 4339, name = "Bolt of Silk Cloth", count = 20 },
    [2592] = { itemID = 2592, name = "Wool Cloth", count = 40 },
    [10978] = { itemID = 10978, name = "Small Glimmering Shard", count = 9 },
    [10938] = { itemID = 10938, name = "Lesser Magic Essence", count = 5 },
} } } }
local chk = VM.BankLog:GetBankCheck()
local byName = {} for _, r in ipairs(chk and chk.rows or {}) do byName[r.name] = r.diff end
check("bank check finds 7 silk and 2 wool deposits missing, nothing else",
    chk and not chk.stale and byName["Silk Cloth"] == 140 and byName["Wool Cloth"] == 40 and #chk.rows == 2)
VM.BankLog:AddMissing("4306", 140, ME)
VM.BankLog:AcceptAsStock("2592", 40)
chk = VM.BankLog:GetBankCheck()
check("after adding the missing silk and accepting the wool: nothing left", chk and #chk.rows == 0)
check("the added silk is in the Ledger", items(4306, "IN") == 3)
-- Hiding the added entry makes the difference show again
for id, tx in pairs(VM.db.ledger) do if tx.note == "Added from the bank check" then VM.Ledger:DeleteTransaction(id) end end
chk = VM.BankLog:GetBankCheck()
check("hidden added entry is not counted", chk and #chk.rows == 1)

-- The Ledger shows the bank check only when something is off; the window fixes it
VM.UI:Toggle(); VM.UI:SelectTab(3); M.advance(1)
local p3 = _G["VaultManagerMainFrame"].panels[3]
check("Ledger shows the bank check button for the open issue", p3.bankCheckBtn:IsShown())
VM.UI:OpenBankCheck(); M.advance(1)
local bc = _G["VaultManagerBankCheck"]
check("bank check window lists it", bc and bc.rows[1]:IsShown() and bc.rows[1].data and bc.rows[1].data.diff == 140)
bc.rows[1].stockBtn:Click()
check("starting stock clears it and the button goes away", not bc.rows[1]:IsShown() and not p3.bankCheckBtn:IsShown())
-- Show hidden lists the hidden entry; Restore brings it back for everyone
p3.showHiddenCb:SetChecked(true); p3.showHiddenCb:Click(); M.advance(1)
local restoreRow
for _, r in ipairs(p3.scroll.rows) do if r:IsShown() and r.actionMode == "RESTORE" then restoreRow = r end end
check("Show hidden lists the hidden entry with Restore", restoreRow ~= nil and restoreRow.actionBtn:IsShown())
local hiddenId = restoreRow and restoreRow.txData.id
if restoreRow then restoreRow.actionBtn:Click() end
check("Restore brings it back", hiddenId and not VM.db.ledger[hiddenId].deleted)
p3.showHiddenCb:SetChecked(false); p3.showHiddenCb:Click()
VM.UI:Toggle()

-- 9) More lines than the log shows passed unseen: they are recorded as a new numbering
freshClient()
M.bank.log[1] = {}
for i = 1, 5 do put("deposit", ME, SHARD, 9) end
scan()
for i = 1, 30 do put("deposit", "Raidboss Lead", WOOL, i) end
cap(25)
scan()
check("after a gap, the visible new lines are recorded", items(2592, "IN") == 25 and items(10978, "IN") == 5)

-- 10) Your log after the guild reset, exactly as the game lists it (oldest first), then one more deposit
freshClient()
M.bank.log[1] = {}; M.bank.moneylog = {}
local base = M.epoch
local function at(minutesAgo) return base - minutesAgo * 60 end
local function addAt(kind, link, count, ago) table.insert(M.bank.log[1], { type = kind, name = ME, link = link, count = count, at = at(ago) }) end
local LINEN = "|cffffffff|Hitem:2589::::::::60:::::|h[Linen Cloth]|h|r"
addAt("deposit", WOOL, 20, 128)
for i = 1, 3 do addAt("deposit", LINEN, 20, 127) end
addAt("deposit", SHARD, 2, 126)          -- (other mats, one line each)
addAt("deposit", LME, 5, 126)
for i = 1, 4 do addAt("withdraw", SILK, 20, 77) end
addAt("deposit", BOLT, 20, 74)
addAt("deposit", SILK, 20, 22)           -- Goom's
addAt("withdraw", SILK, 20, 21)
addAt("deposit", SILK, 20, 20)
table.insert(M.bank.moneylog, { type = "deposit", name = "Amout Ofmana", amount = 1, at = base - 2 * DAY })
table.insert(M.bank.moneylog, { type = "deposit", name = ME, amount = 1000000, at = at(160) })
table.insert(M.bank.moneylog, { type = "withdrawForTab", name = ME, amount = 1000000, at = at(160) })
table.insert(M.bank.moneylog, { type = "buyTab", name = ME, amount = 1000000, at = at(160) })
_G.GetGuildBankMoney = function() return 1 end
scan()
check("real order: silk 2 in / 5 out, linen 3, wool 1, bolt 1",
    items(4306, "IN") == 2 and items(4306, "OUT") == 5 and items(2589, "IN") == 3 and items(2592, "IN") == 1 and items(4339, "IN") == 1)
local firstIds = {} for id in pairs(VM.db.ledger) do firstIds[id] = true end
M.epoch = M.epoch + 300
put("deposit", ME, SILK, 20)
scan()
check("real order: the next deposit is recorded", items(4306, "IN") == 3)
M.epoch = M.epoch + 2 * HOUR
scan()
check("real order: later rescans add nothing", items(4306, "IN") == 3 and items(4306, "OUT") == 5)
VM.db.inventory = { lastScan = M.epoch, gold = 1, tabs = { [1] = { items = {
    [4306] = { itemID = 4306, name = "Silk Cloth", count = 100 },
    [4339] = { itemID = 4339, name = "Bolt of Silk Cloth", count = 20 },
    [2592] = { itemID = 2592, name = "Wool Cloth", count = 40 },
    [2589] = { itemID = 2589, name = "Linen Cloth", count = 60 },
    [10978] = { itemID = 10978, name = "Small Glimmering Shard", count = 2 },
    [10938] = { itemID = 10938, name = "Lesser Magic Essence", count = 5 },
} } } }
chk = VM.BankLog:GetBankCheck()
byName = {} for _, r in ipairs(chk and chk.rows or {}) do byName[r.name] = r.diff end
check("bank check: 7 silk and 1 wool deposit missing, gold adds up (tab purchase counted once)",
    chk and byName["Silk Cloth"] == 140 and byName["Wool Cloth"] == 20 and #chk.rows == 2 and chk.goldDiff == 0)
VM.BankLog:AddMissing("4306", 140, ME)
local added
for _, tx in pairs(VM.db.ledger) do if tx.note == "Added from the bank check" then added = tx end end
VM.Ledger:AutoPairReturns()
local paired = 0 for _, tx in pairs(VM.db.ledger) do if tx.voided and tx.itemID == 4306 and tx.note == "Added from the bank check" then paired = paired + 1 end end
check("added deposit is dated before the visible log and never auto-paired",
    added and added.timestamp < at(120) and added.noAutoPair and paired == 0)   -- oldest line is recorded at its whole-hour age

-- 11) A client that lists the log newest first is recognised from the lines' ages
freshClient()
M.bank.log[1] = {}; M.bank.moneylog = {}
local realGet = _G.GetGuildBankTransaction
_G.GetGuildBankTransaction = function(t, i) return realGet(t, #M.bank.log[t] - i + 1) end
addAt("deposit", WOOL, 20, 200)
addAt("deposit", SILK, 20, 100)
addAt("deposit", SILK, 20, 5)
scan()
local woolT, silkTs = nil, {}
for _, tx in pairs(VM.db.ledger) do
    if tx.itemID == 2592 then woolT = tx.timestamp end
    if tx.itemID == 4306 then silkTs[#silkTs + 1] = tx.timestamp end
end
M.epoch = M.epoch + 60
put("deposit", ME, SILK, 20)
scan()
_G.GetGuildBankTransaction = realGet
check("newest-first listing: lines recorded and the next one found", woolT and #silkTs == 2 and items(4306, "IN") == 3)

-- 12) A line first read before the game knew the player's name (log and mail show "Unknown"),
--     read again with the name after a relog: the same line, one entry, named
local BAG = "|cff1eff00|Hitem:14046::::::::60:::::|h[Runecloth Bag]|h|r"
local GY = "Google Yahoo"
local function bagOut(pred) return live(function(tx) return tx.itemID == 14046 and tx.type == "OUT" and (not pred or pred(tx)) end) end
local function setup12()
    captureSent(function() end)   -- earlier sections' messages still queued
    freshClient()
    M.bank.log[1] = {}; M.bank.moneylog = {}
    for i = 1, 4 do put("deposit", ME, SILK, 20) end
    put("deposit", ME, BAG, 1); put("deposit", ME, BAG, 1)
    scan()
    M.epoch = M.epoch + 3600
    table.insert(M.bank.log[1], { type = "withdraw", name = nil, link = BAG, count = 1, at = M.epoch })
end
setup12()
scan()
check("unknown name: booked once, unattributed", bagOut() == 1 and bagOut(function(tx) return tx.player == "UNATTRIBUTED" end) == 1)
M.epoch = M.epoch + 200
M.bank.log[1][#M.bank.log[1]].name = GY
scan()
check("named on the next read: still one entry, now Google Yahoo's",
    bagOut() == 1 and bagOut(function(tx) return tx.player == GY and tx.rawSender == GY end) == 1)
check("one numbering, no new one started", (function() local n = 0 for _ in pairs(VM.db.bankLog.streams.T1) do n = n + 1 end return n end)() == 1)
M.epoch = M.epoch + 2 * HOUR
scan()
check("later rescans add nothing", bagOut() == 1)

-- Reassigned by an officer while still unattributed: the officer's choice stays
setup12()
scan()
for id, tx in pairs(VM.db.ledger) do if tx.itemID == 14046 and tx.type == "OUT" then VM.Ledger:ReassignTransaction(id, "GUILD", "MEMBER") end end
M.bank.log[1][#M.bank.log[1]].name = GY
scan()
check("reassigned entry: one entry, reassignment kept, log name filled in",
    bagOut() == 1 and bagOut(function(tx) return tx.player == "GUILD" and tx.rawSender == GY end) == 1)

-- The literal "Unknown" is treated the same as a missing name
setup12()
M.bank.log[1][#M.bank.log[1]].name = "Unknown"
scan()
check("\"Unknown\" is booked unattributed, not as a player named Unknown", bagOut(function(tx) return tx.player == "UNATTRIBUTED" end) == 1)
M.bank.log[1][#M.bank.log[1]].name = GY
scan()
check("then named", bagOut() == 1 and bagOut(function(tx) return tx.player == GY end) == 1)

-- Another client read the line with the name: its lines fill in the name here, no second entry
setup12()
local unknownMsgs = captureSent(function() scan() end)
M.bank.log[1][#M.bank.log[1]].name = GY
freshClient()
replay(unknownMsgs, "Raidboss Lead")
local namedMsgs = captureSent(function() scan() end)
check("peer that learned the unknown read, then scanned the name: one entry, named",
    bagOut() == 1 and bagOut(function(tx) return tx.player == GY end) == 1)
freshClient()
replay(unknownMsgs, "Raidboss Lead")
replay(namedMsgs, "Kaiju Peer")
check("third client receiving both reads: one entry, named", bagOut() == 1 and bagOut(function(tx) return tx.player == GY end) == 1)
freshClient()
replay(namedMsgs, "Kaiju Peer")
replay(unknownMsgs, "Raidboss Lead")
check("named read first, unknown read after: one entry, stays named", bagOut() == 1 and bagOut(function(tx) return tx.player == GY end) == 1)

-- The state an earlier build left (it started a second numbering on the named read and booked the
-- bag again): merged at login, one entry left, named
setup12()
scan()
local firstNumbering = VM.db.bankLog.streams.T1
VM.db.bankLog.streams.T1 = {}
VM.db.bankLog.totals = { items = {}, gold = 0 }
M.bank.log[1][#M.bank.log[1]].name = GY
scan()
for a, seg in pairs(firstNumbering) do VM.db.bankLog.streams.T1[a] = seg end
for _, seg in pairs(firstNumbering) do for _, rec in pairs(seg.lines) do VM.BankLog:CountLine(rec, 1) end end
check("(earlier build: two entries for the one bag)", bagOut() == 2)
VM.BankLog:ReconcileAll(true)
check("after the login merge: one entry, Google Yahoo's", bagOut() == 1 and bagOut(function(tx) return tx.player == GY and tx.rawSender == GY end) == 1)
check("bank totals count the bag lines once", VM.db.bankLog.totals.items["14046"] == 1)

-- What an earlier build left on a client that received those lines one by one: the named read's
-- numbering was merged early, its bag line dropped as conflicting, its entry kept. At login the
-- entry is checked against the line its id points at, which another entry already claims.
setup12()
scan()
local segA = next(VM.db.bankLog.streams.T1)
local unknownId
for id, tx in pairs(VM.db.ledger) do if tx.itemID == 14046 and tx.type == "OUT" then unknownId = id end end
local bagPos = tonumber(unknownId:match("_(%d+)$"))
local copy = {}
for k, v in pairs(VM.db.ledger[unknownId]) do copy[k] = v end
copy.id, copy.player, copy.rawSender, copy.attributedTo = "Lzzzzzz_T1_" .. (bagPos - 1), GY, GY, GY
VM.db.ledger[copy.id] = copy
local misfit = {}
for k, v in pairs(copy) do misfit[k] = v end
misfit.id, misfit.itemID, misfit.count, misfit.type = "Lzzzzzz_T1_" .. (bagPos - 2), 4306, 20, "IN"
VM.db.ledger[misfit.id] = misfit
VM.db.bankLog.anchorMap = { T1 = { zzzzzz = { to = segA, d = 1 } } }
check("(earlier build, lines received one by one: one numbering, two entries)", bagOut() == 2)
VM.BankLog:ReconcileAll(true)
check("after login: one entry, Google Yahoo's, the copy hidden",
    bagOut() == 1 and bagOut(function(tx) return tx.player == GY and tx.rawSender == GY end) == 1 and VM.db.ledger[copy.id].deleted)
check("an entry that does not fit the line its id points at is left alone", not VM.db.ledger[misfit.id].deleted)
-- The same when the copy only arrives by sync after the merge
VM.db.ledger[copy.id] = nil
VM.db.bankLog.lineDups = {}
VM.db.ledger[unknownId].rawSender = "UNATTRIBUTED"
copy.deleted, copy.dupOf, copy.lineDup = false, nil, nil
copy.updatedAt = time() + 5
local sentCopy = captureSent(function() VM.Comms:BroadcastTransaction(copy) end)
replay(sentCopy, "Raidboss Lead")
check("copy arriving by sync after the merge is hidden", bagOut() == 1 and VM.db.ledger[copy.id] and VM.db.ledger[copy.id].deleted)

-- An item the game did not know yet ("Unknown Item"), read later with its link
freshClient()
M.bank.log[1] = {}
for i = 1, 3 do put("deposit", ME, SILK, 20) end
table.insert(M.bank.log[1], { type = "deposit", name = GY, link = nil, count = 1, at = M.epoch })
scan()
check("unknown item booked once", live(function(tx) return tx.type == "IN" and (tonumber(tx.itemID) or 0) == 0 end) == 1)
M.bank.log[1][#M.bank.log[1]].link = BAG
M.epoch = M.epoch + 60
scan()
check("then the item is filled in, no second entry",
    live(function(tx) return tx.type == "IN" and (tonumber(tx.itemID) or 0) == 0 end) == 0
    and live(function(tx) return tx.type == "IN" and tx.itemID == 14046 and tx.player == GY end) == 1)

-- Gold the same way
freshClient()
M.bank.moneylog = {}
putGold("deposit", ME, 5000)
table.insert(M.bank.moneylog, { type = "deposit", name = nil, amount = 30000, at = M.epoch })
scan()
check("gold from an unknown name booked unattributed", live(function(tx) return tx.itemLink == "GOLD" and tx.player == "UNATTRIBUTED" end) == 1)
M.bank.moneylog[#M.bank.moneylog].name = GY
scan()
check("then named, still one entry",
    live(function(tx) return tx.itemLink == "GOLD" and tx.unitPriceAtTime == 30000 end) == 1
    and live(function(tx) return tx.itemLink == "GOLD" and tx.player == GY end) == 1)

-- Two different players' lines are never taken for one
freshClient()
M.bank.log[1] = {}
put("withdraw", GY, BAG, 1)
scan()
M.bank.log[1][1].name = "Goom Balloon"
scan()
check("a different name is a different line", bagOut() == 2)
M.dumpErrors("final")
