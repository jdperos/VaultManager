-- Identical bank-log entries from one scanner are separate log lines and must all survive sync;
-- copies of the same lines recorded by a different scanner must still be merged.
local M = dofile((arg[0]:match("^(.*[/\\])") or "") .. "wowmock.lua")
local function say(...) io.write(table.concat({...}, " "), "\n") end
local function check(label, cond) say(cond and "  OK  " or "  FAIL", label) end
local VM = M.load(arg[1], { "Core.lua", "BankScanner.lua", "Comms.lua", "Ledger.lua", "Fulfillment.lua", "Delivery.lua", "Ranking.lua", "Minimap.lua", "UI.lua" })
M.fire("ADDON_LOADED", "VaultManager"); M.fire("PLAYER_LOGIN"); M.fire("PLAYER_ENTERING_WORLD", true, false); M.advance(6)
local function recv(msg, sender) M.fire("CHAT_MSG_ADDON", "VMGR_V1", msg .. "|Test Guild", "GUILD", sender) end
VM:SetOfficerRank(2, true)  -- Raid Leader is an officer rank
VM.db.inventory.lastScan = 1
local link = M.items[19146].link
local t0 = time() - 600

-- Build the TX payloads a peer would send, without keeping the entries locally
local function payloadsFor(scanner, n)
    local out = {}
    local realSend = VM.Comms.SendRaw
    VM.Comms.SendRaw = function(_, payload) table.insert(out, payload) end
    for i = 1, n do
        local tx = { id = string.format("OUT_DIR_%s_%d", scanner:sub(1, 4), i), type = "OUT", player = "Raidboss Lead",
            rawSender = "Raidboss Lead", attributedTo = "Raidboss Lead", itemID = 19146, itemLink = link,
            itemName = "Devout Belt", count = 20, unitPriceAtTime = 1000, chargedUnitPrice = 0, tab = 1,
            timestamp = t0 + i, updatedAt = time(), officer = scanner, source = "BANK_LOG", isManual = false, deleted = false }
        VM.Comms:BroadcastTransaction(tx)
    end
    VM.Comms.SendRaw = realSend
    return out
end
local function countBelts()
    local n = 0
    for _, tx in pairs(VM.db.ledger) do
        if tx.itemID == 19146 and tx.type == "OUT" and not tx.deleted then n = n + 1 end
    end
    return n
end

for _, p in ipairs(payloadsFor("Raidboss Lead", 4)) do recv(p, "Raidboss Lead") end
check("four identical withdrawals from one scanner all kept", countBelts() == 4)

-- The same four log lines imported again by another scanner are merged onto the existing entries
for _, p in ipairs(payloadsFor("Mango Tidecaller", 4)) do recv(p, "Mango Tidecaller") end
check("copies from a second scanner merged", countBelts() == 4)
M.dumpErrors("final")
