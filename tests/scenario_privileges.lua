-- Rank and ownership rules in the request workflow
local M = dofile((arg[0]:match("^(.*[/\\])") or "") .. "wowmock.lua")
local function say(...) io.write(table.concat({...}, " "), "\n") end
local function check(label, cond) say(cond and "  OK  " or "  FAIL", label) end
local VM = M.load(arg[1], { "Core.lua", "BankScanner.lua", "Comms.lua", "Ledger.lua", "Fulfillment.lua", "Delivery.lua", "Ranking.lua", "Minimap.lua", "UI.lua" })
M.fire("ADDON_LOADED", "VaultManager"); M.fire("PLAYER_LOGIN"); M.fire("PLAYER_ENTERING_WORLD", true, false); M.advance(6)
local function recv(msg, sender) M.fire("CHAT_MSG_ADDON", "VMGR_V1", msg .. "|Test Guild", "GUILD", sender) end
VM:SetOfficerRank(2, true)  -- Raid Leader is a delegated officer rank
local link = M.items[19146].link
local function mk(id, status, extra)
    local t = time() - 100
    local r = { id = id, requester = "Mango Tidecaller", itemID = 19146, itemLink = link, itemName = "Devout Belt", count = 1, tab = 1,
        status = status, createdAt = t, updatedAt = t, quotedTotalPrice = 50000, priceMode = "PERCENT", pricePercent = 50 }
    for k, v in pairs(extra or {}) do r[k] = v end
    VM.db.requests[id] = r
    return r
end
local function payments(id) local n = 0 for _, tx in pairs(VM.db.ledger) do if tx.source == "PAYMENT" and tx.fulfillmentId == id then n = n + 1 end end return n end

-- 1) Complete clicked twice: one payment
mk("C1", "PREPARED", { preparedBy = VM:GetPlayerName(), preparedAt = time() })
VM.Fulfillment:CompleteManually("C1", true)
VM.Fulfillment:CompleteManually("C1", true)
check("double Complete records one payment", VM.db.requests.C1.status == "FULFILLED" and payments("C1") == 1)

-- 2) Another officer's prepared order: no reject, release or write-off while they are an active officer
mk("P1", "PREPARED", { preparedBy = "Raidboss Lead", preparedAt = time() })
VM.Fulfillment:RejectRequest("P1"); VM.Fulfillment:ReleasePreparedRequest("P1"); VM.Fulfillment:WriteOffRequest("P1")
check("active officer's prepared order untouched", VM.db.requests.P1.status == "PREPARED")
-- ...but once their rank is no longer an officer rank, it can be written off
VM:SetOfficerRank(2, false)
check("demoted preparer counts as gone", VM.Fulfillment:IsPreparerGone(VM.db.requests.P1))
VM.Fulfillment:WriteOffRequest("P1")
check("write-off allowed after demotion", VM.db.requests.P1.status == "WRITTEN_OFF")
VM:SetOfficerRank(2, true)

-- 3) Approved request being withdrawn by another officer: no reject, member cannot cancel
mk("A1", "APPROVED", { approvedBy = "Raidboss Lead", preparedBy = "Raidboss Lead", preparedAt = time() })
VM.Fulfillment:RejectRequest("A1")
check("claimed request not rejected by another officer", VM.db.requests.A1.status == "APPROVED")
M.playerRank = 3; M.playerName = "Mango"
VM.Fulfillment:CancelOwnRequest("A1")
check("member cannot cancel during a withdrawal", VM.db.requests.A1.status == "APPROVED")
M.playerRank = 1; M.playerName = "Thallock"
local a1 = VM.db.requests.A1
recv(string.format("REQ|A1|Mango Tidecaller|19146|1|1|REJECTED|%d|%d|||1|PERCENT|50|Devout Belt||0|%d|50000|0||CANCELLED|Raidboss Lead|%d|", a1.createdAt, time() + 5, time() + 5, a1.preparedAt), "Mango Tidecaller")
check("member cancel from sync ignored during a withdrawal", VM.db.requests.A1.status == "APPROVED")
-- Claim expired: the member can cancel again
a1.preparedAt = time() - 600
M.playerRank = 3; M.playerName = "Mango"
VM.Fulfillment:CancelOwnRequest("A1")
check("member can cancel once the claim expired", VM.db.requests.A1.status == "REJECTED")
M.playerRank = 1; M.playerName = "Thallock"

-- 4) Members cannot record payments, refunds or deletions through sync
recv(string.format("TX|FAKE1|IN|Mango Tidecaller|0|1|500000|0|%d|Mango|PAYMENT|Gold Deposit|GOLD|0|%d", time(), time()), "Mango Tidecaller")
recv(string.format("TX|FAKE2|OUT|Mango Tidecaller|0|1|500000|0|%d|Mango|REFUND|Gold Withdrawal|GOLD|0|%d", time(), time()), "Mango Tidecaller")
check("member PAYMENT/REFUND messages ignored", VM.db.ledger.FAKE1 == nil and VM.db.ledger.FAKE2 == nil)
M.dumpErrors("final")

