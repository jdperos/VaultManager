-- Name resolution with the cached index: same rules as before (exact, case-insensitive, unambiguous first word)
local M = dofile((arg[0]:match("^(.*[/\\])") or "") .. "wowmock.lua")
local function say(...) io.write(table.concat({...}, " "), "\n") end
local function check(label, cond) say(cond and "  OK  " or "  FAIL", label) end
local VM = M.load(arg[1], { "Core.lua", "BankScanner.lua", "Comms.lua", "Ledger.lua", "Fulfillment.lua", "Delivery.lua", "Ranking.lua", "Minimap.lua", "UI.lua" })
M.fire("ADDON_LOADED", "VaultManager"); M.fire("PLAYER_LOGIN"); M.fire("PLAYER_ENTERING_WORLD", true, false); M.advance(6)
M.roster[#M.roster + 1] = { "Sukker Numse", "Member", 3, 60, "Mage", "", "", "", true, 0, "MAGE" }
M.roster[#M.roster + 1] = { "Sukker Bror", "Member", 3, 60, "Mage", "", "", "", true, 0, "MAGE" }
VM:UpdateRosterCache()
check("first word resolves to two-word name", VM:CanonicalActor("Mango") == "Mango Tidecaller")
check("case-insensitive match", VM:CanonicalActor("mango tidecaller") == "Mango Tidecaller")
check("ambiguous first name stays as is", VM:CanonicalActor("Sukker") == "Sukker")
check("exact two-word name", VM:CanonicalActor("Sukker Numse") == "Sukker Numse")
check("non-member unchanged", VM:CanonicalActor("Stranger") == "Stranger")
check("same character first/full", VM:IsSameCharacter("Mango", "Mango Tidecaller"))
-- Roster change: a new member is found right after the roster update
M.roster[#M.roster + 1] = { "Kaiju Noy", "Member", 3, 60, "Mage", "", "", "", true, 0, "MAGE" }
VM:UpdateRosterCache()
check("new member resolved after roster update", VM:CanonicalActor("Kaiju") == "Kaiju Noy")
check("main lookup uses the index", VM:GetMainFor("Kaiju") == "Kaiju Noy")
M.dumpErrors("final")
