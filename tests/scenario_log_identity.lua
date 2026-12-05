-- Bank log lines have no id. Identical lines at different times are different transactions; copies of
-- one line imported by different clients (or a second computer of the same character) are merged.
local M = dofile((arg[0]:match("^(.*[/\\])") or "") .. "wowmock.lua")
local function say(...) io.write(table.concat({...}, " "), "\n") end
local function check(label, cond) say(cond and "  OK  " or "  FAIL", label) end
local VM = M.load(arg[1], { "Core.lua", "BankScanner.lua", "Comms.lua", "Ledger.lua", "Fulfillment.lua", "Delivery.lua", "Ranking.lua", "Minimap.lua", "UI.lua" })
M.fire("ADDON_LOADED", "VaultManager"); M.fire("PLAYER_LOGIN"); M.fire("PLAYER_ENTERING_WORLD", true, false); M.advance(6)
local function recv(msg, sender) M.fire("CHAT_MSG_ADDON", "VMGR_V1", msg .. "|Test Guild", "GUILD", sender) end
VM:SetOfficerRank(2, true)
VM.db.inventory.lastScan = 1
local link = M.items[19146].link
local HOUR, DAY = 3600, 86400

local function count(pred)
    local n = 0
    for _, tx in pairs(VM.db.ledger) do if not tx.deleted and pred(tx) then n = n + 1 end end
    return n
end
local function belts(who) return count(function(tx) return tx.itemID == 19146 and tx.type == "OUT" and VM:CanonicalActor(tx.rawSender or tx.player) == who end) end
local function goldIn(who) return count(function(tx) return tx.itemLink == "GOLD" and tx.type == "IN" and VM:CanonicalActor(tx.rawSender or tx.player) == who end) end
local function withdrawLine(who, at) table.insert(M.bank.log[1], 1, { type = "withdraw", name = who, link = link, count = 20, at = at }) end
local function depositGold(who, amount, at) table.insert(M.bank.moneylog, 1, { type = "deposit", name = who, amount = amount, at = at }) end
local function scan() VM.BankScanner:ScanLogs(); VM.BankScanner:ScanMoneyLogs() end

-- 1) Four identical withdrawals within a minute are four transactions, and stay four on later scans
local t0 = M.epoch
for i = 1, 4 do withdrawLine("Mango Tidecaller", t0 + i * 10) end
M.epoch = t0 + 60
scan()
check("four identical withdrawals imported", belts("Mango Tidecaller") == 4)
for _, later in ipairs({ HOUR + 50 * 60, 2 * HOUR + 59 * 60, 3 * DAY + 7 * HOUR }) do
    M.epoch = t0 + later
    scan()
end
check("rescans hours and days later import nothing new", belts("Mango Tidecaller") == 4)
VM.Ledger:CleanupDuplicates()
check("cleanup keeps one client's identical entries", belts("Mango Tidecaller") == 4)

-- 2) The same withdrawal a day later is a new transaction (not taken for one already recorded)
local t1 = M.epoch
for i = 1, 4 do withdrawLine("Mango Tidecaller", t1 + i * 10) end
M.epoch = t1 + 120
scan()
check("identical withdrawals a day later imported", belts("Mango Tidecaller") == 8)
M.epoch = t1 + 5 * HOUR
scan()
check("and not imported twice", belts("Mango Tidecaller") == 8)

-- 3) Gold: the same amount by the same member on different days, and twice within an hour
local t2 = M.epoch
depositGold("Mango Tidecaller", 1000000, t2 - 2 * DAY)
depositGold("Mango Tidecaller", 1000000, t2 - DAY)
depositGold("Mango Tidecaller", 1000000, t2 - 600)
depositGold("Mango Tidecaller", 1000000, t2 - 300)
scan()
check("four 100g deposits recorded", goldIn("Mango Tidecaller") == 4)
M.epoch = t2 + 10 * HOUR
scan()
check("gold rescan imports nothing new", goldIn("Mango Tidecaller") == 4)

-- 4) A month-old line whose reported age shifts by a few days (calendar months) is not re-imported
M.bank.log[1] = {}
local t3 = M.epoch
withdrawLine("Raidboss Lead", t3 - 40 * DAY)
scan()
check("month-old line imported once", belts("Raidboss Lead") == 1)
local realAge = M.logAge
M.logAge = function(e)
    if (e.at or M.epoch) < M.epoch - 30 * DAY then
        local shifted = { at = (e.at or M.epoch) - 2 * DAY }
        return realAge(shifted)
    end
    return realAge(e)
