-- Bank events away from the bank must not wipe the vault; held payments deposited as plain gold become transfers
local M = dofile((arg[0]:match("^(.*[/\\])") or "") .. "wowmock.lua")
local function say(...) io.write(table.concat({...}, " "), "\n") end
local function check(label, cond) say(cond and "  OK  " or "  FAIL", label) end
local VM = M.load(arg[1], { "Core.lua", "BankScanner.lua", "Comms.lua", "Ledger.lua", "Fulfillment.lua", "Delivery.lua", "Needs.lua", "Ranking.lua", "Minimap.lua", "UI.lua", "NeedsUI.lua" })
M.fire("ADDON_LOADED", "VaultManager"); M.fire("PLAYER_LOGIN"); M.fire("PLAYER_ENTERING_WORLD", true, false); M.advance(6)

-- 1) At the bank (window shown): the vault is scanned
M.bank.open = true; GuildBankFrame:Hide(); GuildBankFrame:Show(); M.advance(5)
local function countItems() local n = 0 for _, t in pairs(VM.db.inventory.tabs or {}) do for _ in pairs(t.items or {}) do n = n + 1 end end return n end
check("vault scanned at the bank", countItems() > 0)
VM.BankScanner:SetBankOpen(false, "test"); GuildBankFrame:Hide(); M.advance(1)

-- 2) Away from the bank: no slot data, a slot event arrives (another member at the bank)
VM.db.inventory = { lastScan = 0, scannedBy = "", gold = 0, tabs = {} }   -- e.g. after a guild reset
local savedTabs = M.bank.tabs
M.bank.tabs = { [1] = {} }
M.sent = {}
M.fire("GUILDBANKBAGSLOTS_CHANGED"); M.advance(6)
local sentInv = false for _, m in ipairs(M.sent) do if m:find("^INV_") then sentInv = true end end
check("no empty vault snapshot from a session without the bank window", not sentInv and (VM.db.inventory.lastScan or 0) == 0)
M.bank.tabs = savedTabs
VM.BankScanner:SetBankOpen(false, "test"); M.advance(1)

-- 3) An officer held a member payment and deposited it, but it was booked as a plain gold deposit
local me = VM:GetPlayerName()
VM.Ledger:RecordPayment("Mango Tidecaller", 50000, me, "TRADE", nil, "RQ1")
check("officer holds the payment", VM.Ledger:GetHeldCash(me) == 50000)
local dep = VM.Ledger:RecordGoldDeposit(me, 50000, "BANK_MONEY_LOG", me, me, time() + 60)
VM.Ledger:ReconcileHeldDeposits()
check("plain deposit converted to a transfer", dep.source == "TRANSFER" and dep.chargedTotalPrice == 50000)
check("nothing held any more", VM.Ledger:GetHeldCash(me) == 0)
M.dumpErrors()
