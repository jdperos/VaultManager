-- Vault Manager: Guild Needs tab (1.6.0)
local VM = _G.VaultManager
local UI = VM.UI
local Needs = VM.Needs

local W, THEME
local needsPanel, newNeedFrame

local PRIORITY_LABEL = { [1] = "|cffff7744High|r", [2] = "Normal", [3] = "|cff999999Low|r" }
local OFFER_STATUS = {
    OFFERED = "|cffffcc33waiting for approval|r",
    APPROVED = "|cff44dd77approved - deposit it in the Guild Bank|r",
    DELIVERED = "|cff26a6f2delivered|r",
    DONE = "|cff44dd77done|r",
    DECLINED = "|cffff5555declined|r",
    CANCELLED = "|cff999999cancelled|r",
}

local function PopupEditBox(dialog)
    return dialog.editBox or dialog.EditBox or (dialog.GetName and _G[(dialog:GetName() or "") .. "EditBox"])
end

local function ItemIDFromText(text)
    text = strtrim(tostring(text or ""))
    if text == "" then return nil end
    local id = tonumber(text:match("item:(%d+)")) or tonumber(text)
    if id then return id end
    local fn = GetItemInfo or (C_Item and C_Item.GetItemInfo)
    if fn then
        local ok, _, link = pcall(fn, text)
        if ok and link then return tonumber(link:match("item:(%d+)")) end
    end
    -- A name of an item in my bags or the vault
    local lower = text:lower()
    for _, e in ipairs(Needs:GetPickableItems()) do
        if e.name:lower() == lower then return e.id end
    end
    return nil
end

if StaticPopupDialogs then
    local function SubmitOffer(dialog, text)
        local d = dialog and dialog.data
        if not d then return end
        local _, err = Needs:CreateOffer(d.needId, tonumber(text))
        if err then VM:Print("|cffff4444" .. err .. "|r") end
    end
    StaticPopupDialogs["VAULTMANAGER_NEED_OFFER"] = {
        text = "How many %s do you want to give the guild?\n%s",
        button1 = "Offer",
        button2 = "Cancel",
        hasEditBox = true,
        maxLetters = 5,
        OnShow = function(dialog)
            local eb = PopupEditBox(dialog)
            local d = dialog.data
            if eb then eb:SetText(tostring(d and d.default or "")) eb:SetFocus() end
        end,
        OnAccept = function(dialog)
            local eb = PopupEditBox(dialog)
            SubmitOffer(dialog, eb and eb:GetText())
        end,
        EditBoxOnEnterPressed = function(editBox)
            local dialog = editBox:GetParent()
            SubmitOffer(dialog, editBox:GetText())
            if dialog then dialog:Hide() end
        end,
        timeout = 0,
        whileDead = true,
        hideOnEscape = true,
        preferredIndex = 3,
    }
    StaticPopupDialogs["VAULTMANAGER_NEED_DELETE"] = {
        text = "Delete the guild need for %s?\nOpen offers for it are cancelled.",
        button1 = "Delete",
        button2 = "Cancel",
        OnAccept = function(dialog, data)
            local d = data or dialog.data
            if d then Needs:DeleteNeed(d.needId) end
        end,
        timeout = 0,
        whileDead = true,
        hideOnEscape = true,
        preferredIndex = 3,
    }
end

UI.TAB_HELP = UI.TAB_HELP or {}
UI.TAB_HELP.NEEDS = {
    title = "Guild Needs",
    body = "|cff26a6f2Everyone|r\n" ..
        "• Officers list items the guild needs. Items you carry in your bags or bank (on your characters in this guild) are shown at the top.\n" ..
        "• Your bags and bank are only read on your own computer and are never sent to anyone. Only an offer you make is shared.\n" ..
        "• |cff26a6f2Offer|r tells the officers how many you will give, also for items you still have to farm or craft. Then deposit them in the Guild Bank (in one or a few deposits): Vault Manager links them to your offer.\n" ..
        "• Donation: you are credited with the full AH value. A paid need (e.g. 50% of AH) pays you that part in gold; the rest counts as your donation.\n" ..
        "• Item tooltips show when the guild needs an item. Notices can be turned off in Settings.\n\n" ..
        "|cffffaa00Officers|r\n" ..
        "• |cff26a6f2+ New Need|r: a fixed amount, or a stock level to keep in the bank (the need refills itself from the vault count).\n" ..
        "• Choosing the item: shift-click, drag, Pick, or type its item ID. A name only finds items your game has seen before (bags, bank, Guild Bank, chat links, Ledger, earlier lookups). For anything else type the item ID (e.g. from Wowhead) or shift-click a link once; after that the name works too.\n" ..
        "• Paid offers: |cff26a6f2Approve|r locks the AH price. After the deposit, |cff26a6f2Pay|r adds the payout to Requests (Withdraw, then Mail or Trade) or |cff26a6f2Keep|r books it as a donation.\n" ..
        "• Members without deposit rights can mail the items to an officer; reassign the officer's deposit to the member in the Ledger.",
}

