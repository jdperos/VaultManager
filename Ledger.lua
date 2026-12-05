local _, VM = ...
VM.Ledger = {}
local Ledger = VM.Ledger

Ledger.GUILD_CATEGORIES = { "RAID", "MEMBER", "TABS" }
Ledger.GUILD_CATEGORY_LABELS = {
    RAID = "Raid",
    MEMBER = "Member",
    TABS = "Tabs",
}

function Ledger:NormalizeGuildCategory(cat)
    if not cat or cat == "" then return nil end
    local u = strupper(strtrim(tostring(cat)))
    if u == "RAID" or u == "RAIDS" then return "RAID" end
    if u == "MEMBER" or u == "MEMBERS" then return "MEMBER" end
    if u == "TAB" or u == "TABS" then return "TABS" end
    return nil
end

function Ledger:GetGuildCategoryLabel(cat)
    local norm = self:NormalizeGuildCategory(cat)
    return norm and self.GUILD_CATEGORY_LABELS[norm] or nil
end

local function GenerateTxID(prefix)
    local forced = VM.TakePendingTxId and VM:TakePendingTxId()
    if forced then return forced end
    return string.format("%s_%d_%d", prefix, time(), math.random(10000, 99999))
end

function Ledger:RecordFulfillment(req, officerName, customTimestamp)
    -- The member is charged the price locked at approval (the same amount CoD/Trade asks them to pay)
    local livePrice = VM:GetEffectiveLivePrice(req.itemID, req.itemLink, req.priceAtRequest or req.quotedUnitPrice)
    local unitAH = (tonumber(req.priceAtRequest) and tonumber(req.priceAtRequest) > 0) and tonumber(req.priceAtRequest) or livePrice
    local qty = tonumber(req.count) or 1
    local rule = { mode = req.priceMode or "FREE", percent = req.pricePercent or 50 }
    local totalCharged = (req.quotedTotalPrice ~= nil) and tonumber(req.quotedTotalPrice) or VM:CalculateMemberTotalPrice(unitAH, qty, rule)
    if rule.mode == "FREE" then totalCharged = 0 end
    livePrice = unitAH
    local unitCharged = (qty > 0) and math.floor(totalCharged / qty) or totalCharged

    local now = time()
    local txTimestamp = customTimestamp or now
    -- rawSender = who physically took it out of the bank (the officer), so the bank-log dedupe matches the
    -- officer's log line and never swallows the member's own later withdrawals of the same item
    local mover = VM:NormalizeName((req.preparedBy and req.preparedBy ~= "") and req.preparedBy or officerName)
    if mover == "" then mover = VM:NormalizeName(req.requester) end
    local tx = {
        id = GenerateTxID("OUT"),
        type = "OUT",
        player = VM:NormalizeName(req.requester),
        rawSender = mover,
        attributedTo = VM:NormalizeName(req.requester),
        itemID = req.itemID,
        itemLink = req.itemLink,
        itemName = req.itemName,
        count = qty,
        unitPriceAtTime = livePrice,
        chargedUnitPrice = unitCharged,
        chargedTotalPrice = totalCharged,
        priceMode = req.priceMode,
        pricePercent = req.pricePercent,
        isFFA = (req.priceMode == "FREE"),
        tab = req.tab,
        timestamp = txTimestamp,
        updatedAt = now,
        officer = VM:NormalizeName(officerName),
        source = "REQUEST",
        status = "pending_confirmation",
        fulfillmentId = req.id,
        withdrawnBy = VM:NormalizeName(officerName),
        recipient = VM:NormalizeName(req.requester),
        isManual = false,
        deleted = false
    }

    VM.db.ledger[tx.id] = tx
    VM.Comms:BroadcastTransaction(tx)
    return tx
end

function Ledger:RecordGoldFulfillment(req, officerName, customTimestamp)
    local amount = tonumber(req.goldAmount or req.quotedTotalPrice or req.quotedUnitPrice) or 0
    if amount <= 0 then return nil end
    if req.priceMode == "NEED_PAYOUT" then return self:RecordNeedPayout(req, officerName, customTimestamp) end

    local now = time()
    local txTimestamp = customTimestamp or now
    local requesterNorm = VM:NormalizeName(req.requester)
    local guildCat = self:NormalizeGuildCategory(req.guildCategory) or "RAID"
    local mover = VM:NormalizeName((req.preparedBy and req.preparedBy ~= "") and req.preparedBy or officerName)
    if mover == "" then mover = requesterNorm end
    local tx = {
        id = GenerateTxID("GOLD_OUT"),
        type = "OUT",
        player = "GUILD",
        rawSender = mover,
        attributedTo = "GUILD",
        guildCategory = guildCat,
        itemID = 0,
        itemLink = "GOLD",
        itemName = "Gold Withdrawal",
        count = 1,
        unitPriceAtTime = amount,
        chargedUnitPrice = amount,
        chargedTotalPrice = amount,
        note = req.reason or "",
        timestamp = txTimestamp,
        updatedAt = now,
        officer = VM:NormalizeName(officerName),
        source = "GOLD_REQUEST",
        fulfillmentId = req.id,
        recipient = requesterNorm,
        isFFA = false,
        isManual = false,
        deleted = false
    }

    VM.db.ledger[tx.id] = tx
    VM.Comms:BroadcastTransaction(tx)
    return tx
end

-- Guild Needs payout: gold paid to a member for items the guild needed. Charged to that member, so the
-- member keeps only the unpaid part of the item's value as contribution. rawSender = the officer who
-- withdrew the gold, so the officer's money log line is matched and not booked again.
function Ledger:RecordNeedPayout(req, officerName, customTimestamp)
    local amount = tonumber(req.goldAmount or req.quotedTotalPrice) or 0
    if amount <= 0 then return nil end
    for _, ex in pairs(VM.db.ledger) do
        if ex.source == "NEED_PAYOUT" and ex.fulfillmentId == req.id and not ex.deleted then return ex end
    end
    local now = time()
    local member = VM:NormalizeName(req.requester)
    local mover = VM:NormalizeName((req.preparedBy and req.preparedBy ~= "") and req.preparedBy or officerName)
    if mover == "" then mover = VM:GetPlayerName() end
    local tx = {
        id = GenerateTxID("GOLD_OUT"),
        type = "OUT",
        player = member,
        rawSender = mover,
        attributedTo = member,
        itemID = 0,
        itemLink = "GOLD",
        itemName = "Gold Withdrawal",
        count = 1,
        unitPriceAtTime = amount,
        chargedUnitPrice = amount,
        chargedTotalPrice = amount,
        note = req.reason or "Guild need payout",
        timestamp = customTimestamp or now,
        updatedAt = now,
        officer = VM:NormalizeName(officerName),
        source = "NEED_PAYOUT",
        fulfillmentId = req.id,
        recipient = member,
        isFFA = false,
        isManual = false,
        deleted = false
    }
    VM.db.ledger[tx.id] = tx
    VM.Comms:BroadcastTransaction(tx)
    return tx
end

-- Write off a PREPARED request when the responsible officer has left the guild (100% AH / gold charged to departed officer)
function Ledger:RecordWriteOff(req, officerName)
    if not req then return nil end
    local departedOfficer = VM:NormalizeName(req.preparedBy or req.approvedBy or "")
    if departedOfficer == "" then return nil end

    local now = time()
    local reqName = VM:NormalizeName(req.requester or "Unknown")
    local tx

    if req.isGoldRequest then
        local amount = tonumber(req.goldAmount or req.quotedTotalPrice or req.quotedUnitPrice) or 0
        if amount <= 0 then return nil end
        tx = {
            id = GenerateTxID("GOLD_WO"),
            type = "OUT",
            player = departedOfficer,
            rawSender = departedOfficer,
            attributedTo = departedOfficer,
            itemID = 0,
            itemLink = "GOLD",
            itemName = "Gold Write-Off",
            count = 1,
            unitPriceAtTime = amount,
            chargedUnitPrice = amount,
            chargedTotalPrice = amount,
            note = string.format("Write-off: unfulfilled gold request for %s", reqName),
            timestamp = now,
            updatedAt = now,
            officer = VM:NormalizeName(officerName),
            source = "WRITE_OFF",
            fulfillmentId = req.id,
            recipient = departedOfficer,
            isFFA = false,
            isManual = false,
            deleted = false
        }
    else
        local qty = tonumber(req.count) or 1
        local fullUnit = VM:GetEffectiveLivePrice(req.itemID, req.itemLink, req.priceAtRequest or req.quotedUnitPrice)
        local fullTotal = fullUnit * qty
        tx = {
            id = GenerateTxID("OUT_WO"),
            type = "OUT",
            player = departedOfficer,
            rawSender = departedOfficer,
            attributedTo = departedOfficer,
            itemID = req.itemID,
            itemLink = req.itemLink,
            itemName = req.itemName,
            count = qty,
            unitPriceAtTime = fullUnit,
            chargedUnitPrice = fullUnit,
            chargedTotalPrice = fullTotal,
            priceMode = "WRITE_OFF",
            isFFA = false,
            tab = req.tab,
            note = string.format("Write-off: unfulfilled request for %s", reqName),
            timestamp = now,
            updatedAt = now,
            officer = VM:NormalizeName(officerName),
            source = "WRITE_OFF",
            fulfillmentId = req.id,
            recipient = departedOfficer,
            isManual = false,
            deleted = false
        }
    end

    VM.db.ledger[tx.id] = tx
    VM.Comms:BroadcastTransaction(tx)
    return tx
