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
        "• |cff26a6f2Offer|r tells the officers how many you will give. Then deposit the items in the Guild Bank: Vault Manager links the deposit to your offer.\n" ..
        "• Donation: you are credited with the full AH value. A paid need (e.g. 50% of AH) pays you that part in gold; the rest counts as your donation.\n" ..
        "• Item tooltips show when the guild needs an item. Notices can be turned off in Settings.\n\n" ..
        "|cffffaa00Officers|r\n" ..
        "• |cff26a6f2+ New Need|r: a fixed amount, or a stock level to keep in the bank (the need refills itself from the vault count).\n" ..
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
    row.info:SetWidth(500)
    row.info:SetJustifyH("LEFT")
    row.meta = row:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    row.meta:SetPoint("TOPLEFT", 10, -24)
    row.meta:SetWidth(500)
    row.meta:SetJustifyH("LEFT")
    row.btns = {}
    for i = 1, 3 do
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
    for i = 1, 3 do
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

    local list = Needs:GetSortedNeeds(needsPanel.showClosed)
    -- Needs I can help with first
    local haveCache = {}
    for _, n in ipairs(list) do haveCache[n.id] = { Needs:GetOwnCount(n.itemID) } end
    table.sort(list, function(a, b)
        local sa, sb = Needs:GetState(a) == "OPEN", Needs:GetState(b) == "OPEN"
        if sa ~= sb then return sa end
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

    for i, need in ipairs(list) do
        local state = Needs:GetState(need)
        local have, parts = haveCache[need.id][1] or 0, haveCache[need.id][2] or {}
        local remaining = Needs:GetRemaining(need)
        local row = AddRow(44, (i % 2 == 0) and THEME.rowEven or THEME.rowOdd)
        row.itemID = need.itemID

        local amountTxt
        if need.mode == "STOCK" then
            amountTxt = string.format("keep %d in the bank (has %d, |cffffd700%d short|r)", need.qty, Needs:GetBankCount(need.itemID), remaining)
        else
            amountTxt = string.format("%d wanted (|cffffd700%d left|r)", need.qty, remaining)
        end
        local stateTag = ""
        if state == "FILLED" then stateTag = " |cff44dd77[FILLED]|r"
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
            if need.status == "OPEN" then
                table.insert(defs, { label = "Close", width = 52, color = THEME.border, tip = "Stop asking for this item (it stays in the list as closed).",
                    action = function() Needs:CloseNeed(need.id) end })
            else
                table.insert(defs, { label = "Reopen", width = 56, color = THEME.border, action = function() Needs:ReopenNeed(need.id) end })
            end
        end
        if not myOffer and state == "OPEN" then
            table.insert(defs, 1, { label = "Offer", width = 56, color = THEME.green, enabled = have > 0,
                tip = have > 0 and "Tell the officers how many you will give." or "You do not have this item on your characters in this guild.",
                action = function()
                    local maxGive = math.min(have, remaining)
                    local line = string.format("You have %d, the guild needs %d. (%s)", have, remaining, pay)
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
                    table.insert(odefs, { label = "Pay", width = 48, color = THEME.green, tip = "Adds the payout to Requests: Withdraw the gold at the Guild Bank, then send it by mail or trade.", action = function() Needs:CreatePayout(o.id) end })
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

function UI:ShowNewNeed()
    if not VM:IsOfficer() then return end
    W, THEME = UI.W, UI.W.THEME
    if not newNeedFrame then
        local f = CreateFrame("Frame", "VaultManagerNewNeed", UIParent, "BackdropTemplate")
        newNeedFrame = f
        f:SetSize(400, 330)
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

        local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        title:SetPoint("TOPLEFT", 14, -12)
        title:SetText("|cffffd700New Guild Need|r")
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
        f.itemBox:SetScript("OnTextChanged", function() f:UpdatePreview() end)
        f.pickBtn = W.CreateModernButton(f, 60, 24, "Pick", THEME.accent)
        f.pickBtn:SetPoint("LEFT", f.itemBox, "RIGHT", 4, 0)
        W.AttachHelp(f.pickBtn, "Choose from the items in your bags and bank and in the Guild Bank. Type part of a name first to narrow the list.")
        f.pickBtn:SetScript("OnClick", function(selfBtn)
            local items = Needs:GetPickableItems(f.itemBox:GetText())
            local opts = {}
            for i, e in ipairs(items) do
                if i > 18 then break end
                table.insert(opts, { key = e.id, label = e.have > 0 and string.format("%s (%d)", e.name, e.have) or e.name })
            end
            if #opts == 0 then
                VM:Print("No matching items in your bags, bank or the Guild Bank. Open your bank once so Vault Manager can see it.")
                return
            end
            UI:OpenChoiceMenu(selfBtn, opts, nil, function(id)
                f.itemBox:SetText(tostring(id))
                f.itemBox:ClearFocus()
                f:UpdatePreview()
            end)
        end)
        y = y - 26
        f.itemIcon = f:CreateTexture(nil, "OVERLAY")
        f.itemIcon:SetSize(16, 16)
        f.itemIcon:SetPoint("TOPLEFT", 110, y + 1)
        f.itemIcon:Hide()
        f.itemHint = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        f.itemHint:SetPoint("TOPLEFT", 130, y)
        f.itemHint:SetWidth(250)
        f.itemHint:SetJustifyH("LEFT")
        y = y - 20

        local function Dropdown(text, width, options, field)
            Lbl(text)
            local dd = W.CreateModernDropdown(f, width, 24)
            dd:SetPoint("TOPLEFT", 110, y)
            dd:SetScript("OnClick", function(selfBtn)
                UI:OpenChoiceMenu(selfBtn, options, f.values[field], function(key)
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
            local need, err = Needs:CreateNeed({
                itemID = itemID, qty = tonumber(f.qtyBox:GetText()), mode = v.mode,
                payMode = v.payMode, payValue = payValue, category = v.category, priority = v.priority,
                expiresAt = days > 0 and (time() + days * 86400) or 0, note = f.noteBox:GetText(),
            })
            if err then
                VM:Print("|cffff4444" .. err .. "|r")
            elseif need then
                VM:Print(string.format("Guild need added: %s.", Needs:GetItemLabel(need)))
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
                if name then
                    self.itemHint:SetText(string.format("|cff44dd77%s|r - %d in the Guild Bank now", name, inBank))
                else
                    self.itemHint:SetText(string.format("|cffffcc33Loading item %d...|r (if it stays like this, check the item ID)", id))
                end
            else
                self.itemIcon:Hide()
                self.itemHint:SetText("Shift-click, drag or Pick an item, or type its name or item ID.")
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
    f.values = { mode = "COUNT", payMode = "DONATION", category = "MEMBER", priority = 2, expires = 0 }
    f.itemBox:SetText("")
    f.qtyBox:SetText("")
    f.payBox:SetText("50")
    f.noteBox:SetText("")
    f:UpdatePreview()
    f:Show()
    f.itemBox:SetFocus()
end