--------------------------------------------------------------------------------
-- Rows
--------------------------------------------------------------------------------
local function CreateNeedRow(content)
    local row = CreateFrame("Frame", nil, content, "BackdropTemplate")
    row:SetSize(732, 44)
    row:EnableMouse(true)
    W.ApplyModernBackdrop(row, THEME.rowOdd, { 0, 0, 0, 0 })
    row.info = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    row.info:SetPoint("TOPLEFT", 10, -6)
    row.info:SetWidth(470)
    row.info:SetJustifyH("LEFT")
    row.meta = row:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    row.meta:SetPoint("TOPLEFT", 10, -24)
    row.meta:SetWidth(470)
    row.meta:SetJustifyH("LEFT")
    row.btns = {}
    for i = 1, 4 do
        local b = W.CreateModernButton(row, 64, 22, "", THEME.accent)
        b:Hide()
        b:HookScript("OnEnter", function(selfBtn)
            if selfBtn.tip then
                GameTooltip:SetOwner(selfBtn, "ANCHOR_TOP")
                GameTooltip:SetText(selfBtn.tip, 1, 1, 1, 1, true)
                GameTooltip:Show()
            end
        end)
        b:HookScript("OnLeave", function() GameTooltip:Hide() end)
        b:SetScript("OnClick", function(selfBtn)
            if selfBtn:IsEnabled() and selfBtn.action then selfBtn.action() end
        end)
        row.btns[i] = b
    end
    row:SetScript("OnEnter", function(selfRow)
        selfRow:SetBackdropColor(THEME.rowHover[1], THEME.rowHover[2], THEME.rowHover[3], 1)
        if selfRow.itemID then W.ShowItemTooltip(selfRow, nil, selfRow.itemID, nil) end
    end)
    row:SetScript("OnLeave", function(selfRow)
        local bg = selfRow.baseBg or THEME.rowOdd
        selfRow:SetBackdropColor(bg[1], bg[2], bg[3], bg[4])
        W.HideItemTooltip()
    end)
    return row
end

local function SetButtons(row, defs)
    local x = -8
    for i = 1, 4 do
        local b = row.btns[i]
        local d = defs[i]
        b:ClearAllPoints()
        if d then
            b:SetText(d.label)
            b:SetSize(d.width or 64, 22)
            b.accentColor = d.color or THEME.accent
            b.action = d.action
            b.tip = d.tip
            b:SetPoint("RIGHT", row, "RIGHT", x, 0)
            x = x - (d.width or 64) - 4
            b:SetModernEnabled(d.enabled ~= false)
            b:Show()
        else
            b:Hide()
        end
    end
end

--------------------------------------------------------------------------------
-- Panel
--------------------------------------------------------------------------------
function UI:BuildNeedsPanel(panel)
    W, THEME = UI.W, UI.W.THEME
    needsPanel = panel

    panel.summary = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    panel.summary:SetPoint("TOPLEFT", 12, -14)
    panel.summary:SetWidth(430)
    panel.summary:SetJustifyH("LEFT")

    local helpBtn = W.CreateModernButton(panel, 60, 24, "? Help", THEME.accent)
    helpBtn:SetPoint("TOPRIGHT", -10, -8)
    helpBtn:SetScript("OnClick", function() UI:ShowTabHelp("NEEDS") end)

    local newBtn = W.CreateModernButton(panel, 96, 24, "+ New Need", THEME.green)
    newBtn:SetPoint("RIGHT", helpBtn, "LEFT", -6, 0)
    newBtn:SetScript("OnClick", function() UI:ShowNewNeed() end)
    W.AttachHelp(newBtn, "Add an item the guild needs (officers).")
    panel.newBtn = newBtn

    local closedBtn = W.CreateModernButton(panel, 110, 24, "Show finished", THEME.border)
    closedBtn:SetPoint("RIGHT", newBtn, "LEFT", -6, 0)
    closedBtn:SetScript("OnClick", function()
        panel.showClosed = not panel.showClosed
        UI:RefreshNeeds()
    end)
    W.AttachHelp(closedBtn, "Also show filled, expired and closed needs.")
    panel.closedBtn = closedBtn

    panel.scroll = W.CreateScrollArea(panel, -40, 4)
    panel.rows = {}
end

local function GetRow(i)
    local row = needsPanel.rows[i]
    if not row then
        row = CreateNeedRow(needsPanel.scroll.content)
        needsPanel.rows[i] = row
    end
    return row
end

local function OwnBreakdown(parts)
    local out = {}
    for _, p in ipairs(parts) do
        local bits = {}
        if p.bags > 0 then table.insert(bits, p.bags .. " bags") end
        if p.bank > 0 then table.insert(bits, p.bank .. " bank") end
        table.insert(out, string.format("%s: %s", VM:ColorizeName(p.name), table.concat(bits, ", ")))
    end
    return table.concat(out, "; ")
end

function UI:UpdateNeedsTabLabel()
    local f = _G["VaultManagerMainFrame"]
    local btn = f and f.navButtons and f.navButtons[7]
    if not btn or not Needs then return end
    local n = VM:IsOfficer() and Needs:GetOfficerActionCount() or #Needs:GetHelpable()
    btn:SetText(n > 0 and string.format("Guild Needs |cffffd700(%d)|r", n) or "Guild Needs")
end

