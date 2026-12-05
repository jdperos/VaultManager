-- Roster & Mains: levels shown, sorting by level, finding characters by level
local M = dofile((arg[0]:match("^(.*[/\\])") or "") .. "wowmock.lua")
local function say(...) io.write(table.concat({...}, " "), "\n") end
local function check(label, cond) say(cond and "  OK  " or "  FAIL", label) end
local VM = M.load(arg[1], { "Core.lua", "BankScanner.lua", "Comms.lua", "Ledger.lua", "Fulfillment.lua", "Delivery.lua", "Ranking.lua", "Minimap.lua", "UI.lua" })
M.fire("ADDON_LOADED", "VaultManager"); M.fire("PLAYER_LOGIN"); M.fire("PLAYER_ENTERING_WORLD", true, false); M.advance(6)
M.roster[2][4] = 60                                                  -- Mango Tidecaller 60
M.roster[#M.roster + 1] = { "Mangolini Alt", "Member", 3, 20, "Mage", "", "", "", false, 0, "MAGE" }
M.roster[#M.roster + 1] = { "Mangobank Bank", "Member", 3, 5, "Rogue", "", "", "", false, 0, "ROGUE" }
VM:UpdateRosterCache()
VM:SetMainCharacter("Mango Tidecaller", { "Mangolini Alt", "Mangobank Bank" })
check("level from roster", VM:GetMemberLevel("Mangolini Alt") == 20 and VM:GetMemberLevel("Mango") == 60)

VM.UI:Toggle(); VM.UI:SelectTab(5); M.advance(1)
local panel = _G["VaultManagerMainFrame"].panels[5]
local function visibleRows()
    local out = {}
    for _, r in ipairs(panel.treeScroll.rows) do
        if r:IsShown() then out[#out + 1] = { name = r.charName, level = r.levelText:GetText() } end
    end
    return out
end

-- Type 20 in the filter: Mango's level-20 alt shows up
panel.searchBox:SetText("20"); panel.searchBox:GetScript("OnTextChanged")(panel.searchBox); M.advance(1)
VM.UI:RefreshRoster()
local found = false
for _, r in ipairs(visibleRows()) do if r.name == "Mangolini Alt" and (r.level or ""):find("Lvl 20") then found = true end end
check("filter by level finds the level-20 alt with its level", found)
local onlyLevel20 = true
for _, r in ipairs(visibleRows()) do if r.name == "Mangobank Bank" then onlyLevel20 = false end end
check("other alts of the same main are hidden by a level filter", onlyLevel20)

-- Sort alts by level (low-high)
panel.searchBox:SetText(""); panel.searchBox:GetScript("OnTextChanged")(panel.searchBox)
VM.db.uiPrefs.rosterSort = "LEVEL_ASC"
VM.UI:RefreshRoster()
-- expand everything so the alt order is visible
panel.toggleAllBtn:GetScript("OnClick")(panel.toggleAllBtn); M.advance(1)
local order = {}
for _, r in ipairs(visibleRows()) do if r.name == "Mangobank Bank" or r.name == "Mangolini Alt" then order[#order + 1] = r.name end end
check("alts sorted by level low-high", order[1] == "Mangobank Bank" and order[2] == "Mangolini Alt")
VM.db.uiPrefs.rosterSort = "LEVEL_DESC"
VM.UI:RefreshRoster()
order = {}
for _, r in ipairs(visibleRows()) do if r.name == "Mangobank Bank" or r.name == "Mangolini Alt" then order[#order + 1] = r.name end end
check("alts sorted by level high-low", order[1] == "Mangolini Alt" and order[2] == "Mangobank Bank")
M.dumpErrors("final")
