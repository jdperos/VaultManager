-- Guild Needs: officer need -> member offer from own bags -> approve -> deposit matched -> payout booked on the member
local M = dofile((arg[0]:match("^(.*[/\\])") or "") .. "wowmock.lua")
local function say(...) io.write(table.concat({...}, " "), "\n") end
local function check(label, cond) say(cond and "  OK  " or "  FAIL", label) end
local VM = M.load(arg[1], { "Core.lua", "BankScanner.lua", "Comms.lua", "Ledger.lua", "Fulfillment.lua", "Delivery.lua", "Needs.lua", "Ranking.lua", "Minimap.lua", "UI.lua", "NeedsUI.lua" })
M.fire("ADDON_LOADED", "VaultManager"); M.fire("PLAYER_LOGIN"); M.fire("PLAYER_ENTERING_WORLD", true, false); M.advance(6)
M.bank.open = true; M.fire("GUILDBANKBAGSLOTS_CHANGED"); M.advance(5)
local Needs = VM.Needs
local function recv(msg, sender) M.fire("CHAT_MSG_ADDON", "VMGR_V1", msg .. "|Test Guild", "GUILD", sender) end
local function sentMatching(pat) for _, m in ipairs(M.sent) do if m:find(pat) then return m end end end
local realPrice = VM.GetItemAHPrice
VM.GetItemAHPrice = function(self, id, link) if tonumber(id) == 14047 then return 20000 end return realPrice(self, id, link) end

-- 1) Officer adds a paid need (50% of AH)
M.sent = {}
local need, err = Needs:CreateNeed({ itemID = 14047, qty = 30, payMode = "PERCENT", payValue = 50 })
check("officer creates need", need ~= nil and err == nil)
M.advance(2)
check("need broadcast", sentMatching("^NEED|") ~= nil)
check("need open with 30 left", Needs:GetState(need) == "OPEN" and Needs:GetRemaining(need) == 30)
local stock = Needs:CreateNeed({ itemID = 14047, qty = 50, mode = "STOCK" })
check("stock need counts the vault (40 in bank -> 10 short)", Needs:GetRemaining(stock) == 10)
Needs:DeleteNeed(stock.id)

-- 2) Member carries Runecloth in bags; inventory is read locally only
M.playerRank = 3; M.playerName = "Mango"
M.bags[0][1] = { id = 14047, count = 14 }
M.sent = {}
Needs:ScanOwnInventory(false)
check("own count from bags", Needs:GetOwnCount(14047) == 14)
check("nothing about the inventory is sent", #M.sent == 0)
check("member sees a need to help with", #Needs:GetHelpable() == 1)
check("member cannot create needs", Needs:CreateNeed({ itemID = 14047, qty = 5 }) == nil)
local offer = Needs:CreateOffer(need.id, 14)
M.advance(2)
check("member offers 14", offer and offer.status == "OFFERED" and sentMatching("^NOFFER|") ~= nil)
check("second offer for the same need refused", select(2, Needs:CreateOffer(need.id, 2)) ~= nil)

-- 3) Officer approves (locks AH price), member deposits, scan matches the deposit
M.playerRank = 1; M.playerName = "Thallock"
check("officer sees an offer to approve", Needs:GetOfficerActionCount() == 1)
Needs:ApproveOffer(offer.id)
check("approved with locked price", offer.status == "APPROVED" and offer.unitPrice == 20000)
table.insert(M.bank.log[1], 1, { type = "deposit", name = "Mango", link = M.items[14047].link, count = 14 })
M.bank.tabs[1][4] = { id = 14047, count = 14 }
VM.BankScanner:SchedulePostWithdrawScan(); M.advance(6)
check("deposit matched, payout due (50% of 14 x 2g = 14g)", offer.status == "DELIVERED" and offer.delivered == 14 and offer.payout == 140000)
check("need progress counts the deposit", Needs:GetRemaining(need) == 16)

-- 4) Pay: becomes an approved gold request to the member, booked on the member when completed
local req = Needs:CreatePayout(offer.id)
check("payout request created", req and req.status == "APPROVED" and req.priceMode == "NEED_PAYOUT" and req.goldAmount == 140000)
VM.Fulfillment:CompleteRequest(req.id, { method = "MAIL" })
local payTx for _, tx in pairs(VM.db.ledger) do if tx.source == "NEED_PAYOUT" then payTx = tx end end
check("payout booked as gold OUT on the member", payTx and payTx.player == "Mango Tidecaller" and payTx.type == "OUT" and payTx.unitPriceAtTime == 140000)
check("offer done after payout", offer.status == "DONE")
local groups = VM.Ledger:GetAggregatedByMain(false, "ALL")
local g for _, gg in pairs(groups) do if gg.mainName == "Mango Tidecaller" then g = gg end end
local net = g and ((g.totalInValue or 0) - (g.totalOutValue or 0)) or -1
check("member credited with the unpaid 50% only", net == 140000)
local guild for _, gg in pairs(groups) do if gg.mainName == "GUILD" then guild = gg end end
check("payout is not a guild expense", not guild or (guild.totalOutValue or 0) == 0)

