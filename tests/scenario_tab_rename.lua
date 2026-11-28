-- Tab names: unnamed tabs show "Tab 1", officers suggest names, the Guild Master approves at the bank
local M = dofile((arg[0]:match("^(.*[/\\])") or "") .. "wowmock.lua")
local function say(...) io.write(table.concat({...}, " "), "\n") end
local function check(label, cond) say(cond and "  OK  " or "  FAIL", label) end
local VM = M.load(arg[1], { "Core.lua", "BankScanner.lua", "Comms.lua", "Ledger.lua", "Fulfillment.lua", "Delivery.lua", "Ranking.lua", "Minimap.lua", "UI.lua" })
M.fire("ADDON_LOADED", "VaultManager"); M.fire("PLAYER_LOGIN"); M.fire("PLAYER_ENTERING_WORLD", true, false); M.advance(6)
local function recv(msg, sender) M.fire("CHAT_MSG_ADDON", "VMGR_V1", msg .. "|Test Guild", "GUILD", sender) end
M.bank.open = true; M.fire("GUILDBANKBAGSLOTS_CHANGED"); M.advance(5)

check("unnamed tab shown as 'Tab 1' (no duplicate)", VM:FormatTabLabel(1) == "Tab 1")

-- Officer (rank 1) suggests a name
M.sent = {}
VM:ProposeTabRename(1, "Consumables"); M.advance(5)
local sent = false for _, m in ipairs(M.sent) do if m:find("^TABREN|1|Consumables|") then sent = true end end
check("suggestion stored and synced", VM:GetPendingTabRename(1) and VM:GetPendingTabRename(1).name == "Consumables" and sent)
check("name not used before approval", VM:FormatTabLabel(1) == "Tab 1")

-- A member cannot suggest names for the guild
recv("TABREN|1|Hacked|Mango|" .. (time() + 100), "Mango")
check("member suggestion ignored", VM:GetPendingTabRename(1).name == "Consumables")

-- Guild Master approves at the bank (this client has no rename API: Vault Manager name only)
M.playerRank = 0; _G.IsGuildLeader = function() return true end
VM.Fulfillment:PromptTabRenames(); M.advance(1)
VM:ResolveTabRename(1, true); M.advance(2)
check("approved name used in Vault Manager", VM:FormatTabLabel(1) == "Tab 1: Consumables")
check("suggestion cleared after approval", VM:GetPendingTabRename(1) == nil)

-- Later renamed in the game to something else: the game name wins
VM.db.inventory.tabs[1].name = "Raid Mats"
check("game name wins after an in-game rename", VM:FormatTabLabel(1) == "Tab 1: Raid Mats")

-- Received approval from an admin is applied, from a member ignored
recv("TABALIAS|2|Gear|Tab 2|" .. (time() + 200) .. "|Mango", "Mango")
check("alias from member ignored", not (VM.db.tabAliases and VM.db.tabAliases[2]))
VM.UI:Toggle(); for i = 1, 6 do VM.UI:SelectTab(i) end; M.advance(1)
M.dumpErrors("final")