end

-- General officer guild expense / write-off under GUILD (categorized as RAID, MEMBER, or TABS)
function Ledger:RecordGuildExpense(copperAmount, guildCategory, note, actorName)
    if not VM:IsOfficer() then return nil end
    local amount = math.floor(tonumber(copperAmount) or 0)
    if amount <= 0 then return nil end

    local now = time()
    local cat = self:NormalizeGuildCategory(guildCategory) or "MEMBER"
    local actor = (actorName and actorName ~= "") and VM:NormalizeName(actorName) or VM:GetPlayerName()
    local tx = {
        id = GenerateTxID("GOLD_EXP"),
        type = "OUT",
        player = "GUILD",
        rawSender = actor,
        attributedTo = "GUILD",
        guildCategory = cat,
        itemID = 0,
        itemLink = "GOLD",
        itemName = "Guild Expense",
        count = 1,
        unitPriceAtTime = amount,
        chargedUnitPrice = amount,
        chargedTotalPrice = amount,
        note = strtrim(tostring(note or "")),
        timestamp = now,
        updatedAt = now,
        officer = VM:GetPlayerName(),
        source = "GUILD_EXPENSE",
        isFFA = false,
        isManual = true,
        deleted = false
    }

    VM.db.ledger[tx.id] = tx
    VM.Comms:BroadcastTransaction(tx)
    if VM.UI then VM.UI:RefreshAll() end
    return tx
end

-- Automatic Guild Bank Tab purchase booking under GUILD (Tabs) with 48h duplicate protection
function Ledger:RecordTabPurchase(copperAmount, buyerName, customTimestamp, tabNumber)
    local amount = math.floor(tonumber(copperAmount) or 0)
    if amount <= 0 then return nil end

    local now = time()
    local txTimestamp = customTimestamp or now
    for _, exTx in pairs(VM.db.ledger or {}) do
        if not exTx.deleted and exTx.source == "TAB_PURCHASE" then
            local exCopper = (exTx.unitPriceAtTime or 0) * (exTx.count or 1)
            if exCopper == amount and math.abs((exTx.timestamp or 0) - txTimestamp) <= 172800 then
                return exTx
            end
        end
    end

    local actor = (buyerName and buyerName ~= "") and VM:NormalizeName(buyerName) or "GUILD"
    local noteStr = tabNumber and ("Guild Bank Tab " .. tostring(tabNumber)) or "New Guild Bank Tab"
    local tx = {
        id = GenerateTxID("GOLD_TAB"),
        type = "OUT",
        player = "GUILD",
        rawSender = actor,
        attributedTo = "GUILD",
        guildCategory = "TABS",
        itemID = 0,
        itemLink = "GOLD",
        itemName = "Guild Bank Tab Purchase",
        count = 1,
        unitPriceAtTime = amount,
        chargedUnitPrice = amount,
        chargedTotalPrice = amount,
        note = noteStr,
        timestamp = txTimestamp,
        updatedAt = now,
        officer = VM:GetPlayerName(),
        source = "TAB_PURCHASE",
        isFFA = false,
        isManual = false,
        deleted = false
    }

    VM.db.ledger[tx.id] = tx
    VM.Comms:BroadcastTransaction(tx)
    return tx
end