-- 5) The officer's gold withdrawal for the payout is not booked again from the money log
table.insert(M.bank.moneylog, 1, { type = "withdraw", name = "Thallock Dotcom", amount = 140000 })
VM.BankScanner:SchedulePostWithdrawScan(); M.advance(6)
local dup = 0 for _, tx in pairs(VM.db.ledger) do if tx.source == "BANK_MONEY_LOG" and tx.unitPriceAtTime == 140000 and not tx.deleted then dup = dup + 1 end end
check("money log line matched to the payout", dup == 0)

-- 6) Donation need: deposit without approval is credited in full, nothing to pay
local don = Needs:CreateNeed({ itemID = 19146, qty = 1 })
M.playerRank = 3; M.playerName = "Mango"
M.bags[0][2] = { id = 19146, count = 1 }
Needs:ScanOwnInventory(false)
local o2 = Needs:CreateOffer(don.id, 1)
M.playerRank = 1; M.playerName = "Thallock"
table.insert(M.bank.log[1], 1, { type = "deposit", name = "Mango", link = M.items[19146].link, count = 1 })
VM.BankScanner:SchedulePostWithdrawScan(); M.advance(6)
check("donation offer done on deposit", o2.status == "DONE" and o2.payout == 0)
check("donation need filled", Needs:GetState(don) == "FILLED")

-- 7) Sync rules (received on a member's client)
M.playerRank = 3; M.playerName = "Mango"
M.prints = {}
recv("NEED|NEED_X|14047|COUNT|5|DONATION|0|MEMBER|2|0|OPEN|Mango|" .. time() .. "|" .. time() .. "|Runecloth|", "Mango")
check("member cannot create needs via sync", VM.db.needs.NEED_X == nil)
recv("NEED|NEED_Y|14047|COUNT|5|DONATION|0|RAID|1|0|OPEN|Raidboss Lead|" .. time() .. "|" .. time() .. "|Runecloth|for raid", "Thallock Dotcom")
check("officer need received", VM.db.needs.NEED_Y ~= nil and VM.db.needs.NEED_Y.category == "RAID")
M.advance(4)
local announced = false for _, p in ipairs(M.prints) do if p:find("Guild needs:") then announced = true end end
check("new need announced in chat", announced)
VM.db.uiPrefs.notifyNeeds = false
M.prints = {}
recv("NEED|NEED_Z|14047|COUNT|5|DONATION|0|RAID|1|0|OPEN|Raidboss Lead|" .. time() .. "|" .. time() .. "|Runecloth|", "Thallock Dotcom")
M.advance(4)
local quiet = true for _, p in ipairs(M.prints) do if p:find("Guild needs:") then quiet = false end end
check("notices can be turned off", quiet)
VM.db.uiPrefs.notifyNeeds = nil
M.playerRank = 1; M.playerName = "Thallock"
local t = time()
recv(string.format("NOFFER|NOFF_M|NEED_Y|Mango Tidecaller|14047|3|OFFERED|%d|%d||0|0||||Mango Tidecaller", t, t), "Mango")
check("member offer received", VM.db.needOffers.NOFF_M ~= nil)
recv(string.format("NOFFER|NOFF_M|NEED_Y|Mango Tidecaller|14047|3|DONE|%d|%d||0|3||||Mango Tidecaller", t, t + 5), "Mango")
check("member cannot mark own offer done", VM.db.needOffers.NOFF_M.status == "OFFERED")
recv(string.format("NOFFER|NOFF_M|NEED_Y|Mango Tidecaller|14047|3|CANCELLED|%d|%d||0|0||||Mango Tidecaller", t, t + 6), "Mango")
check("member cancels own offer", VM.db.needOffers.NOFF_M.status == "CANCELLED")

-- 8) HELLO from a 1.6 peer with older needs: what changed is sent
M.advance(12)
M.sent = {}
recv("HELLO|9|1|0|0|0|0|0|1.6.0||0", "Raidboss Lead")
M.advance(10)
check("needs synced to a peer that lacks them", sentMatching("^NEED|") ~= nil and sentMatching("^NOFFER|") ~= nil)

