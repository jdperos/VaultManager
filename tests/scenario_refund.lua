-- Refund: member returns a delivered item -> sale and return net to 0g, payment refunded, debt cleared
local M = dofile((arg[0]:match("^(.*[/\\])") or "") .. "wowmock.lua")
local function say(...) io.write(table.concat({...}, " "), "\n") end
local function check(label, cond) say(cond and "  OK  " or "  FAIL", label) end
local VM = M.load(arg[1], { "Core.lua", "BankScanner.lua", "Comms.lua", "Ledger.lua", "Fulfillment.lua", "Delivery.lua", "Ranking.lua", "Minimap.lua", "UI.lua" })
M.fire("ADDON_LOADED", "VaultManager"); M.fire("PLAYER_LOGIN"); M.fire("PLAYER_ENTERING_WORLD", true, false); M.advance(6)
M.bank.open = true; M.fire("GUILDBANKBAGSLOTS_CHANGED"); M.advance(5)
local me = VM:GetPlayerName()
local link = M.items[19146].link

local function delivered(id, paid)
    local t = time() - 600
    VM.db.requests[id] = { id = id, requester = "Mango Tidecaller", itemID = 19146, itemLink = link, itemName = "Devout Belt", count = 1, tab = 1,
        status = "FULFILLED", completedMethod = "TRADE", completedAt = t, createdAt = t - 60, updatedAt = t, quotedTotalPrice = 50000,
        priceMode = "PERCENT", pricePercent = 50, preparedBy = me }
    VM.db.ledger["CH_" .. id] = { id = "CH_" .. id, type = "OUT", player = "Mango Tidecaller", rawSender = me, itemID = 19146, itemLink = link,
        itemName = "Devout Belt", count = 1, unitPriceAtTime = 100000, chargedTotalPrice = 50000, timestamp = t, updatedAt = t,
        source = "REQUEST", fulfillmentId = id, priceMode = "PERCENT", pricePercent = 50 }
    if paid > 0 then VM.Ledger:RecordPayment("Mango Tidecaller", paid, me, "TRADE", nil, id) end
end
local function returnItem()
    table.insert(M.bank.log[1], 1, { type = "deposit", name = "Mango", link = link, count = 1 })
    VM.BankScanner:SchedulePostWithdrawScan(); M.advance(5)
end

-- 1) Paid 5g, item not returned yet: Refund explains and changes nothing
delivered("R1", 50000)
M.prints = {}
VM.Fulfillment:RefundRequest("R1")
local told = false for _, p in ipairs(M.prints) do if p:find("back in the Guild Bank first") then told = true end end
check("refund needs the item back first", told and not VM.Ledger:IsSaleCancelled("R1"))
check("officer holds the payment", VM.Ledger:GetHeldCash(me) == 50000)

-- 2) Item returned -> refund
returnItem()
local info = VM.Fulfillment:GetRefundInfo(VM.db.requests.R1)
check("return deposit found", info and info.deposit ~= nil and info.paid == 50000)
VM.Fulfillment:RefundRequest("R1")
local refundTx for _, tx in pairs(VM.db.ledger) do if tx.source == "REFUND" and tx.fulfillmentId == "R1" then refundTx = tx end end
check("sale cancelled (charge and return paired)", VM.Ledger:IsSaleCancelled("R1") and info.deposit.voided == true)
check("refund booked as gold OUT on the member", refundTx and refundTx.type == "OUT" and refundTx.unitPriceAtTime == 50000)
check("officer no longer holds the refunded payment", VM.Ledger:GetHeldCash(me) == 0)
local _, byReq = VM.Ledger:GetPaymentCustody()
check("request shows refunded", byReq.R1 and byReq.R1.refunded == 50000 and byReq.R1.held == 0)
check("no refund offered twice", VM.Fulfillment:GetRefundInfo(VM.db.requests.R1) == nil)
local groups = VM.Ledger:GetAggregatedByMain(false, "ALL")
local g for _, gg in pairs(groups) do if gg.mainName == "Mango Tidecaller" then g = gg end end
local net = g and ((g.totalInValue or 0) - (g.totalOutValue or 0)) or 0
check("member nets to 0g for sale, payment and refund", g and net == 0)

-- 3) Unpaid trade delivery returned: debt cleared, nothing refunded
delivered("R2", 0)
check("unpaid delivery owes", VM.Fulfillment:GetOwedAmount(VM.db.requests.R2) == 50000)
returnItem()
VM.Fulfillment:RefundRequest("R2")
local r2refund = false for _, tx in pairs(VM.db.ledger) do if tx.source == "REFUND" and tx.fulfillmentId == "R2" then r2refund = true end end
check("debt cleared after return", VM.Fulfillment:GetOwedAmount(VM.db.requests.R2) == 0 and not r2refund)

VM.UI:Toggle(); VM.UI:SelectTab(2); VM.UI:SelectTab(3); M.advance(1)
M.dumpErrors("final")