-- A Guild Bank tab purchase can also show up as a plain gold withdrawal (money log line of the buyer,
-- or an older client's copy). Such a withdrawal of exactly the tab cost within 2h of a TAB_PURCHASE,
-- booked on GUILD or on the buyer, is the same event: it is deleted (synced tombstone, so the bank log
-- line counts as consumed and is not imported again).
local TAB_DUP_SKIP_SOURCES = {
    TAB_PURCHASE = true, GOLD_REQUEST = true, GUILD_EXPENSE = true, MANUAL = true, MANUAL_GOLD = true,
    MANUAL_ASSIGN = true, MANUAL_ASSIGN_PAYMENT = true, PAYMENT = true, DEBT_WRITEOFF = true,
    WRITE_OFF = true, TRANSFER = true, NEED_PAYOUT = true,
}
function Ledger:MergeTabPurchaseDuplicates()
    if not VM:IsOfficer() or not VM.db or not VM.db.ledger then return 0 end
    local function Amount(tx) return (tonumber(tx.unitPriceAtTime) or 0) * (tonumber(tx.count) or 1) end
    local function IsGoldOut(tx)
        return not tx.deleted and not tx.voided and not tx.isDerived and VM:NormalizeAction(tx.type) == "OUT"
            and (tonumber(tx.itemID) == 0 or tx.itemLink == "GOLD")
    end

    -- Tab purchases, the most complete entry (category + note) first
    local tabs = {}
    for _, tx in pairs(VM.db.ledger) do
        if tx.source == "TAB_PURCHASE" and IsGoldOut(tx) then tabs[#tabs + 1] = tx end
    end
    if #tabs == 0 then return 0 end
    table.sort(tabs, function(a, b)
        local sa = (a.guildCategory and 2 or 0) + ((a.note and a.note ~= "") and 1 or 0)
        local sb = (b.guildCategory and 2 or 0) + ((b.note and b.note ~= "") and 1 or 0)
        if sa ~= sb then return sa > sb end
        if (a.timestamp or 0) ~= (b.timestamp or 0) then return (a.timestamp or 0) < (b.timestamp or 0) end
        return tostring(a.id) < tostring(b.id)
    end)

    local now, removed = time(), 0
    local function Remove(tx, keep)
        tx.deleted, tx.updatedAt = true, now
        VM.Comms:BroadcastTransaction(tx)
        removed = removed + 1
        VM:LogDebug(string.format("Tab purchase duplicate removed: %s (%s) = %s", tostring(tx.id), tostring(tx.source), tostring(keep.id)))
    end

    -- 1) The same purchase recorded twice as TAB_PURCHASE (e.g. by two clients or two log lines)
    local kept = {}
    for _, tab in ipairs(tabs) do
        local dup
        for _, k in ipairs(kept) do
            if Amount(k) == Amount(tab) and math.abs((k.timestamp or 0) - (tab.timestamp or 0)) <= 7200 then
                dup = k
                break
            end
        end
        if dup then Remove(tab, dup) else kept[#kept + 1] = tab end
    end

    -- 2) The same purchase as a plain gold withdrawal on GUILD or on the buyer
    for _, tab in ipairs(kept) do
        local amount = Amount(tab)
        local buyer = VM:CanonicalActor(tab.rawSender or "")
        for _, tx in pairs(VM.db.ledger) do
            if tx ~= tab and IsGoldOut(tx) and Amount(tx) == amount
                and math.abs((tx.timestamp or 0) - (tab.timestamp or 0)) <= 7200 then
                local p = VM:NormalizeName(tx.player)
                local actor = VM:CanonicalActor(tx.rawSender or tx.player)
                if TAB_DUP_SKIP_SOURCES[tx.source or ""] then
                    VM:LogDebug(string.format("Tab purchase: kept %s (source %s)", tostring(tx.id), tostring(tx.source)))
                elseif p == "GUILD" or (buyer ~= "" and actor == buyer) then
                    Remove(tx, tab)
                    break
                end
            end
        end
    end
    if removed > 0 and VM.UI then VM.UI:RefreshAll() end
    return removed
end

-- Member payment received by an officer (Mail CoD / Trade / manual) credited to the payer at delivery.
-- tx.officer is the holder of the gold; their later Guild Bank deposit is booked as TRANSFER.
function Ledger:RecordPayment(payerName, copperAmount, holderName, method, note, fulfillmentId)
    local amount = math.floor(tonumber(copperAmount) or 0)
    if amount <= 0 then return nil end
    local payer = VM:NormalizeName(payerName)
    if payer == "" then return nil end
    local now = time()
    local methodLabel = (method == "MAIL" and "CoD payment") or (method == "TRADE" and "Trade payment") or "Payment"
    local tx = {
        id = GenerateTxID("PAY"),
        type = "IN",
        player = payer,
        rawSender = payer,
        attributedTo = payer,
        itemID = 0,
        itemLink = "GOLD",
        itemName = "Gold Deposit",
        count = 1,
        unitPriceAtTime = amount,
        chargedUnitPrice = 0,
        note = note or (fulfillmentId and "" or methodLabel),
        timestamp = now,
        updatedAt = now,
        officer = VM:NormalizeName(holderName or VM:GetPlayerName()),
        source = "PAYMENT",
        fulfillmentId = fulfillmentId,
        isFFA = false,
        isManual = false,
        deleted = false
    }
    VM.db.ledger[tx.id] = tx
    VM.Comms:BroadcastTransaction(tx)
    if VM.UI then VM.UI:RefreshAll() end
    return tx
end

-- Payments + debt write-offs recorded against a request (used to compute what a member still owes)
-- Per-request index of the Ledger in one pass: payments + write-offs (settled), and the request
-- charge (active / cancelled). Rebuilt at most once per frame and whenever the Ledger changes
-- (Ledger:InvalidateRequestIndex, called on every broadcast and received transaction). Used for
-- debt, refunds and the Requests tab, which otherwise scanned the whole Ledger per request.
local reqIndex, reqIndexAt, reqIndexLedger = nil, nil, nil

function Ledger:InvalidateRequestIndex()
    reqIndex = nil
end

function Ledger:GetRequestIndex()
    local now = (GetTime and GetTime()) or 0
    local ledger = VM.db and VM.db.ledger
    if reqIndex and reqIndexAt == now and reqIndexLedger == ledger then return reqIndex end
    local settled, active, cancelled = {}, {}, {}
    for _, tx in pairs(ledger or {}) do
        local rid = tx and tx.fulfillmentId
        if rid then
            if not tx.deleted and tx.type == "IN" and (tx.source == "PAYMENT" or tx.source == "DEBT_WRITEOFF") then
                settled[rid] = (settled[rid] or 0) + (tx.unitPriceAtTime or 0) * (tx.count or 1)
            elseif tx.source == "REQUEST" and tx.type == "OUT" then
                if not tx.deleted and not tx.voided then
                    active[rid] = tx
                    cancelled[rid] = nil
                elseif not active[rid] then
                    cancelled[rid] = true
                end
            end
        end
    end
    reqIndex = { settled = settled, active = active, cancelled = cancelled }
    reqIndexAt, reqIndexLedger = now, ledger
    return reqIndex
end

function Ledger:GetSettledForRequest(reqID)
    if not reqID or not VM.db or not VM.db.ledger then return 0 end
    return self:GetRequestIndex().settled[reqID] or 0
end

-- Unpaid trade written off: the member is credited (debt cleared, visible as [UNPAID]) and the loss
-- is booked on GUILD under the Member category, keeping the ledger zero-sum.
function Ledger:RecordDebtWriteOff(req, copperAmount, officerName)
    local amount = math.floor(tonumber(copperAmount) or 0)
    if not req or amount <= 0 then return nil end
    local now = time()
    local member = VM:NormalizeName(req.requester)
    local officer = VM:NormalizeName(officerName or VM:GetPlayerName())
    local memberTx = {
        id = GenerateTxID("GOLD_DEBT"),
        type = "IN",
        player = member,
        rawSender = member,
        attributedTo = member,
        itemID = 0,
        itemLink = "GOLD",
        itemName = "Gold Deposit",
        count = 1,
        unitPriceAtTime = amount,
        chargedUnitPrice = 0,
        note = "",
        timestamp = now,
        updatedAt = now,
        officer = officer,
        source = "DEBT_WRITEOFF",
        fulfillmentId = req.id,
        isFFA = false,
        isManual = false,
        deleted = false
    }
    local guildTx = {
        id = GenerateTxID("GOLD_DEBT_OUT"),
        type = "OUT",
        player = "GUILD",
        rawSender = member,
        attributedTo = "GUILD",
        guildCategory = "MEMBER",
        itemID = 0,
        itemLink = "GOLD",
        itemName = "Gold Withdrawal",
        count = 1,
        unitPriceAtTime = amount,
        chargedUnitPrice = amount,
        chargedTotalPrice = amount,
        note = "",
        timestamp = now,
        updatedAt = now,
        officer = officer,
        source = "DEBT_WRITEOFF",
        fulfillmentId = req.id,
        isFFA = false,
        isManual = false,
        deleted = false
    }
    VM.db.ledger[memberTx.id] = memberTx
    VM.db.ledger[guildTx.id] = guildTx
    VM.Comms:BroadcastTransaction(memberTx)
    VM.Comms:BroadcastTransaction(guildTx)
    return memberTx, guildTx
end

-- Unpaid amounts per main: written-off debt (from the ledger) plus outstanding debt on delivered requests
function Ledger:GetUnpaidByMain()
    local result = {}
    local function Add(name, amt)
        local n = VM:NormalizeName(name)
        if n == "" or amt <= 0 then return end
        local main = VM:GetMainFor(n)
        result[main] = result[main] or { writtenOff = 0, outstanding = 0 }
        return result[main]
    end
    for _, tx in pairs(VM.db.ledger or {}) do
        if tx and not tx.deleted and tx.source == "DEBT_WRITEOFF" and tx.type == "IN" then
            local amt = (tx.unitPriceAtTime or 0) * (tx.count or 1)
            local e = Add(tx.player, amt)
            if e then e.writtenOff = e.writtenOff + amt end
        end
    end
    if VM.Fulfillment and VM.Fulfillment.GetOwedAmount then
        for _, req in pairs(VM.db.requests or {}) do
            local owed = VM.Fulfillment:GetOwedAmount(req)
            if owed > 0 then
                local e = Add(req.requester, owed)
                if e then e.outstanding = e.outstanding + owed end
            end
        end
    end
    return result
end

-- Gold of member payments an officer still holds (payments received minus transfers deposited)
function Ledger:GetHeldCash(officerName)
    if not VM.db or not VM.db.ledger then return 0 end
    local held = 0
    for _, tx in pairs(VM.db.ledger) do
        if tx and not tx.deleted and not tx.voided then
            if tx.source == "PAYMENT" and tx.officer and VM:IsSameCharacter(tx.officer, officerName) then
                held = held + (tx.unitPriceAtTime or 0) * (tx.count or 1)
            elseif tx.source == "TRANSFER" and VM:IsSameCharacter(tx.rawSender or tx.player, officerName) then
                local full = (tx.unitPriceAtTime or 0) * (tx.count or 1)
                held = held - (tonumber(tx.chargedTotalPrice) or full)
            elseif tx.source == "REFUND" and tx.officer and VM:IsSameCharacter(tx.officer, officerName) then
                -- Gold given back to a member leaves the officer's hands too
                held = held - (tx.unitPriceAtTime or 0) * (tx.count or 1)
            end
        end
    end
    return math.max(0, held)
end

-- Where member payments are now: each officer holds what was paid to them until they deposit it.
-- Deposits (TRANSFER) settle the holder's oldest payments first.
-- Returns holders[canonicalName] = { name, held, oldestAt } and byRequest[reqID] = { paid, held, holder }
function Ledger:GetPaymentCustody()
    local holders, byRequest = {}, {}
    if not VM.db or not VM.db.ledger then return holders, byRequest end
    local payments, transferred, refunds = {}, {}, {}
    for _, tx in pairs(VM.db.ledger) do
        if tx and not tx.deleted and not tx.voided then
            if tx.source == "PAYMENT" and tx.officer and tx.officer ~= "" then
                payments[#payments + 1] = tx
            elseif tx.source == "TRANSFER" then
                local who = VM:CanonicalActor(tx.rawSender or tx.player)
                local full = (tx.unitPriceAtTime or 0) * (tx.count or 1)
                transferred[who] = (transferred[who] or 0) + (tonumber(tx.chargedTotalPrice) or full)
            elseif tx.source == "REFUND" and tx.officer and tx.officer ~= "" then
                -- A refund is paid out of what the refunding officer holds
                local who = VM:CanonicalActor(tx.officer)
                local amount = (tx.unitPriceAtTime or 0) * (tx.count or 1)
                transferred[who] = (transferred[who] or 0) + amount
                if tx.fulfillmentId then
                    refunds[tx.fulfillmentId] = (refunds[tx.fulfillmentId] or 0) + amount
                end
            end
        end
    end
    table.sort(payments, function(a, b)
        if (a.timestamp or 0) ~= (b.timestamp or 0) then return (a.timestamp or 0) < (b.timestamp or 0) end
        return tostring(a.id) < tostring(b.id)
    end)
    for _, tx in ipairs(payments) do
        local who = VM:CanonicalActor(tx.officer)
        local amount = (tx.unitPriceAtTime or 0) * (tx.count or 1)
        local covered = math.min(amount, transferred[who] or 0)
        transferred[who] = (transferred[who] or 0) - covered
        local open = amount - covered
        if open > 0 then
            local h = holders[who]
            if not h then h = { name = who, held = 0, oldestAt = tx.timestamp or 0 }; holders[who] = h end
            h.held = h.held + open
        end
        if tx.fulfillmentId then
            local r = byRequest[tx.fulfillmentId]
            if not r then r = { paid = 0, held = 0, holder = who }; byRequest[tx.fulfillmentId] = r end
            r.paid = r.paid + amount
            r.held = r.held + open
            if open > 0 then r.holder = who end
        end
    end
    for reqID, amount in pairs(refunds) do
        local r = byRequest[reqID]
        if not r then r = { paid = 0, held = 0 }; byRequest[reqID] = r end
        r.refunded = amount
        -- Refunded money is no longer waiting to be deposited
        r.held = math.max(0, r.held - amount)
    end
    return holders, byRequest
end

-- An officer who holds member payments deposited gold, but it was booked as an ordinary gold deposit
-- (e.g. scanned by an older version or before the payment had synced). Convert such deposits made
-- after the oldest held payment into transfers, so the money is not counted twice (member payment
-- plus officer donation) and no longer shows as held.
function Ledger:ReconcileHeldDeposits()
    if not VM:IsOfficer() or not VM.db or not VM.db.ledger then return 0 end
    local holders = self:GetPaymentCustody()
    local changed = 0
    for who, h in pairs(holders) do
        local held = tonumber(h.held) or 0
        if held > 0 then
            local cands = {}
            for _, tx in pairs(VM.db.ledger) do
                if tx.source == "BANK_MONEY_LOG" and VM:NormalizeAction(tx.type) == "IN" and not tx.deleted and not tx.voided
                    and (tonumber(tx.timestamp) or 0) >= (tonumber(h.oldestAt) or 0) - 60
                    and VM:CanonicalActor(tx.rawSender or tx.player) == who then
                    table.insert(cands, tx)
                end
            end
            table.sort(cands, function(a, b) return (a.timestamp or 0) < (b.timestamp or 0) end)
            for _, tx in ipairs(cands) do
                if held <= 0 then break end
                local deposit = (tonumber(tx.unitPriceAtTime) or 0) * (tonumber(tx.count) or 1)
                local part = math.min(deposit, held)
                if part > 0 then
                    tx.source = "TRANSFER"
                    tx.chargedUnitPrice = 0
                    tx.chargedTotalPrice = part
                    tx.note = string.format("Transfer of member payments (%s)", VM:FormatMoneyPlain(part))
                    tx.updatedAt = math.max(time(), (tx.updatedAt or 0) + 1)
                    VM.Comms:BroadcastTransaction(tx)
                    held = held - part
                    changed = changed + 1
                end
            end
        end
    end
    if changed > 0 then
        VM:LogDebug(string.format("ReconcileHeldDeposits: %d deposit(s) booked as transfer", changed))
        if self.InvalidateRequestIndex then self:InvalidateRequestIndex() end
    end
    return changed
end

-- Refund: the member gave the item back and got their gold back. Booked as gold OUT on the member
-- (cancels their payment); the refunding officer paid it out of the payments they hold.
function Ledger:RecordRefund(req, amount, officerName)
    amount = math.floor(tonumber(amount) or 0)
    if not req or amount <= 0 then return nil end
    local now = time()
    local member = VM:NormalizeName(req.requester)
    local tx = {
        id = GenerateTxID("REFUND"),
        type = "OUT",
        player = member,
        rawSender = member,
        attributedTo = member,
        itemID = 0,
        itemLink = "GOLD",
        itemName = "Gold Withdrawal",
        count = 1,
        unitPriceAtTime = amount,
        chargedUnitPrice = amount,
        chargedTotalPrice = amount,
        note = string.format("Refund for %dx %s", tonumber(req.count) or 1, req.itemName or "item"),
        timestamp = now,
        updatedAt = now,
        officer = VM:NormalizeName(officerName or VM:GetPlayerName()),
        source = "REFUND",
        fulfillmentId = req.id,
        isFFA = false,
        isManual = false,
        deleted = false
    }
    VM.db.ledger[tx.id] = tx
    VM.Comms:BroadcastTransaction(tx)
    return tx
end

-- Request charges by request id: active[reqID] = tx, cancelled[reqID] = true
function Ledger:GetChargeIndex()
    return self:GetRequestIndex()
end

-- The request's charge (REQUEST OUT) was cancelled: paired with the returned item or deleted
function Ledger:IsSaleCancelled(reqID)
    if not reqID or not VM.db or not VM.db.ledger then return false end
    return self:GetRequestIndex().cancelled[reqID] == true
end

function Ledger:FindRequestCharge(reqID)
    if not reqID then return nil end
    return self:GetRequestIndex().active[reqID]
end

-- The requester's deposit of the same item and count after the delivery (not yet paired)
function Ledger:FindReturnDeposit(req)
    if not req then return nil end
    local main = VM:GetMainFor(VM:NormalizeName(req.requester))
    local itemKey = VM:NormalizeItemKey(req.itemID, req.itemLink, req.itemName)
    local count = tonumber(req.count) or 1
    local since = (tonumber(req.completedAt) or 0) - 3600
    local best
    for _, tx in pairs(VM.db.ledger or {}) do
        if tx.type == "IN" and tx.source == "BANK_LOG" and not tx.deleted and not tx.voided and not tx.dupOf
            and (tonumber(tx.count) or 1) == count and (tx.timestamp or 0) >= since
            and VM:GetMainFor(VM:NormalizeName(tx.player)) == main
            and VM:NormalizeItemKey(tx.itemID, tx.itemLink, tx.itemName) == itemKey then
            if not best or (tx.timestamp or 0) < (best.timestamp or 0) then best = tx end
        end
    end
    return best
end

-- Officer deposit of collected member payments: full log amount kept for deduplication,
-- chargedTotalPrice = transferred part (valued 0). Any remainder counts as the officer's donation.
function Ledger:RecordTransferDeposit(officerName, depositCopper, transferCopper, customTimestamp)
    local deposit = math.floor(tonumber(depositCopper) or 0)
    local transfer = math.min(deposit, math.floor(tonumber(transferCopper) or 0))
    if deposit <= 0 or transfer <= 0 then return nil end
    local now = time()
    local actor = VM:NormalizeName(officerName)
    local tx = {
        id = VM:NewLogTxId("GOLD_TRF"),
        type = "IN",
        player = actor,
        rawSender = actor,
        attributedTo = actor,
        itemID = 0,
        itemLink = "GOLD",
        itemName = "Gold Deposit",
        count = 1,
        unitPriceAtTime = deposit,
        chargedUnitPrice = 0,
        chargedTotalPrice = transfer,
        note = string.format("Transfer of member payments (%s)", VM:FormatMoneyPlain(transfer)),
        timestamp = customTimestamp or now,
        updatedAt = now,
        officer = VM:GetPlayerName(),
        source = "TRANSFER",
        isFFA = false,
        isManual = false,
        deleted = false
    }
    VM.db.ledger[tx.id] = tx
    VM.Comms:BroadcastTransaction(tx)
    return tx
end

function Ledger:RecordDeposit(playerName, itemID, itemLink, count, source, customTimestamp, tab, isFFA)
    local ahPrice = VM:GetItemAHPrice(itemID, itemLink) or 0
    local cleanLink = itemLink or "item:0"
    local itemName = "Item " .. tostring(itemID or 0)
    if cleanLink:find("%[") then
        local m = cleanLink:match("%[(.-)%]")
        if m then itemName = m end
    elseif cleanLink ~= "" and cleanLink ~= "Unknown" then
        itemName = cleanLink:gsub("^%[", ""):gsub("%]$", "")
    end

    local now = time()
    local txTimestamp = customTimestamp or now
    local isMan = (source == "MANUAL")
    local normPlayer = (playerName == "UNATTRIBUTED") and "UNATTRIBUTED" or VM:NormalizeName(playerName)
    local tx = {
        id = VM:NewLogTxId("IN"),
        type = "IN",
        player = normPlayer,
        rawSender = normPlayer,
        attributedTo = normPlayer,
        itemID = itemID or 0,
        itemLink = cleanLink,
        itemName = itemName,
        count = count or 1,
        unitPriceAtTime = ahPrice,
        chargedUnitPrice = 0,
        tab = tab,
        isFFA = isFFA,
        timestamp = txTimestamp,
        updatedAt = now,
        officer = VM:GetPlayerName(),
        source = source or "BANK_LOG",
        isManual = isMan,
        deleted = false
    }

    VM.db.ledger[tx.id] = tx
    VM.Comms:BroadcastTransaction(tx)
    return tx
end

function Ledger:RecordGoldDeposit(playerName, copperAmount, source, rawSender, attributedTo, customTimestamp, note, guildCategory)
    local now = time()
    local txTimestamp = customTimestamp or now
    local isMan = (source == "MANUAL_GOLD" or source == "MANUAL")
    local finalPlayer = attributedTo or playerName
    local normFinal = (finalPlayer == "UNATTRIBUTED") and "UNATTRIBUTED" or VM:NormalizeName(finalPlayer)
    local normRaw = (rawSender and rawSender ~= "") and VM:NormalizeName(rawSender) or VM:NormalizeName(playerName)
    local normCat = (normFinal == "GUILD") and self:NormalizeGuildCategory(guildCategory) or nil
    local tx = {
        id = VM:NewLogTxId("GOLD_IN"),
        type = "IN",
        player = normFinal,
        rawSender = normRaw,
        attributedTo = normFinal,
        guildCategory = normCat,
        itemID = 0,
        itemLink = "GOLD",
        itemName = "Gold Deposit",
        count = 1,
        unitPriceAtTime = copperAmount or 0,
        chargedUnitPrice = 0,
        note = note or "",
        timestamp = txTimestamp,
        updatedAt = now,
        officer = VM:GetPlayerName(),
        source = source or "BANK_MONEY_LOG",
        isFFA = false,
        isManual = isMan,
        deleted = false
    }

    VM.db.ledger[tx.id] = tx
    VM.Comms:BroadcastTransaction(tx)
    return tx
end

function Ledger:RecordGoldWithdrawal(playerName, copperAmount, source, customTimestamp, rawSender, attributedTo, note, guildCategory)
    local now = time()
    local txTimestamp = customTimestamp or now
    local finalPlayer = attributedTo or playerName
    local normFinal = (finalPlayer == "UNATTRIBUTED") and "UNATTRIBUTED" or VM:NormalizeName(finalPlayer)
    local normRaw = (rawSender and rawSender ~= "") and VM:NormalizeName(rawSender) or VM:NormalizeName(playerName)
    local normCat = (normFinal == "GUILD") and self:NormalizeGuildCategory(guildCategory) or nil
    local tx = {
        id = VM:NewLogTxId("GOLD_OUT"),
        type = "OUT",
        player = normFinal,
        rawSender = normRaw,
        attributedTo = normFinal,
        guildCategory = normCat,
        itemID = 0,
        itemLink = "GOLD",
        itemName = "Gold Withdrawal",
        count = 1,
        unitPriceAtTime = copperAmount or 0,
        chargedUnitPrice = 0,
        note = note or "",
        timestamp = txTimestamp,
        updatedAt = now,
        officer = VM:GetPlayerName(),
        source = source or "BANK_MONEY_LOG",
        isFFA = false,
        isManual = false,
        deleted = false
    }

    VM.db.ledger[tx.id] = tx
    VM.Comms:BroadcastTransaction(tx)
    return tx
end

function Ledger:ReassignTransaction(txID, newPlayerName, guildCategory)
    if not VM:IsOfficer() then return end
    local tx = VM.db.ledger[txID]
    if not tx or tx.deleted or tx.type == "SUMMARY" or tx.isDerived then return end
    local norm = VM:NormalizeName(newPlayerName)
    if norm == "" then return end

    if not tx.rawSender or tx.rawSender == "" then
        tx.rawSender = tx.player
    end
    tx.attributedTo = norm
    tx.player = norm
    if norm == "GUILD" then
        tx.guildCategory = self:NormalizeGuildCategory(guildCategory) or tx.guildCategory or "MEMBER"
    else
        tx.guildCategory = nil
    end
    tx.updatedAt = time()

    VM.Comms:BroadcastTransaction(tx)
    if VM.UI then VM.UI:RefreshAll() end
end

function Ledger:ReassignGoldDeposit(txID, newPlayerName, guildCategory)
    return self:ReassignTransaction(txID, newPlayerName, guildCategory)
end

function Ledger:AssignUnattributed(txID, memberName, guildCategory)
    if not VM:IsOfficer() then return end
    local tx = VM.db.ledger[txID]
    if not tx or tx.isDerived then return end
    local norm = VM:NormalizeName(memberName)
    if norm == "" then return end
    if not tx.rawSender or tx.rawSender == "" then
        tx.rawSender = tx.player
    end
    tx.player = norm
    tx.attributedTo = norm
    if norm == "GUILD" then
        tx.guildCategory = self:NormalizeGuildCategory(guildCategory) or tx.guildCategory or "MEMBER"
    else
        tx.guildCategory = nil
    end
    tx.updatedAt = time()
    VM.Comms:BroadcastTransaction(tx)
    if VM.UI then VM.UI:RefreshAll() end
end

-- Tombstone without the UI officer check (used by internal reconciliation that already checked rights)
function Ledger:TombstoneTransaction(tx, note)
    if not tx or tx.deleted or tx.isDerived or tx.type == "SUMMARY" then return end
    local now = time()
    if tx.pairId then self:ClearPair(tx, now) end
    tx.deleted = true
    tx.updatedAt = now
    if note and note ~= "" then tx.note = note end
    VM.Comms:BroadcastTransaction(tx)
end

function Ledger:CanDeleteTransaction(tx)
    return tx ~= nil and not tx.deleted and not tx.isDerived and tx.type ~= "SUMMARY"
end

-- Officers may void any non-derived entry. The tombstone (deleted = true) is synced guild-wide and
-- also blocks re-import of bank-log entries (BankScanner counts tombstones as consumed log lines).
function Ledger:DeleteTransaction(txID)
    if not VM:IsOfficer() then return end
    local tx = VM.db.ledger[txID]
    if not self:CanDeleteTransaction(tx) then return end
    local now = time()
    if tx.pairId then
        self:ClearPair(tx, now)
    end
    tx.deleted = true
    tx.updatedAt = now
    VM.Comms:BroadcastTransaction(tx)
    if VM.UI then VM.UI:RefreshAll() end
end

-- Entries an officer deleted (synced tombstones, not this client's local duplicate hiding) within the
-- last `hours`, newest deletion first
function Ledger:GetRecentlyDeleted(hours)
    local cutoff = time() - (tonumber(hours) or 24) * 3600
    local list = {}
    for _, tx in pairs(VM.db and VM.db.ledger or {}) do
        if tx.deleted and not tx.dupOf and not tx.isDerived and tx.type ~= "SUMMARY" and (tx.updatedAt or 0) >= cutoff then
            list[#list + 1] = tx
        end
    end
    table.sort(list, function(a, b)
        if (a.updatedAt or 0) ~= (b.updatedAt or 0) then return (a.updatedAt or 0) > (b.updatedAt or 0) end
        return tostring(a.id) < tostring(b.id)
    end)
    return list
end

-- Undo an officer's delete. The entry is sent with a newer update time, so it replaces the deletion
-- on every client.
function Ledger:RestoreTransaction(txID)
    if not VM:IsOfficer() then return false end
    local tx = VM.db.ledger[txID]
    if not tx or not tx.deleted or tx.dupOf then return false end
    tx.deleted = false
    tx.updatedAt = time()
    VM.Comms:BroadcastTransaction(tx)
    if self.InvalidateRequestIndex then self:InvalidateRequestIndex() end
    if VM.UI then VM.UI:RefreshAll() end
    return true
end

--------------------------------------------------------------------------------
-- Pair / Void Return: an item OUT and its matching return IN (same main, item and count)
-- are both voided, so they net to 0g regardless of AH price drift or discounted pricing.
--------------------------------------------------------------------------------
local function IsPairableTx(tx)
    if not tx or tx.deleted or tx.isDerived or tx.type == "SUMMARY" then return false end
    if tx.itemID == 0 or tx.itemLink == "GOLD" or tx.itemLink == "SUMMARY" then return false end
    if tx.source == "WRITE_OFF" then return false end
    return tx.type == "IN" or tx.type == "OUT"
end

local function MainOf(tx)
    local p = VM:NormalizeName(tx.player)
    if p == "GUILD" or p == "UNATTRIBUTED" then return p end
    return VM:GetMainFor(p)
end

function Ledger:FindPairCandidate(tx)
    if not IsPairableTx(tx) or tx.voided then return nil end
    local main = MainOf(tx)
    if main == "GUILD" or main == "UNATTRIBUTED" then return nil end
    local itemKey = VM:NormalizeItemKey(tx.itemID, tx.itemLink, tx.itemName)
    local count = tonumber(tx.count) or 1
    local ts = tx.timestamp or 0
    local wantType = (tx.type == "IN") and "OUT" or "IN"
    local best, bestGap = nil, nil
    for _, other in pairs(VM.db.ledger) do
        if other ~= tx and other.type == wantType and IsPairableTx(other) and not other.voided
            and (tonumber(other.count) or 1) == count
            and VM:NormalizeItemKey(other.itemID, other.itemLink, other.itemName) == itemKey
            and MainOf(other) == main then
            local ots = other.timestamp or 0
            -- The OUT must come before (or within an hour of) the return IN
            local outTs, inTs = (wantType == "OUT") and ots or ts, (wantType == "OUT") and ts or ots
            local gap = inTs - outTs
            if gap >= -3600 then
                local absGap = math.abs(gap)
                if not bestGap or absGap < bestGap then
                    best, bestGap = other, absGap
                end
            end
        end
    end
    return best
end

-- Automatic return pairing (no time limit): a bank deposit of the same item and count by the same
-- main voids the most recent unpaired direct/FFA withdrawal before it. Request withdrawals (paid or
-- quoted) and GUILD/UNATTRIBUTED entries are never paired automatically; manually unpaired entries
-- (noAutoPair) are left alone.
local AUTO_PAIR_OUT_SOURCES = { BANK_LOG = true, FFA_SCAN = true }

local function IsAutoPairable(tx)
    if not IsPairableTx(tx) or tx.voided or tx.noAutoPair or tx.dupOf then return false end
    if tx.type == "OUT" then return AUTO_PAIR_OUT_SOURCES[tx.source or ""] == true end
    return tx.source == "BANK_LOG"
end

function Ledger:AutoPairReturns()
    if not VM:IsOfficer() or not VM.db or not VM.db.ledger then return 0 end
    local groups = {}
    for _, tx in pairs(VM.db.ledger) do
        if IsAutoPairable(tx) then
            local main = MainOf(tx)
            if main ~= "GUILD" and main ~= "UNATTRIBUTED" then
                local key = main .. "|" .. tostring(VM:NormalizeItemKey(tx.itemID, tx.itemLink, tx.itemName)) .. "|" .. tostring(tonumber(tx.count) or 1)
                local g = groups[key]
                if not g then g = {}; groups[key] = g end
                g[#g + 1] = tx
            end
        end
    end

    local now, paired = time(), 0
    for _, list in pairs(groups) do
        if #list > 1 then
            table.sort(list, function(a, b)
                local ta, tb = a.timestamp or 0, b.timestamp or 0
                if ta ~= tb then return ta < tb end
                if a.type ~= b.type then return a.type == "OUT" end
                return tostring(a.id) < tostring(b.id)
            end)
            local openOuts = {}
            for _, tx in ipairs(list) do
                if tx.type == "OUT" then
                    openOuts[#openOuts + 1] = tx
                else
                    -- Most recent open withdrawal (bank log timestamps can be up to an hour off)
                    local pick
                    for i = #openOuts, 1, -1 do
                        if (openOuts[i].timestamp or 0) <= (tx.timestamp or 0) + 3600 then
                            pick = i
                            break
                        end
                    end
                    if pick then
                        local outTx = table.remove(openOuts, pick)
                        outTx.voided, outTx.pairId, outTx.updatedAt = true, tx.id, now
                        tx.voided, tx.pairId, tx.updatedAt = true, outTx.id, now
                        VM.Comms:BroadcastTransaction(outTx)
                        VM.Comms:BroadcastTransaction(tx)
                        paired = paired + 1
                        VM:LogDebug("Auto-paired return: " .. tostring(tx.itemName) .. " x" .. tostring(tx.count))
                    end
                end
            end
        end
    end
    if paired > 0 and VM.UI then VM.UI:RefreshAll() end
    return paired
end

function Ledger:PairTransactions(txIdA, txIdB)
    if not VM:IsOfficer() then return false end
    local a, b = VM.db.ledger[txIdA], VM.db.ledger[txIdB]
    if not IsPairableTx(a) or not IsPairableTx(b) or a.voided or b.voided or a.type == b.type then return false end
    local now = time()
    a.voided, a.pairId, a.updatedAt, a.noAutoPair = true, b.id, now, nil
    b.voided, b.pairId, b.updatedAt, b.noAutoPair = true, a.id, now, nil
    VM.Comms:BroadcastTransaction(a)
    VM.Comms:BroadcastTransaction(b)
    if VM.UI then VM.UI:RefreshAll() end
    return true
end

function Ledger:ClearPair(tx, now)
    local partner = tx.pairId and VM.db.ledger[tx.pairId]
    if partner and partner.pairId == tx.id then
        partner.voided, partner.pairId, partner.updatedAt = nil, nil, now
        -- A manual unpair is final: automatic pairing must not pair these entries again
        partner.noAutoPair = true
        VM.Comms:BroadcastTransaction(partner)
    end
    tx.voided, tx.pairId, tx.noAutoPair = nil, nil, true
end

function Ledger:UnpairTransaction(txID)
    if not VM:IsOfficer() then return end
    local tx = VM.db.ledger[txID]
    if not tx or not tx.voided then return end
    local now = time()
    self:ClearPair(tx, now)
    tx.updatedAt = now
    VM.Comms:BroadcastTransaction(tx)
    if VM.UI then VM.UI:RefreshAll() end
end

-- TRANSFER deposits: only the part exceeding the transferred member payments counts as donation
local function TransferValue(tx)
    local full = (tx.unitPriceAtTime or 0) * (tx.count or 1)
    local transferred = tonumber(tx.chargedTotalPrice) or full
    return math.max(0, full - transferred)
end

function Ledger:GetFullItemValue(tx, useHistorical, priceMode)
    if not tx or tx.voided or tx.netValue == 0 or tx.tag == "[RETURNED]" then
        return 0
    end
    if tx.source == "TRANSFER" then
        return TransferValue(tx)
    end
    if tx.itemID == 0 or tx.itemLink == "GOLD" then
        return (tx.unitPriceAtTime or 0) * (tx.count or 1)
    end

    -- Always the current AH price (useHistorical/priceMode arguments are ignored on purpose);
    -- the stored price is only a fallback when no current price is known
    local unitVal = 0
    do
        local livePrice = VM:GetEffectiveLivePrice(tx.itemID, tx.itemLink, tx.unitPriceAtTime) or 0
        unitVal = (livePrice > 0) and livePrice or (tx.unitPriceAtTime or 0)
    end
    return unitVal * (tx.count or 0)
end

-- Returns member/account valuation:
-- * Gold: exact copper
-- * FFA (FREE) & WRITE_OFF OUT: 100% AH value on member
-- * % of AH OUT: rounded member price (chargedTotalPrice); remainder goes dynamically to GUILD (Member)
function Ledger:GetTransactionValue(tx, useHistorical, priceMode)
    if not tx then return 0 end
    if tx.isDerived and tx.derivedValue ~= nil then
        return tx.derivedValue
    end
    if tx.voided or tx.netValue == 0 or tx.tag == "[RETURNED]" then
        return 0
    end
    if tx.source == "TRANSFER" then
        return TransferValue(tx)
    end
    if tx.itemID == 0 or tx.itemLink == "GOLD" then
        return (tx.unitPriceAtTime or 0) * (tx.count or 1)
    end

    local isFFA = (tx.isFFA == true) or (tx.priceMode == "FREE")
    if tx.type == "OUT" and not isFFA and tx.source ~= "WRITE_OFF" then
        if tx.chargedTotalPrice ~= nil and tx.chargedTotalPrice >= 0 then
            return tx.chargedTotalPrice
        elseif tx.chargedUnitPrice ~= nil and tx.chargedUnitPrice > 0 then
            return tx.chargedUnitPrice * (tx.count or 1)
        elseif tx.priceMode == "PERCENT" then
            local base = (tx.unitPriceAtTime and tx.unitPriceAtTime > 0) and tx.unitPriceAtTime or (VM:GetEffectiveLivePrice(tx.itemID, tx.itemLink, tx.unitPriceAtTime) or 0)
            return VM:CalculateMemberTotalPrice(base, tx.count or 1, { mode = "PERCENT", percent = tx.pricePercent or 50 })
        end
    end

    return self:GetFullItemValue(tx, useHistorical, priceMode)
end

-- Computes dynamic zero-sum GUILD adjustment for discounted (% of AH) member withdrawals:
-- Positive = Guild subsidy (OUT on GUILD); Negative = 1g min rounding surplus (IN on GUILD)
function Ledger:GetGuildSubsidyDelta(tx, useHistorical, priceMode)
    if not tx or tx.deleted or tx.voided or tx.netValue == 0 or tx.tag == "[RETURNED]" then return 0 end
    if tx.type ~= "OUT" or tx.type == "SUMMARY" or tx.isDerived then return 0 end
    if tx.itemID == 0 or tx.itemLink == "GOLD" then return 0 end
    if tx.source == "WRITE_OFF" then return 0 end

    local pNorm = VM:NormalizeName(tx.player)
    if pNorm == "GUILD" then return 0 end

    local isFFA = (tx.isFFA == true) or (tx.priceMode == "FREE")
    if isFFA then return 0 end

    local isDiscounted = (tx.priceMode == "PERCENT")
        or (tx.chargedTotalPrice ~= nil and tx.chargedTotalPrice >= 0)
        or (tx.chargedUnitPrice ~= nil and tx.chargedUnitPrice > 0)
    if not isDiscounted then return 0 end

    local fullAH = self:GetFullItemValue(tx, useHistorical, priceMode)
    if fullAH <= 0 then return 0 end

    local memberVal = self:GetTransactionValue(tx, useHistorical, priceMode)
    return fullAH - memberVal
end

local function MatchesPeriod(txTimestamp, period)
    if not period or period == "ALL" or period == "" then return true end
    local txDate = date("*t", txTimestamp or 0)
    local nowDate = date("*t", time())
    if period == "CURRENT" then
        return txDate.year == nowDate.year and txDate.month == nowDate.month
    elseif period == "PREVIOUS" then
        local prevMonth = nowDate.month - 1
        local prevYear = nowDate.year
        if prevMonth <= 0 then
            prevMonth = 12
            prevYear = prevYear - 1
        end
        return txDate.year == prevYear and txDate.month == prevMonth
    end
    return true
end

local function EnsureGroup(groups, key)
    if not groups[key] then
        groups[key] = {
            mainName = key,
            isLegacy = VM:IsLegacyMember(key),
            totalOutValue = 0,
            totalInValue = 0,
            totalGoldIn = 0,
            totalGoldOut = 0,
            totalItemsIn = 0,
            totalCharged = 0,
            transactions = {},
            latestDonationTimestamp = 0
        }
    end
    return groups[key]
end

function Ledger:GetAggregatedByMain(useHistorical, periodFilter, priceMode)
    local groups = {}
    local includeFFA = (VM.db and VM.db.uiPrefs and VM.db.uiPrefs.includeFFA ~= false)
    -- Main character per player name, looked up once per pass (many entries share a player)
    local mainOf = {}

    for _, tx in pairs(VM.db.ledger) do
        local isGold = (tx.itemID == 0 or tx.itemLink == "GOLD")
        local isFFA = (tx.isFFA == true) or (tx.priceMode == "FREE")
        if not tx.deleted and (includeFFA or not isFFA or isGold) and MatchesPeriod(tx.timestamp, periodFilter) then
            local rawPlayer = tx.player or ""
            local pNorm = VM:NormalizeName(rawPlayer)
            local key = mainOf[rawPlayer]
            if not key then
                if pNorm == "UNATTRIBUTED" or pNorm == "GUILD" then
                    key = pNorm
                else
                    key = VM:GetMainFor(pNorm)
                end
                mainOf[rawPlayer] = key
            end

            local grp = EnsureGroup(groups, key)
            local val = self:GetTransactionValue(tx, useHistorical, priceMode)

            if tx.type == "SUMMARY" then
                grp.totalInValue = grp.totalInValue + (tx.contributed or 0)
                grp.totalOutValue = grp.totalOutValue + (tx.received or 0)
                grp.totalGoldIn = grp.totalGoldIn + (tx.goldIn or 0)
                grp.totalGoldOut = (grp.totalGoldOut or 0) + (tx.goldOut or 0)
                grp.totalItemsIn = grp.totalItemsIn + (tx.itemsIn or 0)
                grp.latestDonationTimestamp = math.max(grp.latestDonationTimestamp, tx.timestamp or 0)
            elseif tx.type == "OUT" then
                grp.totalOutValue = grp.totalOutValue + val
                local chargedAmt = (tx.chargedTotalPrice ~= nil) and tx.chargedTotalPrice or ((tx.chargedUnitPrice or 0) * (tx.count or 0))
                grp.totalCharged = grp.totalCharged + chargedAmt
                if isGold then
                    grp.totalGoldOut = (grp.totalGoldOut or 0) + val
                end
            else
                grp.totalInValue = grp.totalInValue + val
                grp.latestDonationTimestamp = math.max(grp.latestDonationTimestamp, tx.timestamp or 0)
                if isGold then
                    grp.totalGoldIn = grp.totalGoldIn + val
                else
                    grp.totalItemsIn = grp.totalItemsIn + val
                end
            end

            table.insert(grp.transactions, tx)

            -- Zero-sum dynamic GUILD entry for % of AH member subsidy or 1g-minimum rounding surplus
            local delta = self:GetGuildSubsidyDelta(tx, useHistorical, priceMode)
            if delta ~= 0 then
                local guildGrp = EnsureGroup(groups, "GUILD")
                if delta > 0 then
                    local subTx = {
                        id = "DERIVED_SUB_" .. tostring(tx.id),
                        type = "OUT",
                        player = "GUILD",
                        rawSender = pNorm,
                        attributedTo = "GUILD",
                        guildCategory = "MEMBER",
                        itemID = tx.itemID,
                        itemLink = tx.itemLink,
                        itemName = tx.itemName,
                        count = tx.count or 1,
                        unitPriceAtTime = tx.unitPriceAtTime,
                        derivedValue = delta,
                        isDerived = true,
                        derivedKind = "SUBSIDY",
                        note = string.format("Member subsidy (%d%% AH)", tx.pricePercent or 50),
                        timestamp = tx.timestamp or 0,
                        source = "DERIVED_SUBSIDY",
                    }
                    guildGrp.totalOutValue = guildGrp.totalOutValue + delta
                    table.insert(guildGrp.transactions, subTx)
                else
                    local surplus = -delta
                    local surTx = {
                        id = "DERIVED_SUR_" .. tostring(tx.id),
                        type = "IN",
                        player = "GUILD",
                        rawSender = pNorm,
                        attributedTo = "GUILD",
                        guildCategory = "MEMBER",
                        itemID = tx.itemID,
                        itemLink = tx.itemLink,
                        itemName = tx.itemName,
                        count = tx.count or 1,
                        unitPriceAtTime = tx.unitPriceAtTime,
                        derivedValue = surplus,
                        isDerived = true,
                        derivedKind = "SURPLUS",
                        note = "Rounding surplus (1g min)",
                        timestamp = tx.timestamp or 0,
                        source = "DERIVED_SURPLUS",
                    }
                    guildGrp.totalInValue = guildGrp.totalInValue + surplus
                    table.insert(guildGrp.transactions, surTx)
                end
            end
        end
    end

    local sorted = {}
    for _, grp in pairs(groups) do
        -- Newest first. Entries of bank log lines often share a time (the log only gives whole hours):
        -- those keep the log's own order (position in the line id), others a stable order by id.
        table.sort(grp.transactions, function(a, b)
            local ta, tb = a.timestamp or 0, b.timestamp or 0
            if ta ~= tb then return ta > tb end
            local sa, pa = tostring(a.id):match("^L%w+_(%u%w*)_(%-?%d+)$")
            local sb, pb = tostring(b.id):match("^L%w+_(%u%w*)_(%-?%d+)$")
            if sa and sb and sa == sb and pa ~= pb then return tonumber(pa) > tonumber(pb) end
            return tostring(a.id) > tostring(b.id)
        end)
        table.insert(sorted, grp)
    end

    table.sort(sorted, function(a, b)
        if a.mainName ~= b.mainName then
            if a.mainName == "UNATTRIBUTED" then return true end
            if b.mainName == "UNATTRIBUTED" then return false end
            if a.mainName == "GUILD" then return true end
            if b.mainName == "GUILD" then return false end
        end
        if a.isLegacy ~= b.isLegacy then
            return not a.isLegacy
        end
        if (a.latestDonationTimestamp or 0) ~= (b.latestDonationTimestamp or 0) then
            return (a.latestDonationTimestamp or 0) > (b.latestDonationTimestamp or 0)
        end
        if a.totalOutValue ~= b.totalOutValue then
            return a.totalOutValue > b.totalOutValue
        end
        return a.mainName < b.mainName
    end)

    return sorted
end

-- Donation leaderboard (sortMode: "TOTAL" | "GOLD" | "ITEMS", periodFilter, hideOfficers)
function Ledger:GetDonationRanking(sortMode, useHistorical, periodFilter, hideOfficers, priceMode)
    local allGroups = self:GetAggregatedByMain(useHistorical, periodFilter, priceMode)
    local ranked = {}

    for _, grp in ipairs(allGroups) do
        local isOfficer = VM:IsOfficerName(grp.mainName)
        if (not hideOfficers or not isOfficer) and grp.mainName ~= "UNATTRIBUTED" and grp.mainName ~= "GUILD" then
            local netTotal = grp.totalInValue - grp.totalOutValue
            local netGold = grp.totalGoldIn - (grp.totalGoldOut or 0)
            local netItems = grp.totalItemsIn - (grp.totalOutValue - (grp.totalGoldOut or 0))

            grp.netTotal = netTotal
            grp.netGold = netGold
            grp.netItems = netItems

            if netTotal > 0 or grp.totalInValue > 0 then
                table.insert(ranked, grp)
            end
        end
    end

    table.sort(ranked, function(a, b)
        if a.isLegacy ~= b.isLegacy then
            return not a.isLegacy
        end
        local valA = (sortMode == "GOLD" and a.netGold) or (sortMode == "ITEMS" and a.netItems) or a.netTotal
        local valB = (sortMode == "GOLD" and b.netGold) or (sortMode == "ITEMS" and b.netItems) or b.netTotal
        if valA ~= valB then
            return valA > valB
        end
        return a.mainName < b.mainName
    end)

    return ranked
end

function Ledger:HasCompactedMonth(playerName, timestamp)
    if not VM.db or not VM.db.ledger or not timestamp or timestamp <= 0 then return false end
    local ym = date("%Y-%m", timestamp)
    local norm = VM:NormalizeName(playerName)
    local main = (norm == "UNATTRIBUTED" or norm == "GUILD" or norm == "") and norm or VM:GetMainFor(norm)
    if main == "" then return false end
    local summaryID = string.format("SUM_%s_%s", main, ym)
    local sumTx = VM.db.ledger[summaryID]
    return (sumTx ~= nil and not sumTx.deleted and sumTx.type == "SUMMARY")
end

-- Monthly History Compaction (Rolls up ledger entries older than 60 days into monthly summaries & purges 90-day tombstones)
function Ledger:CompactMonthlyHistory()
    if not VM.db or not VM.db.ledger then return end
    local now = time()
    local cutoff = now - (60 * 86400)
    local tombstoneCutoff = now - (90 * 86400)

    if not VM.COMPACTION_ENABLED then
        -- Compaction paused: only purge tombstones older than 90 days (well outside any bank log window)
        local purged = 0
        for id, tx in pairs(VM.db.ledger) do
            if tx and tx.deleted and (tx.updatedAt or tx.timestamp or 0) < tombstoneCutoff then
                VM.db.ledger[id] = nil
                purged = purged + 1
            end
        end
        if purged > 0 then
            VM:LogDebug(string.format("Purged %d old tombstones (compaction paused).", purged))
        end
        return
    end
    local groups = {}
    local purgedTombstones = 0

    for id, tx in pairs(VM.db.ledger) do
        if tx and tx.deleted then
            if (tx.updatedAt or tx.timestamp or 0) < tombstoneCutoff then
                VM.db.ledger[id] = nil
                purgedTombstones = purgedTombstones + 1
            end
        elseif tx and not tx.isCompacted and (tx.timestamp or 0) < cutoff and tx.type ~= "SUMMARY" then
            local ym = date("%Y-%m", tx.timestamp or 0)
            local pNorm = VM:NormalizeName(tx.player)
            local main = (pNorm == "UNATTRIBUTED" or pNorm == "GUILD") and pNorm or VM:GetMainFor(pNorm)
            local key = main .. "_" .. ym
            if not groups[key] then
                groups[key] = {
                    txs = {},
                    totalIn = 0,
                    totalOut = 0,
                    totalGoldIn = 0,
                    totalGoldOut = 0,
                    totalItemsIn = 0,
                    subsidyIn = 0,
                    subsidyOut = 0,
                    main = main,
                    ym = ym,
                    ts = tx.timestamp or 0
                }
            end

            local val = self:GetTransactionValue(tx, true)
            if tx.type == "OUT" then
                groups[key].totalOut = groups[key].totalOut + val
                if tx.itemID == 0 or tx.itemLink == "GOLD" then
                    groups[key].totalGoldOut = groups[key].totalGoldOut + val
                end
            else
                groups[key].totalIn = groups[key].totalIn + val
                if tx.itemID == 0 or tx.itemLink == "GOLD" then
                    groups[key].totalGoldIn = groups[key].totalGoldIn + val
                else
                    groups[key].totalItemsIn = groups[key].totalItemsIn + val
                end
            end

            -- Track per-group subsidy/surplus so it is ONLY rolled into GUILD if this group is actually compacted
            local delta = self:GetGuildSubsidyDelta(tx, true)
            if delta > 0 then
                groups[key].subsidyOut = groups[key].subsidyOut + delta
            elseif delta < 0 then
                groups[key].subsidyIn = groups[key].subsidyIn + (-delta)
            end

            table.insert(groups[key].txs, id)
        end
    end

    local compactedGuildSubsidy = {}
    local compactedCount = 0
    for _, g in pairs(groups) do
        local summaryID = string.format("SUM_%s_%s", g.main, g.ym)
        local existingSum = VM.db.ledger[summaryID]
        if #g.txs > 1 or (existingSum and not existingSum.deleted and existingSum.type == "SUMMARY") then
            local baseIn = (existingSum and existingSum.contributed) or 0
            local baseOut = (existingSum and existingSum.received) or 0
            local baseGoldIn = (existingSum and existingSum.goldIn) or 0
            local baseGoldOut = (existingSum and existingSum.goldOut) or 0
            local baseItemsIn = (existingSum and existingSum.itemsIn) or 0

            local totalIn = baseIn + g.totalIn
            local totalOut = baseOut + g.totalOut
            local summaryTx = {
                id = summaryID,
                type = "SUMMARY",
                player = g.main,
                itemName = string.format("%s Monthly Summary", g.ym),
                itemLink = "SUMMARY",
                itemID = 0,
                isManual = false,
                isCompacted = true,
                contributed = totalIn,
                received = totalOut,
                goldIn = baseGoldIn + g.totalGoldIn,
                goldOut = baseGoldOut + g.totalGoldOut,
                itemsIn = baseItemsIn + g.totalItemsIn,
                unitPriceAtTime = totalIn - totalOut,
                chargedUnitPrice = 0,
                count = 1,
                timestamp = (existingSum and existingSum.timestamp) or g.ts,
                updatedAt = now,
                officer = VM:GetPlayerName(),
                source = "COMPACTED",
                deleted = false
            }

            for _, oldID in ipairs(g.txs) do
                VM.db.ledger[oldID] = nil
            end

            VM.db.ledger[summaryID] = summaryTx
            compactedCount = compactedCount + 1

            if g.subsidyIn > 0 or g.subsidyOut > 0 then
                local bucket = compactedGuildSubsidy[g.ym]
                if not bucket then
                    bucket = { inVal = 0, outVal = 0, ts = g.ts }
                    compactedGuildSubsidy[g.ym] = bucket
                end
                bucket.inVal = bucket.inVal + g.subsidyIn
                bucket.outVal = bucket.outVal + g.subsidyOut
            end
        end
    end

    -- Roll preserved subsidy/surplus into GUILD's monthly summary strictly for compacted & deleted member rows
    for ym, sub in pairs(compactedGuildSubsidy) do
        if sub.inVal > 0 or sub.outVal > 0 then
            local gSumID = "SUM_GUILD_" .. ym
            local existing = VM.db.ledger[gSumID]
            local totalIn = ((existing and existing.contributed) or 0) + sub.inVal
            local totalOut = ((existing and existing.received) or 0) + sub.outVal
            VM.db.ledger[gSumID] = {
                id = gSumID,
                type = "SUMMARY",
                player = "GUILD",
                itemName = string.format("%s Monthly Summary", ym),
                itemLink = "SUMMARY",
                itemID = 0,
                isManual = false,
                isCompacted = true,
                contributed = totalIn,
                received = totalOut,
                goldIn = (existing and existing.goldIn) or 0,
                goldOut = (existing and existing.goldOut) or 0,
                itemsIn = (existing and existing.itemsIn) or 0,
                unitPriceAtTime = totalIn - totalOut,
                chargedUnitPrice = 0,
                count = 1,
                timestamp = (existing and existing.timestamp) or sub.ts,
                updatedAt = now,
                officer = VM:GetPlayerName(),
                source = "COMPACTED",
                deleted = false
            }
        end
    end

    if compactedCount > 0 or purgedTombstones > 0 then
        VM:LogDebug(string.format("Compacted %d monthly summaries, purged %d old tombstones.", compactedCount, purgedTombstones))
    end
end

-- Removes cross-client duplicates of the same bank log line (same action/actor/item/count within 48h,
-- recorded by DIFFERENT scanners). Repeated identical transactions by the same scanner are legitimate
-- and kept. Duplicates become local tombstones (dupOf) instead of being hard-deleted, so peers cannot
-- resurrect them and the bank scanner does not re-import them.
function Ledger:CleanupDuplicates()
    if not VM.db or not VM.db.ledger then return 0 end

    local protectedSources = {
        MANUAL = true,
        MANUAL_GOLD = true,
        MANUAL_ASSIGN = true,
        MANUAL_ASSIGN_PAYMENT = true,
        PAYMENT = true,
        DEBT_WRITEOFF = true,
        REFUND = true,
        REQUEST = true,
        GOLD_REQUEST = true,
        RETURN = true,
        COMPACTED = true,
        WRITE_OFF = true,
        TAB_PURCHASE = true,
        GUILD_EXPENSE = true,
        NEED_PAYOUT = true,
    }

    -- Tombstones from this cleanup (dupOf) are local only and never synced. Re-check them under the
    -- current rules, so entries an older, wider rule took for copies come back.
    local restored = 0
    for _, tx in pairs(VM.db.ledger) do
        if tx and tx.dupOf and tx.deleted and not tx.lineDup then
            tx.deleted = false
            tx.dupOf = nil
            restored = restored + 1
        end
    end

    -- Officer-deleted entries take part as anchors: a copy of a deleted line must stay hidden
    local groups = {}
    for id, tx in pairs(VM.db.ledger) do
        if tx and tx.timestamp and not tx.voided and not tx.isManual and tx.type ~= "SUMMARY" and not protectedSources[tx.source or ""] then
            local groupKey = VM:GetTxMatchKey(tx)
            groups[groupKey] = groups[groupKey] or {}
            table.insert(groups[groupKey], { id = id, tx = tx })
        end
    end

    local removedCount = 0

    for _, entries in pairs(groups) do
        if #entries > 1 then
            -- Deleted anchors first, then oldest first
            table.sort(entries, function(a, b)
                local delA, delB = a.tx.deleted and 0 or 1, b.tx.deleted and 0 or 1
                if delA ~= delB then return delA < delB end
                local tsA = a.tx.timestamp or 0
                local tsB = b.tx.timestamp or 0
                if tsA ~= tsB then
                    return tsA < tsB
                end
                return tostring(a.id) < tostring(b.id)
            end)

            local kept = {}
            for _, entry in ipairs(entries) do
                -- A copy of one log line comes from a different client (one client never imports a
                -- line twice), within an hour for log imports; each kept entry absorbs at most one
                -- copy per client, the closest in time.
                local dupOf, bestGap = nil, nil
                local entryScanner = VM:TxScannerKey(entry.tx)
                if not entry.tx.deleted then
                    for _, k in ipairs(kept) do
                        local gap = math.abs((entry.tx.timestamp or 0) - (k.tx.timestamp or 0))
                        -- Two bank log line entries are exact identities: never copies of each other
                        local bothLines = VM:IsLineTxId(k.tx.id) and VM:IsLineTxId(entry.tx.id)
                        if not bothLines and not VM:SameScanner(k.tx, entry.tx) and not VM:AbsorbedFrom(k.absorbed, entry.tx)
                            and gap <= VM:LogCopyTolerance(entry.tx, k.tx) and (not bestGap or gap < bestGap) then
                            dupOf, bestGap = k, gap
                        end
                    end
                end

                if dupOf then
                    dupOf.absorbed[entryScanner] = true
                    entry.tx.deleted = true
                    entry.tx.dupOf = dupOf.id
                    removedCount = removedCount + 1
                else
                    -- Start from the copies sync already merged into this entry (Comms TX handler)
                    local absorbed = {}
                    for k, v in pairs(entry.tx.absorbed or {}) do absorbed[k] = v end
                    table.insert(kept, { id = entry.id, tx = entry.tx, absorbed = absorbed })
                end
            end
        end
    end

    if removedCount > 0 or restored > 0 then
        VM:LogDebug(string.format("Ledger:CleanupDuplicates tombstoned %d cross-client duplicates (%d re-checked).", removedCount, restored))
        if VM.UI and VM.UI.RefreshAll then
            VM.UI:RefreshAll()
        end
    end
    return removedCount
end