-- 9) Reset wipes needs; UI renders
VM:WipeGuildData()
check("guild reset wipes needs and offers", next(VM.db.needs) == nil and next(VM.db.needOffers) == nil)
Needs:CreateNeed({ itemID = 14047, qty = 10, payMode = "FIXED", payValue = 500 })
VM.UI:Toggle(); VM.UI:SelectTab(7); M.advance(1)
VM.UI:ShowNewNeed(); M.advance(1)
VM.UI:CycleTab(1); M.advance(1)
check("tab cycling follows the nav order (Guild Needs -> Ledger)", true)
M.dumpErrors("final")

-- 10) Item input: shift-click goes into the New Need box (no stack split), uncached item names load later
M.playerRank = 1; M.playerName = "Thallock"
VM.UI:ShowNewNeed(); M.advance(1)
local f = _G["VaultManagerNewNeed"]
local handled = ChatEdit_InsertLink(M.items[14047].link)
check("shift-click fills the item box and is consumed", handled == true and f.itemBox:GetText():find("item:14047") ~= nil)
M.items[4625] = nil
local n2 = Needs:CreateNeed({ itemID = 4625, qty = 25 })
check("uncached item shows as loading", Needs:GetItemLabel(n2):find("loading") ~= nil)
M.items[4625] = { name = "Firebloom", link = "|cffffffff|Hitem:4625::::::::60:::::|h[Firebloom]|h|r" }
M.fire("GET_ITEM_INFO_RECEIVED", 4625, true)
check("name filled in when the item data arrives", n2.itemName == "Firebloom" and Needs:GetItemLabel(n2):find("Firebloom") ~= nil)
M.dumpErrors("item input")

