-- Withdraw of a request spanning several stacks while the bank is locked between moves (server behaviour),
-- and resuming a partly failed withdrawal without taking the items twice
local M = dofile((arg[0]:match("^(.*[/\\])") or "") .. "wowmock.lua")
local function say(...) io.write(table.concat({...}, " "), "\n") end
local function check(label, cond) say(cond and "  OK  " or "  FAIL", label) end
local VM = M.load(arg[1], { "Core.lua", "BankScanner.lua", "Comms.lua", "Ledger.lua", "Fulfillment.lua", "Delivery.lua", "Ranking.lua", "Minimap.lua", "UI.lua" })
M.items[13458] = { name = "Greater Nature Protection Potion", link = "|cffffffff|Hitem:13458::::::::60:::::|h[Greater Nature Protection Potion]|h|r", stack = 5, type = "Consumable", sell = 1000 }
M.fire("ADDON_LOADED", "VaultManager"); M.fire("PLAYER_LOGIN"); M.fire("PLAYER_ENTERING_WORLD", true, false); M.advance(6)
M.bank.open = true
for i = 5, 8 do M.bank.tabs[1][i] = { id = 13458, count = 5 } end
M.fire("GUILDBANKBAGSLOTS_CHANGED"); M.advance(3)
local function recv(msg, sender) M.fire("CHAT_MSG_ADDON", "VMGR_V1", msg .. "|Test Guild", "GUILD", sender) end
local function inBags() local n = 0 for _, it in pairs(M.bags[0]) do if it.id == 13458 then n = n + it.count end end return n end
local function inBank() local n = 0 for _, it in pairs(M.bank.tabs[1]) do if it.id == 13458 then n = n + it.count end end return n end

-- 1) 10 potions = 2 stacks, bank locked 1.2s after every move
M.bank.lockMoves = 1.2
recv("REQ|P1|Mango|13458|10|1|PENDING|1764299000|1764299000|||1|PERCENT|50|Greater Nature Protection Potion||0|0|1|0||||0|", "Mango")
VM.Fulfillment:ApproveRequest("P1")
VM.Fulfillment:PrepareRequest("P1"); M.advance(15)
check("both stacks withdrawn", inBags() == 10 and inBank() == 10)
check("request PREPARED", VM.db.requests.P1.status == "PREPARED")

-- 2) Partly failed: second stack never comes, the next Withdraw only takes the rest
for k in pairs(M.bags[0]) do M.bags[0][k] = nil end
for i = 5, 8 do M.bank.tabs[1][i] = { id = 13458, count = 5 } end
recv("REQ|P2|Mango|13458|10|1|PENDING|1764299001|1764299001|||1|PERCENT|50|Greater Nature Protection Potion||0|0|1|0||||0|", "Mango")
VM.Fulfillment:ApproveRequest("P2")
M.bank.lockMoves = 30 -- bank stays busy: the second pickup keeps failing
VM.Fulfillment:PrepareRequest("P2"); M.advance(20)
check("partial attempt fails, stays APPROVED", VM.db.requests.P2.status == "APPROVED" and inBags() == 5)
M.bank.lockMoves = 1.2; M.bank.busyUntil = 0
VM.Fulfillment:PrepareRequest("P2"); M.advance(15)
check("second click only takes the remaining 5", inBags() == 10 and inBank() == 10)
check("request PREPARED after resume", VM.db.requests.P2.status == "PREPARED")
M.dumpErrors("final")
