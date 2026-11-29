-- Admin ranks (0 Guild Master, 1 officer rank) alone may change configuration; delegated ranks may not
local M = dofile((arg[0]:match("^(.*[/\\])") or "") .. "wowmock.lua")
local function say(...) io.write(table.concat({...}, " "), "\n") end
local function check(label, cond) say(cond and "  OK  " or "  FAIL", label) end
table.insert(M.roster, { "Boss Master", "Guild Master", 0, 60, "Warrior", "", "", "", true, 0, "WARRIOR" })
local VM = M.load(arg[1], { "Core.lua", "BankScanner.lua", "Comms.lua", "Ledger.lua", "Fulfillment.lua", "Ranking.lua", "Minimap.lua", "UI.lua" })
M.fire("ADDON_LOADED", "VaultManager"); M.fire("PLAYER_LOGIN"); M.fire("PLAYER_ENTERING_WORLD", true, false); M.advance(6)
local function recv(msg, sender) M.fire("CHAT_MSG_ADDON", "VMGR_V1", msg .. "|Test Guild", "GUILD", sender) end

check("officer rank (1) is admin", VM:IsAdmin())
VM:SetOfficerRank(2, true)
check("admin delegates Raid Leader", VM:IsOfficerName("Raidboss Lead") and not VM:IsAdminName("Raidboss Lead"))
VM:SetOfficerRank(1, false)
check("admin rank cannot be removed", VM:IsOfficerRank(1))

-- A delegated officer (Raid Leader) tries to add the Member rank via sync -> rejected
recv("ORANKS|2,3|1764399999|Raidboss Lead", "Raidboss")
check("ORANKS from delegated rank rejected", not VM:IsOfficerRank(3))
-- A tab rule from a delegated rank is rejected
local sig = VM:ComputeRuleSignature("Test Guild", 1, { mode = "FREE", percent = 50, updatedBy = "Raidboss Lead", updatedAt = 1764399999 })
recv("RULE|1|FREE|50|1764399999|Raidboss Lead|" .. sig, "Raidboss")
check("RULE from delegated rank rejected", VM.db.tabRules[1] == nil or VM.db.tabRules[1].updatedBy ~= "Raidboss Lead")

-- Valuation is always the current AH price (stored price only as fallback)
local tx = VM.Ledger:RecordDeposit("Mango", 14047, M.items[14047].link, 20, "BANK_LOG")
tx.unitPriceAtTime = 999
check("live price used for display", VM.Ledger:GetTransactionValue(tx) == 400 * 20)

-- Local client running as the delegated Raid Leader
M.playerRank = 2; M.playerName = "Raidboss"
check("delegated rank is officer", VM:IsOfficer())
check("delegated rank is not admin", not VM:IsAdmin())
VM:SetOfficerRank(3, true)
check("delegated rank cannot change officer ranks", not VM:IsOfficerRank(3))
VM:SetTabRule(1, "PERCENT", 50)
check("delegated rank cannot change tab rules", VM.db.tabRules[1] == nil or VM.db.tabRules[1].mode ~= "PERCENT")


-- Plain member
M.playerRank = 3; M.playerName = "Mango"
check("member is not officer", not VM:IsOfficer())
VM.UI:Toggle(); VM.UI:SelectTab(6); M.advance(1)
M.dumpErrors("final")

-- Sync compatibility line in Settings (replaces the bare protocol number)
M.playerRank = 1; M.playerName = "Thallock"
-- same protocol, but Mango runs an older addon version (the mock client reports 1.4.3)
recv("HELLO|8|1|0|0|0|0|0|1.4.3", "Raidboss")
recv("HELLO|8|1|0|0|0|0|0|1.4.2", "Mango")
local seen, outdated = VM.Comms:GetPeerCompatibility()
check("peers seen and outdated member detected", seen == 2 and #outdated == 1 and outdated[1] == "Mango")
-- VER reply from a member who was already online: version and data state recorded, no data sync triggered
recv("VER|8|1|1.4.3|1.5.1-dev.7|0|0|0", "Kaiju Noy")
local st = {} for _, p in ipairs(VM.Comms:GetPeerStatusList()) do st[p.name] = p end
check("VER reply recorded with build", st["Kaiju Noy"] and st["Kaiju Noy"].build == "1.5.1-dev.7" and st["Kaiju Noy"].versionState == "same")
check("older member listed as older", st["Mango"] and st["Mango"].versionState == "older")
VM.UI:ShowSyncStatus(); M.advance(1)
VM.UI:Toggle(); VM.UI:SelectTab(6); M.advance(0.5)
M.dumpErrors("compat")

-- Members & Versions: a report from before our latest change is "pending", a newer report "current";
-- opening the window asks members for their status and answers refresh it while open
VM.Comms.peerVersions = {}
local t0 = time()
recv(string.format("VER|8|1|1.4.3||%d|%d|%d", 0, 0, 0), "Kaiju Noy")
VM.db.inventory.lastScan = t0 + 120          -- our own bank scan after their report
local st2 = {} for _, p in ipairs(VM.Comms:GetPeerStatusList()) do st2[p.name] = p end
check("report from before our change is 'not confirmed yet'", st2["Kaiju Noy"] and st2["Kaiju Noy"].dataState == "pending")
M.sent = {}
VM.Comms.lastManualSyncAt = 0
if _G["VaultManagerTabHelp"] then _G["VaultManagerTabHelp"]:Hide() end
VM.UI:ShowSyncStatus(); M.advance(3)
local asked = false for _, m in ipairs(M.sent) do if m:find("^HELLO|") then asked = true end end
check("opening Members & Versions asks members for their status", asked)
local before = _G["VaultManagerTabHelp"].body:GetText()
recv(string.format("VER|8|1|1.4.3||%d|%d|%d", t0 + 120, VM.Comms:GetMaxTimestamp(VM.db.requests, "updatedAt"), VM.Comms:GetMaxTimestamp(VM.db.ledger, "updatedAt")), "Kaiju Noy")
local after = _G["VaultManagerTabHelp"].body:GetText()
check("answer refreshes the open window", after ~= before and after:find("data up to date") ~= nil)
M.dumpErrors("sync status")