end
M.epoch = t3 + DAY
scan()
M.logAge = realAge
check("approximate month age does not re-import it", belts("Raidboss Lead") == 1)

-- 5) Sync: entries from other clients
local function payloads(list)
    local out = {}
    local realSend = VM.Comms.SendRaw
    VM.Comms.SendRaw = function(_, p) table.insert(out, p) end
    for _, tx in ipairs(list) do VM.Comms:BroadcastTransaction(tx) end
    VM.Comms.SendRaw = realSend
    return out
end
local function peerTx(id, scanner, ts)
    return { id = id, type = "OUT", player = "Kaiju Peer", rawSender = "Kaiju Peer", attributedTo = "Kaiju Peer",
        itemID = 19146, itemLink = link, itemName = "Devout Belt", count = 20, unitPriceAtTime = 1000,
        chargedUnitPrice = 0, tab = 1, timestamp = ts, updatedAt = M.epoch, officer = scanner,
        source = "FFA_SCAN", isFFA = true, isManual = false, deleted = false }
end
table.insert(M.roster, { "Kaiju Peer", "Member", 3, 60, "Mage", "", "", "", true, 0, "MAGE" })
VM:UpdateRosterCache()
local function kaiju() return belts("Kaiju Peer") end
local ts = M.epoch - 2 * HOUR
local fromA, fromB, fromB2, fromBlater = {}, {}, {}, {}
for i = 1, 4 do fromA[i] = peerTx(string.format("OUT_FFA_1_%d_iaaaa", i), "Raidboss Lead", ts + i) end
for i = 1, 6 do fromB[i] = peerTx(string.format("OUT_FFA_2_%d_ibbbb", i), "Raidboss Lead", ts + 1800 + i) end
for i = 1, 4 do fromBlater[i] = peerTx(string.format("OUT_FFA_3_%d_ibbbb", i), "Raidboss Lead", ts + DAY + i) end
for _, p in ipairs(payloads(fromA)) do recv(p, "Raidboss Lead") end
check("one client's four identical entries all kept", kaiju() == 4)
-- Second computer of the same character saw the same four lines plus two more within the hour
for _, p in ipairs(payloads(fromB)) do recv(p, "Raidboss Lead") end
check("second computer's copies merged one-to-one, extra lines kept", kaiju() == 6)
for _, p in ipairs(payloads(fromB)) do recv(p, "Raidboss Lead") end
check("copies sent again are not added again", kaiju() == 6)
for _, p in ipairs(payloads(fromBlater)) do recv(p, "Raidboss Lead") end
check("identical entries a day later are not merged", kaiju() == 10)
VM.Ledger:CleanupDuplicates()
check("cleanup agrees with sync", kaiju() == 10)