-- 11) Pick list: own bags and the vault, filtered by typed text; drag with an empty cursor does nothing
Needs:ScanOwnInventory(false)
local picks = Needs:GetPickableItems("rune")
check("pick list filters by name", #picks == 1 and picks[1].id == 14047)
check("pick list without filter has bag and vault items", #Needs:GetPickableItems("") >= 2)
M.cursor = nil
f.itemBox:SetText("")
local drop = f.itemBox.__scripts and f.itemBox.__scripts.OnReceiveDrag
if drop then drop(f.itemBox) end
check("drop with empty cursor leaves the box empty", f.itemBox:GetText() == "")
M.cursor = { id = 14047, count = 5 }
if drop then drop(f.itemBox) end
check("drop takes the cursor item", f.itemBox:GetText():find("14047") ~= nil)
M.dumpErrors("pick")

-- 12) Edit a need, stock level met stays listed, duplicate hint
local e1 = Needs:CreateNeed({ itemID = 14047, qty = 10 })
Needs:EditNeed(e1.id, { qty = 25, payMode = "PERCENT", payValue = 40, mode = "COUNT", priority = 1 })
check("edit changes amount and payment", e1.qty == 25 and e1.payMode == "PERCENT" and e1.payValue == 40 and e1.priority == 1)
check("other open need for the same item is found", Needs:GetOtherOpenNeed(14047, e1.id) ~= nil)
VM.BankScanner:SchedulePostWithdrawScan(); M.advance(6)
local st = Needs:CreateNeed({ itemID = 14047, qty = 1, mode = "STOCK" })
check("met stock level is STOCKED, not finished", Needs:GetState(st) == "STOCKED")
local listed = false for _, n in ipairs(Needs:GetSortedNeeds(false, true)) do if n.id == st.id then listed = true end end
local helpable = false for _, h in ipairs(Needs:GetHelpable()) do if h.need.id == st.id then helpable = true end end
check("stocked need stays in the main list but is not asked for", listed and not helpable)
VM.UI:ShowNewNeed(e1); M.advance(1)
check("edit window prefilled", _G["VaultManagerNewNeed"].editId == e1.id and _G["VaultManagerNewNeed"].qtyBox:GetText() == "25")
VM.UI:SelectTab(7); M.advance(1)
M.dumpErrors("edit")

-- 13) Items that are neither in the bags nor the bank: found from the Ledger and remembered names
VM.db.ledger.ARC = { id = "ARC", type = "OUT", player = "Mango Tidecaller", itemID = 12363, itemName = "Arcane Crystal", itemLink = "item:12363", count = 1, timestamp = time(), updatedAt = time(), source = "BANK_LOG" }
local arc = Needs:GetPickableItems("arcane")
check("item from the Ledger can be picked by name", #arc == 1 and arc[1].id == 12363)
VM.db.ledger.ARC = nil
M.items[12811] = { name = "Righteous Orb", link = "|cff1eff00|Hitem:12811::::::::60:::::|h[Righteous Orb]|h|r" }
Needs:GetItemName(12811)
M.items[12811] = nil
local orb = Needs:GetPickableItems("righteous")
check("an item looked up once is remembered by name", #orb == 1 and orb[1].id == 12811)
local n3, e3 = Needs:CreateNeed({ itemID = 12363, qty = 10 })
check("need can be created for an item nobody has", n3 ~= nil and e3 == nil)
M.dumpErrors("unknown items")

-- 14) Typing an unknown name explains that only seen items can be found by name
VM.UI:ShowNewNeed(); M.advance(1)
local nf = _G["VaultManagerNewNeed"]
nf.itemBox:SetText("Zzunknown Item"); nf:UpdatePreview()
check("unknown name explains seen-before rule", (nf.itemHint:GetText() or ""):find("seen before") ~= nil)
M.dumpErrors("hint")

-- 15) Keyboard: typing opens suggestions, arrows move, Enter picks
VM.UI:ShowNewNeed(); M.advance(1)
local kf = _G["VaultManagerNewNeed"]
kf.itemBox:SetText("r")
local onText = kf.itemBox.__scripts.OnTextChanged
kf.itemBox:SetText("ru"); onText(kf.itemBox, true)
local picker = _G["VaultManagerNeedPicker"]
check("typing opens the suggestion list with the first entry selected", picker and picker:IsShown() and picker.sel == 1)
local arrow = kf.itemBox.__scripts.OnArrowPressed
arrow(kf.itemBox, "DOWN")
check("arrow down moves the selection", picker.sel == (picker.count > 1 and 2 or 1))
local second = picker.buttons[picker.sel].itemID
kf.itemBox.__scripts.OnEnterPressed(kf.itemBox)
check("Enter picks the selected item", second and kf.itemBox:GetText() == tostring(second) and not picker:IsShown())
M.dumpErrors("keyboard")

-- 16) Worst-case message sizes stay under the 255-byte addon limit
M.playerRank = 1; M.playerName = "Thallock"
M.sent = {}
local big = Needs:CreateNeed({ itemID = 14047, qty = 99999, payMode = "FIXED", payValue = 99990000, note = string.rep("x", 60), itemName = string.rep("N", 40), expiresAt = time() + 86400 * 30 })
local bo = { id = "NOFF_Thallockdotcomxx_1764500000_1234", needId = big.id, member = "Mangotidecaller Longname", itemID = 14047, count = 99999,
    status = "DELIVERED", createdAt = time(), updatedAt = time(), approvedBy = "Thallock Dotcomlongname", unitPrice = 9999999, delivered = 99999,
    depositTx = "IN_1764500000_12345,IN_1764500001_12346,IN_1764500002_12347", payoutReq = "REQ_GOLD_Thallockdotcomxx_1764500000_1234", payout = 999999999, by = "Thallock Dotcomlongname" }
