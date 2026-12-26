local myname, ns = ...

ns.CLASSIC = WOW_PROJECT_ID ~= WOW_PROJECT_MAINLINE

local core = LibStub("AceAddon-3.0"):NewAddon(myname, "AceEvent-3.0", "AceBucket-3.0")
_G.DropTheCheapestThing = core

local debugf = tekDebug and tekDebug:GetFrame(myname)
local function Debug(...) if debugf then debugf:AddMessage(string.join(", ", tostringall(...))) end end
core.Debug = Debug

local db, iterate_bags, slot_sorter, copper_to_pretty_money, encode_bagslot,
	decode_bagslot, pretty_bagslot_name, drop_bagslot, add_junk_to_tooltip,
	link_to_id, item_value, item_value_bagslot, GetConsideredItemInfo, verify_slot_contents,
	GetAppearanceAndSource, CanLearnAppearance, HasAppearance, CanTransmogItem, request_refresh

-- compat:
local PickupContainerItem = _G.PickupContainerItem or C_Container.PickupContainerItem
local UseContainerItem = _G.UseContainerItem or C_Container.UseContainerItem
local GetContainerNumSlots = _G.GetContainerNumSlots or C_Container.GetContainerNumSlots
local GetContainerItemLink = _G.GetContainerItemLink or C_Container.GetContainerItemLink
local GetContainerItemInfo = _G.GetContainerItemInfo or function(...)
	local info = C_Container.GetContainerItemInfo(...)
	if info then
		return info.iconFileID, info.stackCount, info.isLocked, info.quality, info.isReadable, info.hasLoot, info.hyperlink, info.isFiltered, info.hasNoValue, info.itemID, info.isBound
	end
end
local NUM_REAGENTBAG_SLOTS = _G.NUM_REAGENTBAG_SLOTS or 0

local function PlayerHasTransmogByItemInfo(itemLinkOrID)
	-- Cata classic is specifically missing C_TransmogCollection.PlayerHasTransmogByItemInfo
	if C_TransmogCollection.PlayerHasTransmogByItemInfo then
		return C_TransmogCollection.PlayerHasTransmogByItemInfo(itemLinkOrID)
	end
	local itemID = C_Item.GetItemInfoInstant(itemLinkOrID)
	if itemID then
		-- this is a bit worse, because of items with varying appearances based on the link-details
		-- but because this path should only be hit in classic, we should be fine
		return C_TransmogCollection.PlayerHasTransmog(itemID)
	end
end

local drop_slots = {}
local sell_slots = {}
local slot_contents = {}
local slot_counts = {}
local slot_stacksizes = {}
local slot_values = {}
local slot_weightedvalues = {}
local slot_valuesources = {}
local item_location
local slot_soulbound = setmetatable({}, {__index = function(self, bagslot)
	local bag, slot = decode_bagslot(bagslot)
	if not item_location then
		item_location = ItemLocation:CreateEmpty()
	end
	item_location:SetBagAndSlot(bag, slot)
	local is_soulbound = C_Item.IsBound(item_location)
	self[bagslot] = is_soulbound
	return is_soulbound
end,})
local pending_items = {}
local listening_item_info = false

core.drop_slots = drop_slots
core.sell_slots = sell_slots
core.slot_contents = slot_contents
core.slot_counts = slot_counts
core.slot_stacksizes = slot_stacksizes
core.slot_values = slot_values
core.slot_weightedvalues = slot_weightedvalues
core.slot_valuesources = slot_valuesources

core.events = LibStub("CallbackHandler-1.0"):New(core)

function core:OnInitialize()
	db = LibStub("AceDB-3.0"):New("DropTheCheapestThingDB", {
		profile = {
			threshold = 0, -- items above this quality won't even be considered
			sell_threshold = 0,
			always_consider = {},
			never_consider = {},
			auction = false,
			auction_threshold = 1,
			full_stacks = false,
			valueless = false,
			soulbound = false,
			appearance = false, -- consider unknown appearances?
			mark_in_bags = true, -- show junk in bags?
			low = {
				food = false,
				scroll = false,
				potion = false,
				bandage = false,
			}
		},
	}, DEFAULT)
	self.db = db
	self:RegisterBucketEvent("BAG_UPDATE_DELAYED", 1)
	self:RegisterEvent("MERCHANT_SHOW")
	self:RegisterEvent("MERCHANT_CLOSED")
