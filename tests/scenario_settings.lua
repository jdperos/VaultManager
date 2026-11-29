-- Settings page: dropdowns, row checkboxes and tab rules work and are dimmed for non-officers
local M = dofile((arg[0]:match("^(.*[/\\])") or "") .. "wowmock.lua")
local function say(...) io.write(table.concat({...}, " "), "\n") end
local function check(label, cond) say(cond and "  OK  " or "  FAIL", label) end
local VM = M.load(arg[1], { "Core.lua", "BankScanner.lua", "Comms.lua", "Ledger.lua", "Fulfillment.lua", "Delivery.lua", "Ranking.lua", "Minimap.lua", "UI.lua" })
M.fire("ADDON_LOADED", "VaultManager"); M.fire("PLAYER_LOGIN"); M.fire("PLAYER_ENTERING_WORLD", true, false); M.advance(6)
M.bank.open = true; M.fire("GUILDBANKBAGSLOTS_CHANGED"); M.advance(5)
VM.UI:Toggle(); VM.UI:SelectTab(6); M.advance(1)
local panel = _G["VaultManagerMainFrame"].panels[6]
check("settings panel built", panel and panel.delivDropdown and panel.scaleDropdown and panel.tabRuleRows[1])

-- Dropdown: delivery preference via the choice menu
panel.delivDropdown:GetScript("OnClick")(panel.delivDropdown)
local menu = _G["VaultManagerChoiceMenu"]
check("choice menu opens", menu and menu:IsShown())
menu.buttons[3]:GetScript("OnClick")(menu.buttons[3])   -- Trade
check("delivery preference set to Trade", VM.db.uiPrefs.deliveryPref == "TRADE")
panel.delivDropdown:GetScript("OnClick")(panel.delivDropdown)
menu.buttons[1]:GetScript("OnClick")(menu.buttons[1])   -- No preference
check("delivery preference cleared", VM.db.uiPrefs.deliveryPref == nil)

-- Dropdown: window scale
panel.scaleDropdown:GetScript("OnClick")(panel.scaleDropdown)
menu.buttons[5]:GetScript("OnClick")(menu.buttons[5])   -- 125%
check("window scale 125%", math.abs((VM.db.uiPrefs.uiScale or 0) - 1.25) < 0.001)

-- Checkbox: chat messages off
panel.chatNotifCb:SetChecked(false); panel.chatNotifCb:GetScript("OnClick")(panel.chatNotifCb)
check("chat messages turned off", VM.db.uiPrefs.enableChatNotifications == false)

-- Tab rule: choose % of AH, 40%, save
local r = panel.tabRuleRows[1]
r.modeDropdown:GetScript("OnClick")(r.modeDropdown)
menu.buttons[2]:GetScript("OnClick")(menu.buttons[2])   -- % of AH price
check("unsaved change marked", r.selectedMode == "PERCENT")
r.pctBox:SetText("40")
r.saveBtn:GetScript("OnClick")(r.saveBtn)
local rule = VM:GetTabRule(1)
check("tab rule saved as 40% of AH", rule.mode == "PERCENT" and rule.percent == 40)

-- Two sections: Member open, Officer (with Guild Configuration) closed by default; remembered
VM.db.uiPrefs.settingsOpen = nil
VM.UI:RefreshSettings()
check("member section open by default", panel.delivRow:IsShown())
check("officer section closed by default", not panel.tabRuleRows[1]:IsShown() and not panel.adminSec:IsShown())
VM.db.uiPrefs.settingsOpen = { member = false, officer = true }
VM.UI:RefreshSettings()
check("closing member hides its rows", not panel.delivRow:IsShown())
check("opening officer shows guild configuration", panel.adminSec:IsShown() and panel.tabRuleRows[1]:IsShown())
VM.db.uiPrefs.settingsOpen = nil

-- Member: officer and guild sections dimmed
M.playerRank = 3; M.playerName = "Mango"
local alphas = {}
for _, sec in ipairs({ "officerSec", "adminSec" }) do
    local f = panel[sec]
    f.SetAlpha = function(selfF, a) alphas[sec] = a end
end
VM.UI:RefreshSettings()
check("officer section dimmed for members", (alphas.officerSec or 1) < 1 and (alphas.adminSec or 1) < 1)
M.dumpErrors("final")
