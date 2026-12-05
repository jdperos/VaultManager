-- A vault snapshot synced from a peer must not lock items into "Other" while item info is still loading
local M = dofile((arg[0]:match("^(.*[/\\])") or "") .. "wowmock.lua")
local function say(...) io.write(table.concat({...}, " "), "\n") end
local function check(label, cond) say(cond and "  OK  " or "  FAIL", label) end
local VM = M.load(arg[1], { "Core.lua", "BankScanner.lua", "Comms.lua", "Ledger.lua", "Fulfillment.lua", "Delivery.lua", "Ranking.lua", "Minimap.lua", "UI.lua" })
M.fire("ADDON_LOADED", "VaultManager"); M.fire("PLAYER_LOGIN"); M.fire("PLAYER_ENTERING_WORLD", true, false); M.advance(6)
local function recv(msg, sender) M.fire("CHAT_MSG_ADDON", "VMGR_V1", msg .. "|Test Guild", "GUILD", sender) end
VM.db.inventory.lastScan = 1
local ts = time()
-- Item info not loaded yet on this client
local realGII = _G.GetItemInfo
_G.GetItemInfo = function() return nil end
M.tooltipLines = 2 -- tooltip looks loaded, item info is not
recv(string.format("INV_META|%d|Mango|1000|1", ts), "Mango Tidecaller")
recv(string.format("INV_TAB|%d|1|Tab 1|icon|1", ts), "Mango Tidecaller")
recv(string.format("INV_ITEM|%d|1|19146|1|Devout Belt||icon|100|Other|", ts), "Mango Tidecaller")
VM.UI:Toggle(); VM.UI:SelectTab(1); M.advance(2)
local item = VM.db.inventory.tabs[1].items[19146]
check("synced item stored", item ~= nil and item.itemType == nil)
check("no category locked while info missing", item and item.cachedCategory ~= "Other" or (item and not item.infoChecked))
-- Item info arrives
_G.GetItemInfo = realGII
VM.UI:RefreshAll(); M.advance(1)
check("belt becomes Gear once info is loaded", item and item.cachedCategory == "Gear")
check("category remembered per item", VM.db.itemCats and VM.db.itemCats[19146] == "Gear")
-- Next snapshot from a peer: remembered category is used right away, even without item info
_G.GetItemInfo = function() return nil end
recv(string.format("INV_META|%d|Mango|1000|1", ts + 10), "Mango Tidecaller")
recv(string.format("INV_TAB|%d|1|Tab 1|icon|1", ts + 10), "Mango Tidecaller")
recv(string.format("INV_ITEM|%d|1|19146|1|Devout Belt||icon|100||", ts + 10), "Mango Tidecaller")
VM.UI:RefreshAll(); M.advance(2)
local item2 = VM.db.inventory.tabs[1].items[19146]
check("remembered category used after next sync", item2 and item2.cachedCategory == "Gear")
_G.GetItemInfo = realGII
M.dumpErrors("final")
