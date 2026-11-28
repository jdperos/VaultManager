-- Automatic return pairing without a time limit, manual unpair stays final, request withdrawals untouched
local M = dofile((arg[0]:match("^(.*[/\\])") or "") .. "wowmock.lua")
local function say(...) io.write(table.concat({...}, " "), "\n") end
local function check(label, cond) say(cond and "  OK  " or "  FAIL", label) end
local VM = M.load(arg[1], { "Core.lua", "BankScanner.lua", "Comms.lua", "Ledger.lua", "Fulfillment.lua", "Delivery.lua", "Ranking.lua", "Minimap.lua", "UI.lua" })
M.fire("ADDON_LOADED", "VaultManager"); M.fire("PLAYER_LOGIN"); M.fire("PLAYER_ENTERING_WORLD", true, false); M.advance(6)
M.bank.open = true
M.bank.tabs[1][4] = { id = 14047, count = 20 }
M.fire("GUILDBANKBAGSLOTS_CHANGED"); M.advance(3)

local link = M.items[14047].link
local function oldOut(id, daysAgo, source, count)
    VM.db.ledger[id] = { id = id, type = "OUT", player = "Mango Tidecaller", rawSender = "Mango Tidecaller", itemID = 14047,
        itemLink = link, itemName = "Runecloth", count = count or 20, unitPriceAtTime = 400, timestamp = time() - daysAgo * 86400,
        updatedAt = time() - daysAgo * 86400, source = source, priceMode = "DIRECT" }
end
local function deposit(count)
    table.insert(M.bank.log[1], 1, { type = "deposit", name = "Mango", link = link, count = count })
    VM.BankScanner:SchedulePostWithdrawScan(); M.advance(3)
end
local function depositTx(skip)
    for _, tx in pairs(VM.db.ledger) do
        if tx.type == "IN" and tx.itemID == 14047 and tx.source == "BANK_LOG" and not tx.deleted and tx ~= skip then return tx end
    end
end

-- 1) Withdrawal 12 days ago, returned today -> paired
oldOut("OLD1", 12, "BANK_LOG")
deposit(20)
local inTx = depositTx()
check("deposit recorded", inTx ~= nil)
check("12-day-old withdrawal auto-paired", VM.db.ledger.OLD1.voided == true and inTx and inTx.voided == true and inTx.pairId == "OLD1")

-- 2) Manual unpair is final
VM.Ledger:UnpairTransaction("OLD1")
check("unpaired", not VM.db.ledger.OLD1.voided and not inTx.voided)
VM.Ledger:AutoPairReturns()
check("not re-paired automatically", not VM.db.ledger.OLD1.voided and VM.db.ledger.OLD1.noAutoPair == true)

-- 3) Request withdrawals are never auto-paired; different counts are not paired
oldOut("REQ1", 3, "REQUEST")
oldOut("OLD2", 2, "BANK_LOG", 10)
deposit(20)
local in2 = depositTx(inTx)
check("request withdrawal untouched", not VM.db.ledger.REQ1.voided)
check("different count untouched", not VM.db.ledger.OLD2.voided and in2 and not in2.voided)

-- 4) Most recent open withdrawal is used when several match
oldOut("A", 20, "BANK_LOG", 5); oldOut("B", 4, "FFA_SCAN", 5)
deposit(5)
check("most recent withdrawal paired first", VM.db.ledger.B.voided == true and not VM.db.ledger.A.voided)

-- 5) Sync: noAutoPair travels as state flag 3
local sent
local orig = VM.Comms.SendRaw
VM.Comms.SendRaw = function(self, msg) if msg:find("^TX|OLD1|") then sent = msg end return orig(self, msg) end
VM.Comms:BroadcastTransaction(VM.db.ledger.OLD1)
VM.Comms.SendRaw = orig
check("state flag 3 broadcast", sent and select(14, (function() local t = {} for p in (sent .. "|"):gmatch("([^|]*)|") do t[#t + 1] = p end return unpack(t) end)()) == "3")

M.dumpErrors("final")

-- 6) Tab purchase that also appears as a plain gold withdrawal is booked once
local t0 = time() - 6 * 86400
VM.db.ledger.TAB1 = { id = "TAB1", type = "OUT", player = "GUILD", rawSender = "Ke Rk", itemID = 0, itemLink = "GOLD", count = 1,
    unitPriceAtTime = 1000000, timestamp = t0, updatedAt = t0, source = "TAB_PURCHASE", guildCategory = "TABS" }
VM.db.ledger.DUP1 = { id = "DUP1", type = "OUT", player = "GUILD", rawSender = "Ke Rk", itemID = 0, itemLink = "GOLD", count = 1,
    unitPriceAtTime = 1000000, timestamp = t0, updatedAt = t0, source = "BANK_MONEY_LOG" }
VM.db.ledger.OTHER = { id = "OTHER", type = "OUT", player = "Mango Tidecaller", rawSender = "Mango Tidecaller", itemID = 0, itemLink = "GOLD", count = 1,
    unitPriceAtTime = 1000000, timestamp = t0, updatedAt = t0, source = "BANK_MONEY_LOG" }
VM.Ledger:MergeTabPurchaseDuplicates()
check("tab purchase duplicate removed", VM.db.ledger.DUP1.deleted == true and not VM.db.ledger.TAB1.deleted)
check("other member's withdrawal kept", not VM.db.ledger.OTHER.deleted)
M.dumpErrors("tabdup")

-- 7) The same purchase twice as TAB_PURCHASE: keep the one with category + note
VM.db.ledger.TAB2 = { id = "TAB2", type = "OUT", player = "GUILD", rawSender = "Ke Rk", itemID = 0, itemLink = "GOLD", count = 1,
    unitPriceAtTime = 2500000, timestamp = t0 - 86400, updatedAt = t0, source = "TAB_PURCHASE" }
VM.db.ledger.TAB3 = { id = "TAB3", type = "OUT", player = "GUILD", rawSender = "Ke Rk", itemID = 0, itemLink = "GOLD", count = 1,
    unitPriceAtTime = 2500000, timestamp = t0 - 86400, updatedAt = t0, source = "TAB_PURCHASE", guildCategory = "TABS", note = "New Guild Bank Tab" }
VM.Ledger:MergeTabPurchaseDuplicates()
check("double TAB_PURCHASE merged, complete one kept", VM.db.ledger.TAB2.deleted == true and not VM.db.ledger.TAB3.deleted)
VM.UI:Toggle(); VM.UI:SelectTab(4); M.advance(1)
M.dumpErrors("ranking")