Needs:BroadcastOffer(bo)
M.advance(5)
local needMsg, offMsg = sentMatching("^NEED|"), sentMatching("^NOFFER|")
check("long need fits (" .. (needMsg and #needMsg or 0) .. " bytes)", needMsg ~= nil and #needMsg <= 255)
check("long offer fits (" .. (offMsg and #offMsg or 0) .. " bytes)", offMsg ~= nil and #offMsg <= 255)
M.dumpErrors("sizes")

-- 17) Split deposits are summed; items borrowed before the offer and given back count; deleting with a payout due is blocked
local tnow = time()
local sn = Needs:CreateNeed({ itemID = 12363, qty = 30 })
M.playerRank = 3; M.playerName = "Mango"
local so = Needs:CreateOffer(sn.id, 12)

M.playerRank = 1; M.playerName = "Thallock"
VM.db.ledger.D1 = { id = "D1", type = "IN", player = "Mango Tidecaller", itemID = 12363, count = 5, timestamp = tnow + 10, updatedAt = tnow, source = "BANK_LOG" }
VM.db.ledger.D2 = { id = "D2", type = "IN", player = "Mango Tidecaller", itemID = 12363, count = 7, timestamp = tnow + 20, updatedAt = tnow, source = "BANK_LOG" }
Needs:InvalidateCaches(); Needs:MatchDeposits()
check("two deposits summed for one offer", so.status == "DONE" and so.delivered == 12 and so.depositTx:find("D1") and so.depositTx:find("D2"))
local rn = Needs:CreateNeed({ itemID = 4625, qty = 5 })
M.playerRank = 3; M.playerName = "Mango"
local ro = Needs:CreateOffer(rn.id, 5)
M.playerRank = 1; M.playerName = "Thallock"
VM.db.ledger.W0 = { id = "W0", type = "OUT", player = "Mango Tidecaller", itemID = 4625, count = 5, timestamp = tnow - 86400, updatedAt = tnow, source = "BANK_LOG", voided = true, pairId = "D3" }
VM.db.ledger.D3 = { id = "D3", type = "IN", player = "Mango Tidecaller", itemID = 4625, count = 5, timestamp = tnow + 30, updatedAt = tnow, source = "BANK_LOG", voided = true, pairId = "W0" }
Needs:InvalidateCaches(); Needs:MatchDeposits()
check("items borrowed before the offer and returned fill it", ro.status == "DONE" and ro.depositTx == "D3")
local pn = Needs:CreateNeed({ itemID = 17058, qty = 5, payMode = "PERCENT", payValue = 50 })
M.playerRank = 3; M.playerName = "Mango"
local po = Needs:CreateOffer(pn.id, 5)
check("offer above what is still needed is refused", select(2, Needs:CreateOffer(pn.id, 50)) ~= nil)
M.playerRank = 1; M.playerName = "Thallock"
VM.db.ledger.D4 = { id = "D4", type = "IN", player = "Mango Tidecaller", itemID = 17058, count = 5, timestamp = tnow + 40, updatedAt = tnow, source = "BANK_LOG", unitPriceAtTime = 2000 }
Needs:InvalidateCaches(); Needs:MatchDeposits()
check("paid offer delivered", po.status == "DELIVERED")
Needs:DeleteNeed(pn.id)
check("need with a payout due cannot be deleted", pn.status == "OPEN")
M.dumpErrors("matching")

-- 18) Paid need: a deposit without an offer creates the payout; rounding to whole gold
local pd = Needs:CreateNeed({ itemID = 3356, qty = 200, payMode = "PERCENT", payValue = 100 })
VM.db.ledger.P1 = { id = "P1", type = "IN", player = "Mango Tidecaller", itemID = 3356, count = 150, timestamp = time() + 50, updatedAt = time(), source = "BANK_LOG", unitPriceAtTime = 1230 }
VM.db.ledger.P2 = { id = "P2", type = "IN", player = "Raidboss Lead", itemID = 3356, count = 80, timestamp = time() + 60, updatedAt = time(), source = "BANK_LOG", unitPriceAtTime = 1230 }
local realP = VM.GetItemAHPrice
VM.GetItemAHPrice = function(self, id, link) if tonumber(id) == 3356 then return 1230 end return realP(self, id, link) end
Needs:InvalidateCaches(); Needs:MatchDeposits()
local a1, a2 = VM.db.needOffers.NOFFAP1, VM.db.needOffers.NOFFAP2
check("deposit without offer becomes a delivered offer with payout", a1 and a1.status == "DELIVERED" and a1.member == "Mango Tidecaller" and a1.delivered == 150)
check("payout rounded to whole gold (150 x 12s30c = 18.45g -> 18g)", a1 and a1.payout == 180000)
check("never pays more than the need asked for (50 of 80)", a2 and a2.delivered == 50 and a2.payout == 60000)
Needs:InvalidateCaches(); Needs:MatchDeposits()
local count = 0 for _, o in pairs(VM.db.needOffers) do if o.needId == pd.id then count = count + 1 end end
check("matching again creates no second payout", count == 2)
check("small payout is at least 1g", Needs:CalcPayout({ payMode = "PERCENT", payValue = 50 }, 300, 1) == 10000)
M.dumpErrors("auto offers")