-- 5) Officer ranks follow the game automatically (Officer Chat in Guild Control); the Settings
--    option only edits ranks whose permissions the client cannot read
local rankFlags = { [3] = { true, true, true } }   -- rank order 3 = Raid Leader has officer chat
_G.GuildControlSetRank = function(order) _G.__selRank = order end
_G.GuildControlGetRankFlags = function() local f = rankFlags[_G.__selRank] or { true, true, false } return unpack(f) end
VM.db.officerRanks = nil
VM:SyncOfficerRanksFromGame(true)
check("rank with officer chat gets officer functions automatically", VM:IsOfficerRank(2) and not VM:IsOfficerRank(3))
rankFlags[3] = { true, true, false }
VM:SyncOfficerRanksFromGame(true)
check("rank that lost officer chat loses them again", not VM:IsOfficerRank(2))
-- A client that cannot read rank permissions changes nothing
_G.GuildControlSetRank, _G.GuildControlGetRankFlags = nil, nil
VM:SetOfficerRank(2, true)
VM:SyncOfficerRanksFromGame(true)
check("unknown permissions leave the list unchanged", VM:IsOfficerRank(2))
VM.UI:Toggle(); VM.UI:SelectTab(6); M.advance(1)
local p6 = _G["VaultManagerMainFrame"].panels[6]
local cbRank = {}
for _, cb in ipairs(p6.rankChecks or {}) do if cb.rankIndex then cbRank[cb.rankIndex] = cb end end
check("officer rank section in Settings", cbRank[2] ~= nil and cbRank[3] ~= nil)
check("admin ranks are fixed", cbRank[1] ~= nil and cbRank[1]:GetChecked() and not cbRank[1]:IsEnabled())
check("unreadable permissions: rank shown ticked and editable", cbRank[2]:GetChecked() and cbRank[2]:IsEnabled())
cbRank[3]:SetChecked(true); cbRank[3]:Click()
check("ticking a rank makes it an officer rank", VM:IsOfficerRank(3))
cbRank[3]:SetChecked(false); cbRank[3]:Click()
check("unticking removes it again", not VM:IsOfficerRank(3) and VM:IsOfficerRank(2))
-- Readable permissions: the checkbox follows Guild Control and is locked
_G.GuildControlSetRank = function(order) _G.__selRank = order end
_G.GuildControlGetRankFlags = function() local f = rankFlags[_G.__selRank] or { true, true, false } return unpack(f) end
rankFlags[3] = { true, true, true }
VM.UI:RefreshSettings()
check("readable permissions lock the checkbox", not cbRank[2]:IsEnabled())
_G.GuildControlSetRank, _G.GuildControlGetRankFlags = nil, nil
VM:SetOfficerRank(2, true)

-- 6) Officer's own request is debt; Pay now records the payment and deposits it
VM.SELF_DEBT_SINCE = 0
local own = mk("O1", "FULFILLED", { requester = VM:GetPlayerName(), completedMethod = "BANK", completedAt = time() })
check("own withdrawal is owed", VM.Fulfillment:GetOwedAmount(own) == 50000)
local deposited = 0
_G.DepositGuildBankMoney = function(c) deposited = deposited + c end
VM.Fulfillment:PayOwnRequest("O1")
check("pay now records payment and deposits", VM.Fulfillment:GetOwedAmount(own) == 0 and deposited == 50000 and VM.Ledger:GetHeldCash(VM:GetPlayerName()) >= 50000)

-- 7) A PREPARED request does not block a new request for the same item
mk("X1", "PREPARED", { requester = VM:GetPlayerName(), preparedBy = "Raidboss Lead", preparedAt = time() })
local qty = VM.Fulfillment:GetMyOpenRequestCount(19146, 1)
check("prepared request does not block a new one", qty == 0)

-- 8) Claim age uses the server clock (a local clock off by an hour does not matter)
local realTime = time
local realServer = _G.GetServerTime
_G.GetServerTime = function() return 2000000000 end
local c1 = mk("CL1", "APPROVED", { preparedBy = "Raidboss Lead", preparedAt = 2000000000 - 30 })
check("claim active by server time", VM.Fulfillment:GetActiveClaim(c1) == "Raidboss Lead")
c1.preparedAt = 2000000000 - 600
check("claim expired by server time", VM.Fulfillment:GetActiveClaim(c1) == nil)
_G.GetServerTime = realServer
M.dumpErrors("rules")