-- 6) Copies stored by an older version are found by cleanup; distinct lines an older rule hid come back
local function stored(id, scanner, t) local tx = peerTx(id, scanner, t); tx.player, tx.rawSender, tx.attributedTo = "Mango Tidecaller", "Mango Tidecaller", "Mango Tidecaller"; tx.itemID = 19147; tx.itemName = "Other Belt"; tx.itemLink = "item:19147"; VM.db.ledger[id] = tx; return tx end
local function others() return count(function(tx) return tx.itemID == 19147 end) end
local t4 = M.epoch - DAY
stored("OUT_FFA_5_1_iaaaa", "Raidboss Lead", t4)
stored("OUT_FFA_5_2_icccc", "Thallock Dotcom", t4 + 1200)               -- copy from another client
local hidden = stored("OUT_FFA_5_3_icccc", "Thallock Dotcom", t4 + 20 * HOUR) -- distinct line
hidden.deleted, hidden.dupOf = true, "OUT_FFA_5_1_iaaaa"                 -- hidden by the old 48h rule
VM.Ledger:CleanupDuplicates()
check("cleanup merges the copy and restores the distinct line", others() == 2 and not VM.db.ledger["OUT_FFA_5_3_icccc"].deleted)
-- An officer deleted a line; this client's hidden copy of it must stay hidden
local gone = stored("OUT_FFA_6_1_iaaaa", "Raidboss Lead", t4 + 30 * HOUR)
gone.deleted = true
local copy = stored("OUT_FFA_6_2_icccc", "Thallock Dotcom", t4 + 30 * HOUR + 900)
copy.deleted, copy.dupOf = true, "OUT_FFA_6_1_iaaaa"
VM.Ledger:CleanupDuplicates()
check("copy of an officer-deleted line stays hidden", VM.db.ledger["OUT_FFA_6_2_icccc"].deleted and others() == 2)
-- 7) Entries from before installation ids and new ones by the same character are one client:
--    four withdrawals before the update and four new ones within the hour are eight transactions
local function mine(id, t) local tx = peerTx(id, "Thallock Dotcom", t); tx.itemID = 19148; tx.itemName = "Third Belt"; tx.itemLink = "item:19148"; tx.player, tx.rawSender = "Thallock Dotcom", "Thallock Dotcom"; VM.db.ledger[id] = tx end
local function thirds() return count(function(tx) return tx.itemID == 19148 end) end
local t5 = M.epoch - 3 * HOUR
for i = 1, 4 do mine(string.format("OUT_FFA_7_%d_%d", i, 1000 + i), t5 + i) end
for i = 1, 4 do mine(string.format("OUT_FFA_8_%d_%d_i%s", i, 2000 + i, VM:GetInstallId()), t5 + 55 * 60 + i) end
VM.Ledger:CleanupDuplicates()
check("old-id and new-id entries of one character are not merged", thirds() == 8)
-- ...also when they arrive by sync from another officer
for i = 1, 4 do VM.db.ledger[string.format("OUT_FFA_8_%d_%d_i%s", i, 2000 + i, VM:GetInstallId())] = nil end
local function fourth(tx) tx.itemID = 19149; tx.itemName = "Fourth Belt"; tx.itemLink = "item:19149"; return tx end
local function fourths() return count(function(tx) return tx.itemID == 19149 end) end
local newOnes, legacyPeer = {}, {}
for i = 1, 4 do newOnes[i] = fourth(peerTx(string.format("OUT_FFA_9_%d_%d_iqqqq", i, 3000 + i), "Raidboss Lead", t5 + 55 * 60 + i)) end
for i = 1, 4 do legacyPeer[i] = fourth(peerTx(string.format("OUT_FFA_10_%d_%d", i, 4000 + i), "Raidboss Lead", t5 + i)) end
for _, p in ipairs(payloads(legacyPeer)) do recv(p, "Raidboss Lead") end
for _, p in ipairs(payloads(newOnes)) do recv(p, "Raidboss Lead") end
check("peer's old-id and new-id entries of one character are not merged", fourths() == 8)

-- 8) Undo an officer's delete with /vm deleted + /vm restore; the restore wins on other clients
local victim = fourth(peerTx("OUT_FFA_11_1_1", "Thallock Dotcom", M.epoch - HOUR))
victim.itemID = 19150; victim.itemName = "Fifth Belt"; victim.itemLink = "item:19150"
VM.db.ledger[victim.id] = victim
VM.Ledger:DeleteTransaction(victim.id)
check("entry deleted", VM.db.ledger[victim.id].deleted)
M.epoch = M.epoch + 60
SlashCmdList["VAULTMANAGER"]("deleted 24")
local listed = VM.lastDeletedList and VM.lastDeletedList[1]
check("/vm deleted lists it first", listed ~= nil and listed.id == victim.id)
SlashCmdList["VAULTMANAGER"]("restore 1")
check("/vm restore brings it back", not VM.db.ledger[victim.id].deleted)
-- On another client: a peer's delete arrives, then the peer's later restore
local remote = fourth(peerTx("OUT_FFA_12_1_1", "Raidboss Lead", M.epoch - HOUR))
remote.itemID = 19151; remote.itemName = "Sixth Belt"; remote.itemLink = "item:19151"
local tomb = {}; for k, v in pairs(remote) do tomb[k] = v end
tomb.deleted = true; tomb.updatedAt = M.epoch + 10
local back = {}; for k, v in pairs(remote) do back[k] = v end
back.deleted = false; back.updatedAt = M.epoch + 20
for _, p in ipairs(payloads({ remote })) do recv(p, "Raidboss Lead") end
for _, p in ipairs(payloads({ tomb })) do recv(p, "Raidboss Lead") end
check("peer's delete applied", VM.db.ledger["OUT_FFA_12_1_1"].deleted)
for _, p in ipairs(payloads({ back })) do recv(p, "Raidboss Lead") end
check("peer's restore applied", not VM.db.ledger["OUT_FFA_12_1_1"].deleted)
M.dumpErrors("final")