function UI:RefreshNeeds()
    if not needsPanel or not needsPanel:IsVisible() or not Needs then return end
    local isOfficer = VM:IsOfficer()
    needsPanel.newBtn:SetModernEnabled(isOfficer)
    needsPanel.closedBtn:SetText(needsPanel.showClosed and "Hide finished" or "Show finished")
    if isOfficer then Needs:MatchDeposits(); Needs:ReconcilePayouts() end

    local list = Needs:GetSortedNeeds(needsPanel.showClosed, true)
    -- Groups: open needs (ones I can help with first), stock levels that are met, finished
    local GROUP = { OPEN = 1, STOCKED = 2 }
    local haveCache, groupOf = {}, {}
    for _, n in ipairs(list) do
        haveCache[n.id] = { Needs:GetOwnCount(n.itemID) }
        groupOf[n.id] = GROUP[Needs:GetState(n)] or 3
    end
    table.sort(list, function(a, b)
        local ga, gb = groupOf[a.id], groupOf[b.id]
        if ga ~= gb then return ga < gb end
        local ha, hb = (haveCache[a.id][1] or 0) > 0, (haveCache[b.id][1] or 0) > 0
        if ha ~= hb then return ha end
        local pa, pb = tonumber(a.priority) or 2, tonumber(b.priority) or 2
        if pa ~= pb then return pa < pb end
        return (a.createdAt or 0) > (b.createdAt or 0)
    end)

    local openCount, helpCount = 0, 0
    for _, n in ipairs(list) do
        if Needs:GetState(n) == "OPEN" then
            openCount = openCount + 1
            if (haveCache[n.id][1] or 0) > 0 then helpCount = helpCount + 1 end
        end
    end
    local summary = string.format("|cffffd700%d|r open need%s", openCount, openCount == 1 and "" or "s")
    if helpCount > 0 then summary = summary .. string.format("  ·  |cff44dd77you can help with %d|r", helpCount) end
    if isOfficer then
        local act = Needs:GetOfficerActionCount()
        if act > 0 then summary = summary .. string.format("  ·  |cffffaa00%d offer%s need you|r", act, act == 1 and "" or "s") end
    end
    if not isOfficer and openCount > 0 then
        summary = summary .. "  ·  |cff999999Offer, then deposit in the Guild Bank|r"
    end
    needsPanel.summary:SetText(summary)

    local me = VM:GetPlayerName()
    local idx, y = 0, 0
    local function AddRow(height, bg)
        idx = idx + 1
        local row = GetRow(idx)
        row:SetHeight(height)
        row:ClearAllPoints()
        row:SetPoint("TOPLEFT", 0, -y)
        row.baseBg = bg
        row:SetBackdropColor(bg[1], bg[2], bg[3], bg[4])
        row:Show()
        y = y + height + 2
        return row
    end

    local GROUP_TITLE = {
        [1] = "|cffffd700Open needs|r",
        [2] = "|cff44dd77Stock levels met|r  |cff999999- these open again when the Guild Bank runs low|r",
        [3] = "|cff999999Finished|r  |cff777777- filled, expired or closed|r",
    }
    local lastGroup
    for i, need in ipairs(list) do
        local state = Needs:GetState(need)
        if groupOf[need.id] ~= lastGroup and (groupOf[need.id] > 1 or #list > 0) then
            lastGroup = groupOf[need.id]
            local hrow = AddRow(20, THEME.headerBg)
            hrow.itemID = nil
            hrow.info:SetText("")
            hrow.meta:ClearAllPoints()
            hrow.meta:SetPoint("LEFT", 10, 0)
            hrow.meta:SetText(GROUP_TITLE[lastGroup])
            SetButtons(hrow, {})
        end
        local have, parts = haveCache[need.id][1] or 0, haveCache[need.id][2] or {}
        local remaining = Needs:GetRemaining(need)
        local row = AddRow(44, (i % 2 == 0) and THEME.rowEven or THEME.rowOdd)
        row.itemID = need.itemID

        local amountTxt
        if need.mode == "STOCK" and remaining <= 0 then
            amountTxt = string.format("keep %d in the bank (has %d)", need.qty, Needs:GetBankCount(need.itemID))
        elseif need.mode == "STOCK" then
            amountTxt = string.format("keep %d in the bank (has %d, |cffffd700%d short|r)", need.qty, Needs:GetBankCount(need.itemID), remaining)
        else
            amountTxt = string.format("%d wanted (|cffffd700%d left|r)", need.qty, remaining)
        end
        local stateTag = ""
        if state == "FILLED" then stateTag = " |cff44dd77[FILLED]|r"
        elseif state == "STOCKED" then stateTag = " |cff44dd77[IN STOCK]|r"
        elseif state == "EXPIRED" then stateTag = " |cff999999[EXPIRED]|r"
        elseif state == "CLOSED" then stateTag = " |cff999999[CLOSED]|r" end
        local pay = Needs:DescribePay(need)
        local icon = Needs:GetItemIcon(need.itemID)
        local iconTxt = icon and ("|T" .. tostring(icon) .. ":14:14|t ") or ""
        row.info:SetText(string.format("%s%s  —  %s  —  |cff26a6f2%s|r%s", iconTxt, Needs:GetItemLabel(need), amountTxt, pay, stateTag))

        local metaBits = {}
        if have > 0 then
            table.insert(metaBits, string.format("|cff44dd77You have %d|r (%s)", have, OwnBreakdown(parts)))
        end
        local pending = Needs:GetPendingOfferCount(need.id)
        if pending > 0 then table.insert(metaBits, string.format("offered: %d", pending)) end
        table.insert(metaBits, string.format("%s · %s", need.category == "RAID" and "Raid" or "Member", PRIORITY_LABEL[tonumber(need.priority) or 2] or "Normal"))
        if (tonumber(need.expiresAt) or 0) > 0 and state == "OPEN" then
            table.insert(metaBits, "until " .. date("%d %b", need.expiresAt))
        end
        if need.note and need.note ~= "" then table.insert(metaBits, "|cffcccccc" .. need.note .. "|r") end
        row.meta:SetText(table.concat(metaBits, "  ·  "))

        local defs = {}
        local myOffer = Needs:GetMyOpenOffer(need.id)
        if isOfficer then
            table.insert(defs, { label = "Delete", width = 56, color = THEME.red, tip = "Remove this need for everyone.",
                action = function()
                    local dlg = StaticPopup_Show and StaticPopup_Show("VAULTMANAGER_NEED_DELETE", need.itemName or "this item")
                    if dlg then dlg.data = { needId = need.id } else Needs:DeleteNeed(need.id) end
                end })
            table.insert(defs, { label = "Edit", width = 44, color = THEME.accent, tip = "Change the amount, payment, priority, expiry or note.",
                action = function() UI:ShowNewNeed(need) end })
            if need.status == "OPEN" then
                table.insert(defs, { label = "Close", width = 52, color = THEME.border, tip = "Stop asking for this item (it stays in the list as closed).",
                    action = function() Needs:CloseNeed(need.id) end })
            else
                table.insert(defs, { label = "Reopen", width = 56, color = THEME.border, action = function() Needs:ReopenNeed(need.id) end })
            end
        end
        if not myOffer and state == "OPEN" then
            -- Members can also offer items they are going to farm or craft
            table.insert(defs, 1, { label = "Offer", width = 56, color = THEME.green,
                tip = have > 0 and "Tell the officers how many you will give, then deposit them in the Guild Bank."
                    or "You carry none right now. You can still offer items you will farm or craft, and deposit them later.",
                action = function()
                    local maxGive = (have > 0) and math.min(have, remaining) or remaining
                    local line = (have > 0) and string.format("You have %d, the guild needs %d. (%s)", have, remaining, pay)
                        or string.format("You carry none right now; the guild needs %d. (%s)", remaining, pay)
                    local dlg = StaticPopup_Show and StaticPopup_Show("VAULTMANAGER_NEED_OFFER", need.itemName or "items", line)
                    if dlg then dlg.data = { needId = need.id, default = maxGive } end
                end })
        end
        SetButtons(row, defs)

        -- Offer rows: officers see every open one, members their own
        for _, o in ipairs(Needs:GetOffersFor(need.id, true)) do
            local mine = VM:IsSameCharacter(o.member, me)
            if isOfficer or mine then
                local orow = AddRow(26, THEME.rowSpecial)
                orow.itemID = need.itemID
                orow.info:SetText("")
                local txt = string.format("   |cff888888>|r %s offers %d  —  %s", VM:ColorizeName(o.member), o.count, OFFER_STATUS[o.status] or o.status)
                if o.status == "DELIVERED" then
                    txt = string.format("   |cff888888>|r %s delivered %d  —  ", VM:ColorizeName(o.member), tonumber(o.delivered) or 0)
                    if o.payoutReq and o.payoutReq ~= "" then
                        txt = txt .. string.format("|cff26a6f2payout %s in Requests|r", VM:FormatMoney(o.payout))
                    else
                        txt = txt .. string.format("|cffffaa00payout %s due|r", VM:FormatMoney(o.payout))
                    end
                elseif o.status == "APPROVED" and (tonumber(o.unitPrice) or 0) > 0 and Needs:IsPaid(need) then
                    txt = txt .. string.format(" |cff999999(pays about %s)|r", VM:FormatMoney(Needs:CalcPayout(need, o.unitPrice, o.count)))
                end
                orow.meta:ClearAllPoints()
                orow.meta:SetPoint("LEFT", 10, 0)
                orow.meta:SetText(txt)
                local odefs = {}
                if isOfficer and o.status == "OFFERED" and Needs:IsPaid(need) then
                    table.insert(odefs, { label = "Approve", width = 60, color = THEME.green, tip = "Locks today's AH price for the payout.", action = function() Needs:ApproveOffer(o.id) end })
                    table.insert(odefs, { label = "Decline", width = 56, color = THEME.red, action = function() Needs:DeclineOffer(o.id) end })
                elseif isOfficer and o.status == "DELIVERED" and (not o.payoutReq or o.payoutReq == "") then
                    table.insert(odefs, { label = "Pay", width = 48, color = THEME.green, tip = "Adds the payout to Requests: Withdraw the gold at the Guild Bank, then send it by mail or trade.", action = function()
                        -- The payout continues in Requests (Withdraw, then Mail or Trade): go there
                        if Needs:CreatePayout(o.id) then UI:SelectTab(2) end
                    end })
                    table.insert(odefs, { label = "Keep", width = 48, color = THEME.border, tip = "No payment: the member keeps the full value as donation.", action = function() Needs:KeepAsDonation(o.id) end })
                elseif (mine or isOfficer) and (o.status == "OFFERED" or o.status == "APPROVED") then
                    table.insert(odefs, { label = "Cancel", width = 56, color = THEME.red, action = function() Needs:CancelOffer(o.id) end })
                end
                SetButtons(orow, odefs)
            end
        end
    end

    if #list == 0 then
        local row = AddRow(44, THEME.rowOdd)
        row.itemID = nil
        row.info:SetText(isOfficer and "No guild needs yet. Use |cff26a6f2+ New Need|r to ask members for items." or "The guild does not need anything right now.")
        row.meta:SetText("")
        SetButtons(row, {})
    end
    for i = idx + 1, #needsPanel.rows do needsPanel.rows[i]:Hide() end
    -- Offer rows re-anchor their meta line; restore it for reuse as need rows
    for i = 1, idx do
        local r = needsPanel.rows[i]
        if r:GetHeight() >= 40 then
            r.meta:ClearAllPoints()
            r.meta:SetPoint("TOPLEFT", 10, -24)
        end
    end
    needsPanel.scroll.content:SetHeight(math.max(1, y))
end

--------------------------------------------------------------------------------
-- New need window
--------------------------------------------------------------------------------
local MODE_OPTIONS = { { key = "COUNT", label = "Fixed amount" }, { key = "STOCK", label = "Keep in stock" } }
local PAY_OPTIONS = { { key = "DONATION", label = "Donation" }, { key = "PERCENT", label = "% of AH" }, { key = "FIXED", label = "Price per item" } }
local CAT_OPTIONS = { { key = "MEMBER", label = "Member" }, { key = "RAID", label = "Raid" } }
local PRIO_OPTIONS = { { key = 1, label = "High" }, { key = 2, label = "Normal" }, { key = 3, label = "Low" } }
local EXP_OPTIONS = { { key = 0, label = "Never" }, { key = 3, label = "3 days" }, { key = 7, label = "7 days" }, { key = 14, label = "14 days" }, { key = 30, label = "30 days" } }

local function Label(options, key)
    for _, o in ipairs(options) do if o.key == key then return o.label end end
    return options[1].label
end

-- Scrollable, alphabetical item list under the item box (Pick button, or suggestions while typing)
local pickerFrame
local function HidePicker() if pickerFrame then pickerFrame:Hide() end end

local ROW_STEP = 21
-- Keyboard selection in the list (arrow keys / Enter)
local function HighlightPicker()
    local p = pickerFrame
    if not p then return end
    for i, b in ipairs(p.buttons) do
        local c = (i == p.sel) and THEME.rowHover or THEME.rowOdd
        b:SetBackdropColor(c[1], c[2], c[3], c[4] or 1)
    end
    if p.sel and p.sf then
        local top, view = (p.sel - 1) * ROW_STEP, p.sf:GetHeight() or 200
        local cur = p.sf:GetVerticalScroll() or 0
        if top < cur then
            p.sf:SetVerticalScroll(top)
        elseif top + ROW_STEP > cur + view then
            p.sf:SetVerticalScroll(math.max(0, top + ROW_STEP - view))
        end
    end
end

local function MovePickerSelection(delta)
    local p = pickerFrame
    if not p or not p:IsShown() or (p.count or 0) == 0 then return false end
    local sel = (p.sel or 0) + delta
    if sel < 1 then sel = p.count elseif sel > p.count then sel = 1 end
    p.sel = sel
    HighlightPicker()
    return true
end

local function ChoosePickerSelection()
    local p = pickerFrame
    if not p or not p:IsShown() or not p.sel then return false end
    local b = p.buttons[p.sel]
    if not b or not b:IsShown() then return false end
    b:Click()
    return true
end

local function ShowPicker(f, filter)
    if not pickerFrame then
        local p = CreateFrame("Frame", "VaultManagerNeedPicker", f, "BackdropTemplate")
        pickerFrame = p
        p:SetSize(270, 220)
        p:SetFrameStrata("FULLSCREEN_DIALOG")
        p:SetFrameLevel((f:GetFrameLevel() or 200) + 30)
        p:SetClampedToScreen(true)
        W.ApplyModernBackdrop(p, { 0.05, 0.06, 0.08, 0.98 }, THEME.accent)
        p:SetPoint("TOPLEFT", f.itemBox, "BOTTOMLEFT", 0, -2)
        local sf = CreateFrame("ScrollFrame", nil, p, "UIPanelScrollFrameTemplate")
        sf:SetPoint("TOPLEFT", 4, -4)
        sf:SetPoint("BOTTOMRIGHT", -24, 4)
        local content = CreateFrame("Frame", nil, sf)
        content:SetSize(238, 1)
        sf:SetScrollChild(content)
        p.content, p.buttons, p.sf = content, {}, sf
        p:Hide()
    end
    local p = pickerFrame
    local items = Needs:GetPickableItems(filter)
    for _, b in ipairs(p.buttons) do b:Hide() end
    if #items == 0 then p:Hide() return 0 end
    for i, e in ipairs(items) do
        local b = p.buttons[i]
        if not b then
            b = CreateFrame("Button", nil, p.content, "BackdropTemplate")
            b:SetSize(238, 20)
            W.ApplyModernBackdrop(b, THEME.rowOdd, { 0, 0, 0, 0 })
            b.icon = b:CreateTexture(nil, "OVERLAY")
            b.icon:SetSize(16, 16)
            b.icon:SetPoint("LEFT", 3, 0)
            b.label = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            b.label:SetPoint("LEFT", 23, 0)
            b.label:SetPoint("RIGHT", -4, 0)
            b.label:SetJustifyH("LEFT")
            b.index = i
            b:SetScript("OnEnter", function(selfBtn) p.sel = selfBtn.index; HighlightPicker() end)
            b:SetScript("OnClick", function(selfBtn)
                HidePicker()
                f.itemBox:SetText(tostring(selfBtn.itemID))
                f:UpdatePreview()
                if f.qtyBox then f.qtyBox:SetFocus() else f.itemBox:ClearFocus() end
            end)
            p.buttons[i] = b
        end
        b:ClearAllPoints()
        b:SetPoint("TOPLEFT", 0, -(i - 1) * ROW_STEP)
        b.itemID = e.id
        local icon = Needs:GetItemIcon(e.id)
        b.icon:SetTexture(icon)
        b.label:SetText(e.have > 0 and string.format("%s |cff44dd77(you have %d)|r", e.name, e.have) or e.name)
        b:Show()
    end
    p.count = #items
    p.sel = 1
    p.content:SetHeight(#items * ROW_STEP)
    p:SetHeight(math.min(220, #items * ROW_STEP + 8))
    -- Scroll bar only when the list is longer than the box
    local bar = p.sf.ScrollBar or _G[(p.sf:GetName() or "") .. "ScrollBar"]
    if bar and bar.SetShown then bar:SetShown(#items * ROW_STEP + 8 > 220) end
    p.sf:SetVerticalScroll(0)
    p:Show()
    HighlightPicker()
    return #items
end

function UI:ShowNewNeed(editNeed)
    if not VM:IsOfficer() then return end
    W, THEME = UI.W, UI.W.THEME
    if not newNeedFrame then
        local f = CreateFrame("Frame", "VaultManagerNewNeed", UIParent, "BackdropTemplate")
        newNeedFrame = f
        f:SetSize(400, 344)
        f:SetPoint("CENTER")
        f:SetFrameStrata("FULLSCREEN_DIALOG")
        f:SetFrameLevel(200)
        f:SetClampedToScreen(true)
        f:SetMovable(true)
        f:EnableMouse(true)
        f:RegisterForDrag("LeftButton")
        f:SetScript("OnDragStart", f.StartMoving)
        f:SetScript("OnDragStop", f.StopMovingOrSizing)
        W.ApplyModernBackdrop(f, THEME.bg, THEME.accent)
        table.insert(UISpecialFrames, "VaultManagerNewNeed")

        f.title = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        f.title:SetPoint("TOPLEFT", 14, -12)
        f:HookScript("OnHide", HidePicker)
        local closeBtn = W.CreateModernButton(f, 22, 22, "X", THEME.red)
        closeBtn:SetPoint("TOPRIGHT", -10, -10)
        closeBtn:SetScript("OnClick", function() f:Hide() end)

        local y = -40
        local function Lbl(text)
            local l = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
            l:SetPoint("TOPLEFT", 14, y - 5)
            l:SetText(text)
            return l
        end

        Lbl("Item:")
        f.itemBox = W.CreateModernEditBox(f, 206, 24, false)
        f.itemBox:SetPoint("TOPLEFT", 110, y)
        f.itemBox:SetScript("OnTextChanged", function(_, userInput)
            f:UpdatePreview()
            -- Typing a name shows the matching items to click on
            local txt = strtrim(f.itemBox:GetText() or "")
            if userInput and #txt >= 2 and not tonumber(txt) and not txt:find("item:") then
                ShowPicker(f, txt)
            elseif userInput then
                HidePicker()
            end
        end)
        -- Arrow keys move through the list, Enter picks, Escape closes the list
        if f.itemBox.SetAltArrowKeyMode then pcall(f.itemBox.SetAltArrowKeyMode, f.itemBox, false) end
        f.itemBox:SetScript("OnArrowPressed", function(_, key)
            if key == "DOWN" then
                if not (pickerFrame and pickerFrame:IsShown()) then
                    local txt = strtrim(f.itemBox:GetText() or "")
                    ShowPicker(f, (txt ~= "" and not tonumber(txt) and not txt:find("item:")) and txt or nil)
                else
                    MovePickerSelection(1)
                end
            elseif key == "UP" then
                MovePickerSelection(-1)
            end
        end)
        f.itemBox:SetScript("OnEnterPressed", function(selfBox)
            if not ChoosePickerSelection() then selfBox:ClearFocus() end
        end)
        f.itemBox:SetScript("OnTabPressed", function()
            if not ChoosePickerSelection() then f.qtyBox:SetFocus() end
        end)
        f.itemBox:SetScript("OnEscapePressed", function(selfBox)
            if pickerFrame and pickerFrame:IsShown() then HidePicker() else selfBox:ClearFocus() end
        end)
        f.pickBtn = W.CreateModernButton(f, 60, 24, "Pick", THEME.accent)
        f.pickBtn:SetPoint("LEFT", f.itemBox, "RIGHT", 4, 0)
        W.AttachHelp(f.pickBtn, "Choose from the items in your bags and bank and in the Guild Bank. Type part of a name first to narrow the list.")
        f.pickBtn:SetScript("OnClick", function()
            if pickerFrame and pickerFrame:IsShown() then HidePicker() return end
            local txt = strtrim(f.itemBox:GetText() or "")
            local filter = (txt ~= "" and not tonumber(txt) and not txt:find("item:")) and txt or nil
            if ShowPicker(f, filter) == 0 then
                VM:Print("No matching items in your bags, bank or the Guild Bank. Open your bank once so Vault Manager can see it.")
            end
        end)
        y = y - 26
        f.itemIcon = f:CreateTexture(nil, "OVERLAY")
        f.itemIcon:SetSize(16, 16)
        f.itemIcon:SetPoint("TOPLEFT", 110, y + 1)
        f.itemIcon:Hide()
        f.itemHint = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        f.itemHint:SetPoint("TOPLEFT", 130, y)
        f.itemHint:SetWidth(250)
        f.itemHint:SetHeight(28)
        f.itemHint:SetJustifyV("TOP")
        f.itemHint:SetJustifyH("LEFT")
        y = y - 34

        local function Dropdown(text, width, options, field)
            Lbl(text)
            local dd = W.CreateModernDropdown(f, width, 24)
            dd:SetPoint("TOPLEFT", 110, y)
            dd:SetScript("OnClick", function(selfBtn)
                UI:OpenChoiceMenu(selfBtn, selfBtn.options or options, f.values[field], function(key)
                    f.values[field] = key
                    f:UpdatePreview()
                end)
            end)
            dd.options, dd.field = options, field
            y = y - 30
            return dd
        end

        f.modeDD = Dropdown("Amount:", 130, MODE_OPTIONS, "mode")
        f.qtyBox = W.CreateModernEditBox(f, 70, 24, true)
        f.qtyBox:SetPoint("LEFT", f.modeDD, "RIGHT", 8, 0)
        f.payDD = Dropdown("Payment:", 130, PAY_OPTIONS, "payMode")
        f.payBox = W.CreateModernEditBox(f, 70, 24, false)
        f.payBox:SetPoint("LEFT", f.payDD, "RIGHT", 8, 0)
        f.payUnit = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        f.payUnit:SetPoint("LEFT", f.payBox, "RIGHT", 6, 0)
        f.catDD = Dropdown("Category:", 130, CAT_OPTIONS, "category")
        f.prioDD = Dropdown("Priority:", 130, PRIO_OPTIONS, "priority")
        f.expDD = Dropdown("Expires:", 130, EXP_OPTIONS, "expires")
        Lbl("Note:")
        f.noteBox = W.CreateModernEditBox(f, 270, 24, false)
        f.noteBox:SetPoint("TOPLEFT", 110, y)
        f.noteBox:SetMaxLetters(60)
        y = y - 34

        local create = W.CreateModernButton(f, 120, 26, "Create Need", THEME.green)
        f.createBtn = create
        create:SetPoint("BOTTOMRIGHT", -14, 14)
        create:SetScript("OnClick", function()
            local itemID = ItemIDFromText(f.itemBox:GetText())
            local v = f.values
            local payValue = 0
            if v.payMode == "PERCENT" then
                payValue = tonumber(f.payBox:GetText()) or 0
            elseif v.payMode == "FIXED" then
                local txt = (f.payBox:GetText() or ""):gsub(",", ".")
                payValue = math.floor((tonumber(txt) or 0) * 10000 + 0.5)
            end
            local days = tonumber(v.expires) or 0
            local expiresAt = days > 0 and (time() + days * 86400) or 0
            if days < 0 then expiresAt = f.keepExpiresAt or 0 end
            local spec = {
                itemID = itemID, qty = tonumber(f.qtyBox:GetText()), mode = v.mode,
                payMode = v.payMode, payValue = payValue, category = v.category, priority = v.priority,
                expiresAt = expiresAt, note = f.noteBox:GetText(),
            }
            local need, err
            if f.editId then need, err = Needs:EditNeed(f.editId, spec) else need, err = Needs:CreateNeed(spec) end
            if err then
                VM:Print("|cffff4444" .. err .. "|r")
            elseif need then
                VM:Print(string.format(f.editId and "Guild need changed: %s." or "Guild need added: %s.", Needs:GetItemLabel(need)))
                f:Hide()
            end
        end)

        function f:UpdatePreview()
            local v = self.values
            for _, dd in ipairs({ self.modeDD, self.payDD, self.catDD, self.prioDD, self.expDD }) do
                dd:SetText(Label(dd.options, v[dd.field]))
            end
            if v.payMode == "DONATION" then
                self.payBox:Hide(); self.payUnit:SetText("")
            else
                self.payBox:Show()
                self.payUnit:SetText(v.payMode == "PERCENT" and "% of AH" or "gold each")
            end
            local id = ItemIDFromText(self.itemBox:GetText())
            if id then
                local name = Needs:GetItemName(id)
                local inBank = Needs:GetBankCount(id)
                local icon = Needs:GetItemIcon(id)
                self.itemIcon:SetTexture(icon)
                if icon then self.itemIcon:Show() else self.itemIcon:Hide() end
                local other = Needs:GetOtherOpenNeed(id, self.editId)
                local otherTxt = other and string.format("  |cffffaa00(also in another open need: %d)|r", tonumber(other.qty) or 0) or ""
                if name then
                    self.itemHint:SetText(string.format("|cff44dd77%s|r - %d in the Guild Bank now%s", name, inBank, otherTxt))
                else
                    self.itemHint:SetText(string.format("|cffffcc33Loading item %d...|r (if it stays like this, check the item ID)", id))
                end
            else
                self.itemIcon:Hide()
                local typed = strtrim(self.itemBox:GetText() or "")
                if #typed >= 2 and not tonumber(typed) and #Needs:GetPickableItems(typed) == 0 then
                    -- The client has no name search: only items it has seen can be found by name
                    self.itemHint:SetText("|cffffaa00No item found by that name.|r Names only work for items you have seen before. Type the item ID (e.g. from Wowhead) or shift-click a link once; after that the name works too.")
                else
                    self.itemHint:SetText("Shift-click, drag or Pick an item, or type its item ID. Typing a name only finds items you have seen before (bags, bank, Guild Bank, chat links, Ledger).")
                end
            end
        end

        -- Drop an item from the bags onto the box
        local function TakeCursorItem()
            if not GetCursorInfo then return end
            local kind, cursorID, cursorLink = GetCursorInfo()
            if kind == "item" and (cursorID or cursorLink) then
                f.itemBox:SetText(cursorLink or tostring(cursorID))
                ClearCursor()
                f:UpdatePreview()
                return true
            end
        end
        f.itemBox:SetScript("OnReceiveDrag", TakeCursorItem)
        f.itemBox:HookScript("OnMouseDown", TakeCursorItem)

        -- Shift-click an item while this window is open (and no chat line is being typed): the item goes
        -- into the box and the bag does not open its stack-split dialog
        local function TakeLink(text)
            local chatOpen = ChatEdit_GetActiveWindow and ChatEdit_GetActiveWindow()
            if newNeedFrame and newNeedFrame:IsShown() and not chatOpen and type(text) == "string" and text:find("item:") then
                newNeedFrame.itemBox:SetText(text)
                newNeedFrame:UpdatePreview()
                return true
            end
            return false
        end
        if not UI.needsLinkHooked then
            UI.needsLinkHooked = true
            if ChatEdit_InsertLink then
                local orig = ChatEdit_InsertLink
                ChatEdit_InsertLink = function(text, ...)
                    if TakeLink(text) then return true end
                    return orig(text, ...)
                end
            end
            if ChatFrameUtil and ChatFrameUtil.InsertLink then
                local origU = ChatFrameUtil.InsertLink
                ChatFrameUtil.InsertLink = function(text, ...)
                    if TakeLink(text) then return true end
                    return origU(text, ...)
                end
            end
            -- Bag addons with their own click handling: take the link and close a stack-split dialog
            if hooksecurefunc and HandleModifiedItemClick then
                hooksecurefunc("HandleModifiedItemClick", function(link)
                    if TakeLink(link) and C_Timer and C_Timer.After then
                        C_Timer.After(0, function()
                            if StackSplitFrame and StackSplitFrame:IsShown() then StackSplitFrame:Hide() end
                        end)
                    end
                end)
            end
        end
    end
    local f = newNeedFrame
    HidePicker()
    f.editId = editNeed and editNeed.id or nil
    f.keepExpiresAt = nil
    f.expDD.options = EXP_OPTIONS
    if editNeed then
        f.title:SetText("|cffffd700Edit Guild Need|r")
        f.createBtn:SetText("Save Changes")
        f.values = { mode = editNeed.mode or "COUNT", payMode = editNeed.payMode or "DONATION", category = editNeed.category or "MEMBER",
            priority = tonumber(editNeed.priority) or 2, expires = 0 }
        local exp = tonumber(editNeed.expiresAt) or 0
        if exp > 0 then
            f.keepExpiresAt = exp
            local opts = { { key = -1, label = "Keep (" .. date("%d %b", exp) .. ")" } }
            for _, o in ipairs(EXP_OPTIONS) do table.insert(opts, o) end
            f.expDD.options = opts
            f.values.expires = -1
        end
        f.itemBox:SetText(tostring(editNeed.itemID))
        f.qtyBox:SetText(tostring(editNeed.qty or ""))
        if editNeed.payMode == "FIXED" then
            f.payBox:SetText(tostring((tonumber(editNeed.payValue) or 0) / 10000))
        elseif editNeed.payMode == "PERCENT" then
            f.payBox:SetText(tostring(editNeed.payValue or 50))
        else
            f.payBox:SetText("50")
        end
        f.noteBox:SetText(editNeed.note or "")
    else
        f.title:SetText("|cffffd700New Guild Need|r")
        f.createBtn:SetText("Create Need")
        f.values = { mode = "COUNT", payMode = "DONATION", category = "MEMBER", priority = 2, expires = 0 }
        f.itemBox:SetText("")
        f.qtyBox:SetText("")
        f.payBox:SetText("50")
        f.noteBox:SetText("")
    end
    f:UpdatePreview()
    f:Show()
    if not editNeed then f.itemBox:SetFocus() end
end