end

function core:OnDisable()
	listening_item_info = false
end

function core:OnEnable()
	self:BAG_UPDATE_DELAYED()
	if MerchantFrame:IsVisible() then
		self:MERCHANT_SHOW()
	end
end

function core:MERCHANT_SHOW()
	Debug("MERCHANT_SHOW")
	self.at_merchant = true
	self.events:Fire("Merchant_Open")
end

function core:MERCHANT_CLOSED()
	Debug("MERCHANT_CLOSED")
	self.at_merchant = nil
	self.events:Fire("Merchant_Close")
end

-- returns: price, source, vendorable
function item_value(link, force_vendor, vendor)
	if vendor == nil then
		vendor = select(11, C_Item.GetItemInfo(link)) or 0
	end
	if db.profile.auction and GetAuctionBuyout and not force_vendor then
		local auction = GetAuctionBuyout(link) or 0
		if auction > vendor then
			return auction, 'auction', vendor > 0
		end
	end
	return vendor, 'vendor', vendor > 0
end
core.item_value = item_value

function item_value_bagslot(bagslot, force_vendor)
	return item_value(slot_contents[bagslot], force_vendor)
end
core.item_value_bagslot = item_value_bagslot

local player_level
function core:BAG_UPDATE_DELAYED()
	table.wipe(drop_slots)
	table.wipe(sell_slots)
	table.wipe(slot_contents)
	table.wipe(slot_counts)
	table.wipe(slot_stacksizes)
	table.wipe(slot_values)
	table.wipe(slot_weightedvalues)
	table.wipe(slot_valuesources)
	table.wipe(slot_soulbound)
	table.wipe(pending_items)

	local total, total_sell, total_drop = 0, 0, 0
	player_level = UnitLevel('player')

	for bag = 0, NUM_BAG_SLOTS + NUM_REAGENTBAG_SLOTS do
		for slot = 1, GetContainerNumSlots(bag) do
			local itemid, link, count, stacksize, quality, value, source, forced, sellable = GetConsideredItemInfo(bag, slot)
			if itemid then
				local bagslot = encode_bagslot(bag, slot)
				slot_contents[bagslot] = link
				slot_counts[bagslot] = count
				slot_stacksizes[bagslot] = stacksize
				slot_values[bagslot] = value * count
				slot_weightedvalues[bagslot] = db.profile.full_stacks and (value * stacksize) or (value * count)
				slot_valuesources[bagslot] = source
				if forced or quality <= db.profile.threshold then
					total_drop = total_drop + slot_values[bagslot]
					table.insert(drop_slots, bagslot)
				end
				if (forced or quality <= db.profile.sell_threshold) and sellable then
					total_sell = total_sell + slot_values[bagslot]
					table.insert(sell_slots, bagslot)
				end
				total = total + slot_values[bagslot]
			end
		end
	end

	if next(pending_items) then
		if not listening_item_info then
			self:RegisterEvent("GET_ITEM_INFO_RECEIVED")
			listening_item_info = true
		end
	elseif listening_item_info then
		self:UnregisterEvent("GET_ITEM_INFO_RECEIVED")
		listening_item_info = false
	end

	table.sort(drop_slots, slot_sorter)
	table.sort(sell_slots, slot_sorter)
	Debug("Junk updated", #drop_slots, #sell_slots, total_drop, total_sell, total)
	self.events:Fire("Junk_Update", #drop_slots, #sell_slots, total_drop, total_sell, total)
end

function core:GET_ITEM_INFO_RECEIVED(event, itemid, success)
	if not pending_items[itemid] then return end
	pending_items[itemid] = nil
	if not next(pending_items) and listening_item_info then
		self:UnregisterEvent("GET_ITEM_INFO_RECEIVED")
		listening_item_info = false
	end
	if success ~= false then
		request_refresh()
	end
end

-- The rest is utility functions used above:

-- hardcoded things
local never_consider = {
	[40110] = true, -- Haunted Memento
	[183616] = true, -- Accursed Keepsake
}
if WOW_PROJECT_ID == WOW_PROJECT_MAINLINE then
	-- The nine greys a Shadowlands vendor takes in exchange for the three
	-- Baubleworm pets. They look exactly like junk, and selling one costs you
	-- the pet.
	never_consider[36812] = true -- Ground Gear (Ruby Baubleworm)
	never_consider[62072] = true -- Robble's Wobbly Staff (Ruby Baubleworm)
	never_consider[67410] = true -- Very Unlucky Rock (Ruby Baubleworm)
	never_consider[11406] = true -- Rotting Bear Carcass (Topaz Baubleworm)
	never_consider[11944] = true -- Dark Iron Baby Booties (Topaz Baubleworm)
	never_consider[25402] = true -- The Stoppable Force (Topaz Baubleworm)
	never_consider[3300] = true -- Rabbit's Foot (Turquoise Baubleworm)
	never_consider[3670] = true -- Large Slimy Bone (Turquoise Baubleworm)
	never_consider[6150] = true -- A Frayed Knot (Turquoise Baubleworm)
end

local POTIONTYPES = {
	[Enum.ItemConsumableSubclass.Potion] = true,
	[Enum.ItemConsumableSubclass.Elixir] = true,
	[Enum.ItemConsumableSubclass.Flasksphials] = true,
}
-- Draught only exists on retail; a nil table key would error
if Enum.ItemConsumableSubclass.Draught then
	POTIONTYPES[Enum.ItemConsumableSubclass.Draught] = true
end
local filters = {
	-- Never consider
	function(bag, slot, itemid)
		if db.profile.never_consider[itemid] or never_consider[itemid] then
			return false
		end
	end,
	-- Always consider
	function(bag, slot, itemid)
		if db.profile.always_consider[itemid] then
			return true
		end
	end,
	-- Low level consumables
	function(bag, slot, itemid, quality, level, class, subclass)
		if class ~= Enum.ItemClass.Consumable or level == 0 or (player_level - level) <= 10 then
			return
		end
		if slot_soulbound[encode_bagslot(bag, slot)] then
			-- ignore consumables if they're soulbound, regardless of the soulbinding setting
			-- (mostly because of things like Oralius' Whispering Crystal, which is a bound blue reusable "consumable")
			return
		end
		if subclass == Enum.ItemConsumableSubclass.Fooddrink and db.profile.low.food then
			return true
		end
		if POTIONTYPES[subclass] and db.profile.low.potion then
			return true
		end
		if subclass == Enum.ItemConsumableSubclass.Bandage and db.profile.low.bandage then
			return true
		end
		-- Scrolls are lumped into "Other" now...
		if (subclass == Enum.ItemConsumableSubclass.Other or subclass == Enum.ItemConsumableSubclass.Scroll) and db.profile.low.scroll then
			return true
		end
	end,
	-- Quality
	function(bag, slot, itemid, quality, level, class)
		if quality > db.profile.threshold and quality > db.profile.sell_threshold then
			return false
		end
	end,
	-- Bound?
	function(bag, slot, itemid, quality)
		if db.profile.soulbound or quality == 0 then
			-- don't care!
			return
		end
		if slot_soulbound[encode_bagslot(bag, slot)] then
			return false
		end
	end,
	-- Appearance known?
	function(bag, slot)
		if db.profile.appearance or not _G.C_TransmogCollection then
			return
		end
		local link = GetContainerItemLink(bag, slot)
		if link then
			-- print(link, CanLearnAppearance(link), GetAppearanceAndSource(link), HasAppearance(link))
			if CanLearnAppearance(link) and GetAppearanceAndSource(link) and not HasAppearance(link) then
				return false
			end
		end
	end,
}

function GetConsideredItemInfo(bag, slot)
	-- this tells us whether or not the item in this slot could possibly be a candidate for dropping/selling
	local link = GetContainerItemLink(bag, slot)
	if not link then return end -- empty slot!

	-- name, link, quality, ilvl, required level, classstring, subclassstring, stacksize, equipslot, texture, value, class, subclass, bindType
	local _, _, quality, ilvl, reqLevel, _, _, stacksize, _, _, vendor, class, subclass, bindType = C_Item.GetItemInfo(link)
	local itemid = link_to_id(link)
	if not quality then
		if itemid then
			pending_items[itemid] = true
		end
		return -- if we don't know the quality now, something weird is going on
	end
	if not itemid then return end

	-- We outright shouldn't be trying to drop quest items
	if bindType == Enum.ItemBind.Quest then
		return
	end

	local action
	for _, filter in ipairs(filters) do
		action = filter(bag, slot, itemid, quality, max(ilvl, reqLevel), class, subclass)
		if action == false then
			return
		end
		if action == true then
			break
		end
	end

	local value, source, sellable = item_value(link, quality < db.profile.auction_threshold or slot_soulbound[encode_bagslot(bag, slot)], vendor or 0)
	if (not value) or value == 0 then
		if db.profile.valueless or action then
			-- forced things should _always_ go through, otherwise it depends on the valueless setting
			value = 0
		else
			return
		end
	end

	local count
	local info = C_Container.GetContainerItemInfo(bag, slot)
	if info then
		sellable = sellable and not info.hasNoValue
		count = info.stackCount
	else
		count = select(2, GetContainerItemInfo(bag, slot))
	end

	return itemid, link, count, stacksize, quality, value, source, action, sellable
end

do
	local brokenItems = {
		-- itemid : {appearanceid, sourceid}
		[253520] = {21670, 298859}, -- Enclave Aspirant's Hatchet
		[153267] = {21670, 90806}, -- Enclave Aspirant's Hatchet
		[153268] = {25124, 90807}, -- Enclave Aspirant's Axe
		[153316] = {25123, 90885}, -- Praetor's Ornamental Edge
	}
	function GetAppearanceAndSource(itemLinkOrID)
		local itemID = C_Item.GetItemInfoInstant(itemLinkOrID)
		if not itemID then return end
		local appearanceID, sourceID = C_TransmogCollection.GetItemInfo(itemLinkOrID)
		if not appearanceID then
			-- sometimes the link won't actually give us an appearance, but itemID will
			-- e.g. mythic Drape of Iron Sutures from Shadowmoon Burial Grounds
			appearanceID, sourceID = C_TransmogCollection.GetItemInfo(itemID)
		end
		if not appearanceID and brokenItems[itemID] then
			-- ...and there's a few that just need to be hardcoded
			appearanceID, sourceID = unpack(brokenItems[itemID])
		end
		return appearanceID, sourceID
	end
	function CanTransmogItem(itemLink)
		local itemID = C_Item.GetItemInfoInstant(itemLink)
		if itemID then
			if C_Transmog.CanTransmogItem then
				local canBeChanged, noChangeReason, canBeSource, noSourceReason = C_Transmog.CanTransmogItem(itemID)
				return canBeSource, noSourceReason
			else
				-- Midnight
				local appearanceID, sourceID = C_TransmogCollection.GetItemInfo(itemLink)
				if sourceID then
					local info = C_TransmogCollection.GetSourceInfo(sourceID)
					return info and (info.playerCanCollect or info.isCollected or info.canDisplayOnPlayer) -- info.isValidSourceForPlayer also exists, seems to be whether the player could actually transmog it
				end
			end
		end
	end
	local canLearnCache = {}
	function CanLearnAppearance(itemLinkOrID)
		if not _G.C_Transmog then return false end
		local itemID = C_Item.GetItemInfoInstant(itemLinkOrID)
		if not itemID then return end
		if canLearnCache[itemID] ~= nil then
			return canLearnCache[itemID]
		end
		-- First, is this a valid source at all?
		local canBeSource, noSourceReason = CanTransmogItem(itemID)
		if canBeSource == nil or noSourceReason == 'NO_ITEM' then
			-- data loading, don't cache this
			if noSourceReason == 'NO_ITEM' then
				pending_items[itemID] = true
			end
			return
		end
		if not canBeSource then
			canLearnCache[itemID] = false
			return false
		end
		local appearanceID, sourceID = GetAppearanceAndSource(itemLinkOrID)
		if not appearanceID then
			canLearnCache[itemID] = false
			return false
		end
		local hasData, canCollect = C_TransmogCollection.PlayerCanCollectSource(sourceID)
		if hasData then
			canLearnCache[itemID] = canCollect
		end
		return canLearnCache[itemID]
	end
	local hasAppearanceCache = {}
	function HasAppearance(itemLinkOrID)
		local itemID = C_Item.GetItemInfoInstant(itemLinkOrID)
		if not itemID then return end
		if hasAppearanceCache[itemID] ~= nil then
			-- only use the cache if we need the more expensive checks below...
			return hasAppearanceCache[itemID]
		end
		if PlayerHasTransmogByItemInfo(itemLinkOrID) then
			-- short-circuit further checks because this specific item is known
			hasAppearanceCache[itemID] = true
			return true
		end
		--[[
		-- Although this isn't known, its appearance might be known from another item
		local appearanceID = GetAppearanceAndSource(itemLinkOrID)
		if not appearanceID then
			hasAppearanceCache[itemID] = false
			return
		end
		local sources = C_TransmogCollection.GetAllAppearanceSources(appearanceID)
		if not sources then return end
		for _, sourceID in ipairs(sources) do
			if C_TransmogCollection.PlayerHasTransmogItemModifiedAppearance(sourceID) then
				hasAppearanceCache[itemID] = true
				return true
			end
		end
		--]]
		return false
	end
end

function slot_sorter(a,b)
	if slot_weightedvalues[a] == slot_weightedvalues[b] then
		if slot_values[a] == slot_values[b] then
			return slot_counts[a] < slot_counts[b]
		end
		return slot_values[a] < slot_values[b]
	end
	return slot_weightedvalues[a] < slot_weightedvalues[b]
end

-- "item" because we only care about items, duh
function link_to_id(link) return link and tonumber(string.match(link, "item:(%d+)")) end
core.link_to_id = link_to_id

function verify_slot_contents(bagslot)
	-- This check won't notice if the itemids and counts are the same, but the item has a
	-- different enchantment / gem situation. Since dropping/selling enchanted / gemmed items
	-- is quite unlikely, I don't care that much about this.
	-- If it turns out to matter, the link-comparison could be updated to check for it.
	Debug("Verifying slot contents", bagslot)
	local bag, slot = decode_bagslot(bagslot)
	if link_to_id(slot_contents[bagslot]) ~= link_to_id(GetContainerItemLink(bag, slot)) then
		Debug("Verification failed, itemids don't match",
			"expected", link_to_id(slot_contents[bagslot]),
			"found", link_to_id(GetContainerItemLink(bag, slot))
		)
		return false
	end
	local _, count = GetContainerItemInfo(bag, slot)
	if slot_counts[bagslot] ~= count then
		Debug("Verification failed, counts don't match",
			"expected", slot_counts[bagslot],
			"found", count
		)
		return false
	end
	Debug("Slot contents are ok")
	return true
end
core.verify_slot_contents = verify_slot_contents

function pretty_bagslot_name(bagslot, show_name, show_count, force_count)
	if not bagslot or not slot_contents[bagslot] then return "???" end
	if show_name == nil then show_name = true end
	if show_count == nil then show_count = true end
	local link = slot_contents[bagslot]
	local max = slot_stacksizes[bagslot] or select(8, C_Item.GetItemInfo(link)) or 1
	return (show_name and link:gsub("[%[%]]", "") or '') ..
		((show_name and show_count) and ' ' or '') ..
		((show_count and (force_count or max > 1)) and (slot_counts[bagslot] .. '/' .. max) or '')
end
core.pretty_bagslot_name = pretty_bagslot_name

function copper_to_pretty_money(c)
	if c >= 10000 then
		return ("|cffffffff%s|r|cffffd700%s|r |cffffffff%d|r|cffc7c7cf%s|r |cffffffff%d|r|cffeda55f%s|r"):format(
			BreakUpLargeNumbers(math.floor(c/10000)), GOLD_AMOUNT_SYMBOL, math.floor(c/100)%100, SILVER_AMOUNT_SYMBOL, c%100, COPPER_AMOUNT_SYMBOL
		)
	elseif c >= 100 then
		return ("|cffffffff%d|r|cffc7c7cf%s|r |cffffffff%d|r|cffeda55f%s|r"):format(math.floor(c/100)%100, SILVER_AMOUNT_SYMBOL, c%100, COPPER_AMOUNT_SYMBOL)
	else
		return ("|cffffffff%d|r|cffeda55f%s|r"):format(c%100, COPPER_AMOUNT_SYMBOL)
	end
end
core.copper_to_pretty_money = copper_to_pretty_money

function add_junk_to_tooltip(tooltip, slots, divider_position)
	slots = slots or drop_slots
	if #slots == 0 then
		tooltip:AddLine("Nothing")
		return
	else
		local total = 0
		for i, bagslot in ipairs(slots) do
			if i - 1 == divider_position then
				tooltip:AddDoubleLine("------------", "------")
			end
			tooltip:AddDoubleLine(pretty_bagslot_name(bagslot), copper_to_pretty_money(slot_values[bagslot]) ..
				(slot_values[bagslot] ~= slot_weightedvalues[bagslot] and (' (' .. copper_to_pretty_money(slot_weightedvalues[bagslot]) .. ')') or '') ..
				(db.profile.auction and
					(' '..(slot_valuesources[bagslot] == 'vendor' and '|cff9d9d9d' or '|cff1eff00') ..
					slot_valuesources[bagslot]:sub(1,1)) ..
					(slot_valuesources[bagslot] == 'vendor' and '|r' or '') or ''
				),
				nil, nil, nil, 1, 1, 1)
			total = total + slot_values[bagslot]
		end
		tooltip:AddDoubleLine(" ", "Total: " .. copper_to_pretty_money(total), nil, nil, nil, 1, 1, 1)
	end
end
core.add_junk_to_tooltip = add_junk_to_tooltip

function encode_bagslot(bag, slot) return (bag*100) + slot end
function decode_bagslot(int) return math.floor(int/100), int % 100 end
core.encode_bagslot = encode_bagslot
core.decode_bagslot = decode_bagslot

do
	local f
	function request_refresh()
		if not f then
			f = CreateFrame("Frame")
			f:SetScript("OnUpdate", function(self, elapsed)
				self.elapsed = (self.elapsed or 0) + elapsed
				if self.elapsed > 0.1 then
					core:BAG_UPDATE_DELAYED()
					self.elapsed = 0
					self:Hide()
				end
			end)
			f:Hide()
		end
		f:Show()
	end
end

-- request disposing of a specific slot
-- sell_only means that the item won't be dropped, and requires that the player be at a merchant
-- drop_only means that the item won't be sold
-- if drop_only is false, items will be sold if the merchant frame is open
function drop_bagslot(bagslot, sell_only, drop_only)
	Debug("drop_bagslot", bagslot, sell_only and 'sell_only' or '', drop_only and 'drop_only' or '')
	Debug("At merchant?", core.at_merchant and 'yes' or 'no')
	local bag, slot = decode_bagslot(bagslot)
	if CursorHasItem() then
		return DEFAULT_CHAT_FRAME:AddMessage(myname .. " Error: Can't delete/sell items while an item is on the cursor. Aborting.", 1, 0, 0)
	end
	if sell_only and not core.at_merchant then
		return DEFAULT_CHAT_FRAME:AddMessage((myname .. " Error: Can't sell items while not at a merchant. Aborting."):format(slot_contents[bagslot], GetContainerItemLink(bag, slot)), 1, 0, 0)
	end
	if sell_only and not select(3, item_value_bagslot(bagslot, true)) then
		request_refresh()
		return DEFAULT_CHAT_FRAME:AddMessage(myname .. " Error: Can't sell items without a price. Aborting.", 1, 0, 0)
	end
	if not (bagslot and slot_contents[bagslot]) then
		request_refresh()
		return DEFAULT_CHAT_FRAME:AddMessage(myname .. " Error: Nothing found in requested slot. Aborting.", 1, 0, 0)
	end
	if not verify_slot_contents(bagslot) then
		request_refresh()
		return DEFAULT_CHAT_FRAME:AddMessage((myname .. " Error: Expected %s in bag slot, found %s instead. Aborting."):format(slot_contents[bagslot], GetContainerItemLink(bag, slot) or "nothing"), 1, 0, 0)
	end

	local value
	if core.at_merchant and not drop_only then
		-- value might be the auction value, so force-check it
		value = slot_counts[bagslot] * item_value_bagslot(bagslot, true)
		DEFAULT_CHAT_FRAME:AddMessage("Selling "..pretty_bagslot_name(bagslot).." for "..copper_to_pretty_money(value))
		UseContainerItem(bag, slot)
	elseif not sell_only then
		value = slot_values[bagslot]
		DEFAULT_CHAT_FRAME:AddMessage("Dropping "..pretty_bagslot_name(bagslot).." worth "..copper_to_pretty_money(value))
		PickupContainerItem(bag, slot)
		DeleteCursorItem()
	else
		return DEFAULT_CHAT_FRAME:AddMessage(myname .. " Error: Couldn't drop-or-sell an item. Aborting.", 1, 0, 0)
	end
	return value or 0
end
core.drop_bagslot = drop_bagslot
