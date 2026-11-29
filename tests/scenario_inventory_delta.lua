-- Vault sync: unchanged contents send nothing, small changes send only the changed items (INV_DELTA),
-- receivers on the base snapshot apply them and keep what they know about the items
local M = dofile((arg[0]:match("^(.*[/\\])") or "") .. "wowmock.lua")
local function say(...) io.write(table.concat({...}, " "), "\n") end
local function check(label, cond) say(cond and "  OK  " or "  FAIL", label) end
local VM = M.load(arg[1], { "Core.lua", "BankScanner.lua", "Comms.lua", "Ledger.lua", "Fulfillment.lua", "Delivery.lua", "Ranking.lua", "Minimap.lua", "UI.lua" })
M.fire("ADDON_LOADED", "VaultManager"); M.fire("PLAYER_LOGIN"); M.fire("PLAYER_ENTERING_WORLD", true, false); M.advance(6)
local function recv(msg, sender) M.fire("CHAT_MSG_ADDON", "VMGR_V1", msg .. "|Test Guild", "GUILD", sender) end
local function sentCount(prefix) local n = 0 for _, m in ipairs(M.sent) do if m:find("^" .. prefix) then n = n + 1 end end return n end

M.bank.open = true
M.fire("GUILDBANKBAGSLOTS_CHANGED"); M.advance(20)
check("first scan sends a full snapshot", sentCount("INV_META") >= 1)

-- 1) Unchanged contents: the scan time is confirmed and only an empty delta goes out (no items)
M.sent = {}
local before = VM.db.inventory.lastScan
M.epoch = M.epoch + 3600   -- an hour later
VM.BankScanner:SchedulePostWithdrawScan(); M.advance(20)
check("unchanged vault: scan time confirmed", VM.db.inventory.lastScan > before)
local emptyDelta = false for _, m in ipairs(M.sent) do if m:find("^INV_DELTA|%d+|%d+|[^|]*|%d+|0|0|0|") then emptyDelta = true end end
check("unchanged vault: only an empty delta is sent", emptyDelta and sentCount("INV_META") == 0 and sentCount("INV_ITEM") == 0)

-- 2) One stack changes: only that item goes out as a delta
M.sent = {}
M.bank.tabs[1][3] = nil
VM.BankScanner:SchedulePostWithdrawScan(); M.advance(20)
check("small change sent as delta", sentCount("INV_DELTA") >= 1 and sentCount("INV_META") == 0 and sentCount("INV_ITEM") == 0)

-- 3) An older member online: full snapshot instead
recv("HELLO|7|1|0|0|0|0|0|1.5.0", "Mango")
M.sent = {}
M.bank.tabs[1][3] = { id = 14047, count = 20 }
VM.BankScanner:SchedulePostWithdrawScan(); M.advance(30)
check("older peer online -> full snapshot", sentCount("INV_META") >= 1 and sentCount("INV_DELTA") == 0)
VM.Comms.peerVersions = {}

-- 3b) Receiving a confirmation of our snapshot: newer time, no item changes
local invC = VM.db.inventory
local baseC = invC.lastScan
local countBefore = 0 for _ in pairs(invC.tabs[1].items) do countBefore = countBefore + 1 end
recv(string.format("INV_DELTA|%d|%d|Kaiju|123456|0|0|0||||||", baseC, baseC + 30), "Kaiju Noy")
local countAfter = 0 for _ in pairs(invC.tabs[1].items) do countAfter = countAfter + 1 end
check("confirmation updates the scan time and scanner", invC.lastScan == baseC + 30 and invC.lastScanBy == "Kaiju" and countAfter == countBefore)

-- 4) Receiving a delta built on our snapshot
local inv = VM.db.inventory
local base = inv.lastScan
local belt = inv.tabs[1].items[19146]
belt.cachedCategory = "Gear"; belt.infoChecked = true
recv(string.format("INV_DELTA|%d|%d|Kaiju|123456|1|14047|7|Runecloth|icon|400|Trade Goods|", base, base + 60), "Kaiju Noy")
check("delta applied on matching base", inv.lastScan == base + 60 and inv.tabs[1].items[14047] and inv.tabs[1].items[14047].count == 7)
check("other items keep their category", inv.tabs[1].items[19146] and inv.tabs[1].items[19146].cachedCategory == "Gear")
recv(string.format("INV_DELTA|%d|%d|Kaiju|123456|1|19146|0||||||", base, base + 60), "Kaiju Noy")
check("second change of the same delta applied (removal)", inv.tabs[1].items[19146] == nil)

-- 5) A delta on a snapshot we do not have is ignored
recv(string.format("INV_DELTA|%d|%d|Kaiju|1|1|14047|1|Runecloth|icon|400||", base - 999, base + 999), "Kaiju Noy")
check("delta on unknown base ignored", inv.lastScan == base + 60 and inv.tabs[1].items[14047].count == 7)
VM.UI:Toggle(); VM.UI:SelectTab(1); M.advance(2)
M.dumpErrors("final")
