-- QuickTarget: track mobs by name, then find / mark / tag them with one secure click.

---------------------------------------------------------------------------
-- Defaults
---------------------------------------------------------------------------
local DEFAULT_ICON = 8      -- skull
local MAX_MACRO    = 255    -- secure macrotext length limit (per button)

-- Default tag spell per class, first learned one wins. Users can override in
-- the options window. Classes with no good instant ranged opener get none.
local CLASS_DEFAULTS = {
	DRUID   = { "Faerie Fire", "Moonfire" },
	HUNTER  = { "Hunter's Mark", "Serpent Sting", "Arcane Shot" },
	MAGE    = { "Fire Blast", "Ice Lance" },
	PRIEST  = { "Shadow Word: Pain" },
	SHAMAN  = { "Earth Shock", "Flame Shock" },
	WARLOCK = { "Bane of Agony", "Curse of Agony", "Curse of Weakness" },
	WARRIOR = { "Charge" },
	ROGUE   = { "Death Mark" },   -- Subtlety talent; Forever has no Shadowstep
	PALADIN = {},                 -- Judgement needs a seal and is 10 yd
}

-- Always cast the highest rank of these regardless of cost type.
local ALWAYS_MAX = { ["Faerie Fire"] = true }

-- Instant, ranged and harmful, but not something you'd tag with.
local EXCLUDE = { ["Auto Shot"] = true, ["Shoot"] = true, ["Throw"] = true, ["Attack"] = true }

---------------------------------------------------------------------------
-- Locals
---------------------------------------------------------------------------
local ADDON = "QuickTarget"
-- Shared with Quests.lua (quest mob mining, quest log button, tracker icons).
local _, ns = ...
local WIDTH, TITLE_H, ROW_H, PAD = 210, 34, 20, 4
local ICON_PATH = "Interface\\TargetingFrame\\UI-RaidTargetingIcon_%d"
-- From the TOC, so a version bump only touches QuickTarget.toc.
local VERSION = (C_AddOns and C_AddOns.GetAddOnMetadata and C_AddOns.GetAddOnMetadata(ADDON, "Version")) or "?"
local APP_ICON = "Interface\\Icons\\Ability_Hunter_SniperShot"  -- Hunter's Mark

BINDING_HEADER_QUICKTARGET = "QuickTarget"
_G["BINDING_NAME_CLICK QuickTargetFind:LeftButton"] = "Find tracked mob"

local db
-- Tracked mobs; not saved, cleared on logout. An entry is
-- { name, icon?, manual = added by hand?, sources = { [questID] = true } }:
-- a mob a quest added leaves with that quest unless you also added it yourself.
local trackList = {}
local playerClass
local forceShow = false
local pendingMacro = false
local warnedLength = false
local state = { known = {} }  -- resolved spell state, see Resolve()

local function Print(msg)
	DEFAULT_CHAT_FRAME:AddMessage("|cff33ccffQuickTarget|r: " .. msg)
end

-- Adds a tooltip without replacing existing OnEnter/OnLeave scripts.
-- `fill` is a string, or a function(self) that fills GameTooltip itself.
local function AddTooltip(widget, titleText, fill)
	widget:HookScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_TOP")
		local text = fill
		if type(fill) == "function" then
			text = fill(self)
			if text == nil then GameTooltip:Show() return end
		end
		GameTooltip:SetText(titleText, 1, 1, 1)
		if text and text ~= "" then GameTooltip:AddLine(text, nil, nil, nil, true) end
		GameTooltip:Show()
	end)
	widget:HookScript("OnLeave", function() GameTooltip:Hide() end)
end

local function IconMarkup(i, size)
	return ("|T" .. ICON_PATH .. ":%d|t"):format(i, size or 12)
end

local function FindIndex(name)
	local lname = name:lower()
	for i, entry in ipairs(trackList) do
		if entry.name:lower() == lname then return i end
	end
end

-- /tar does partial matching, so fall back to a substring match.
local function MatchTarget(targetName)
	local i = FindIndex(targetName)
	if i then return i end
	local lt = targetName:lower()
	for idx, entry in ipairs(trackList) do
		if lt:find(entry.name:lower(), 1, true) then return idx end
	end
end

---------------------------------------------------------------------------
-- Spellbook scanning (supports both the classic and C_SpellBook APIs)
---------------------------------------------------------------------------
local function SpellCastInfo(id)
	if C_Spell and C_Spell.GetSpellInfo then
		local info = C_Spell.GetSpellInfo(id)
		if info then return info.castTime, info.maxRange end
		return
	end
	local _, _, _, castTime, _, maxRange = GetSpellInfo(id)
	return castTime, maxRange
end

local function UsesMana(id)
	local costs = (C_Spell and C_Spell.GetSpellPowerCost and C_Spell.GetSpellPowerCost(id))
		or (GetSpellPowerCost and GetSpellPowerCost(id))
	if costs then
		for _, c in ipairs(costs) do
			if c.type == 0 then return true end
		end
	end
	return false
end

local function IsHarmful(index, id)
	if C_Spell and C_Spell.IsSpellHarmful then return C_Spell.IsSpellHarmful(id) end
	if IsHarmfulSpell then return IsHarmfulSpell(index, BOOKTYPE_SPELL or "spell") end
	return true
end

-- Calls fn(index, spellID, name, subName, isPassive) for each player spell.
local function EachSpell(fn)
	if C_SpellBook and C_SpellBook.GetNumSpellBookSkillLines then
		local bank = Enum.SpellBookSpellBank.Player
		for line = 1, C_SpellBook.GetNumSpellBookSkillLines() do
			local li = C_SpellBook.GetSpellBookSkillLineInfo(line)
			if li and not li.shouldHide then
				for idx = li.itemIndexOffset + 1, li.itemIndexOffset + li.numSpellBookItems do
					local it = C_SpellBook.GetSpellBookItemInfo(idx, bank)
					if it and it.itemType == Enum.SpellBookItemType.Spell and it.spellID then
						fn(idx, it.spellID, it.name, it.subName, it.isPassive)
					end
				end
			end
		end
	else
		local book = BOOKTYPE_SPELL or "spell"
		for tab = 1, GetNumSpellTabs() do
			local _, _, offset, numSpells = GetSpellTabInfo(tab)
			for idx = offset + 1, offset + numSpells do
				local kind, id = GetSpellBookItemInfo(idx, book)
				if kind == "SPELL" and id then
					local name, subName = GetSpellBookItemName(idx, book)
					fn(idx, id, name, subName, IsPassiveSpell(idx, book))
				end
			end
		end
	end
end

local spellTraitCache = {}  -- [spellID] = { eligible, maxOnly }

-- known[name] = { maxRank, id, eligible, maxOnly }
local function ScanSpellbook()
	local known = {}
	-- Pass 1: find the highest rank of each spell (cheap).
	EachSpell(function(idx, id, name, subName, isPassive)
		if not name or isPassive then return end
		local rank = tonumber(subName and subName:match("(%d+)")) or 0
		local k = known[name]
		if not k then
			known[name] = { maxRank = rank, id = id, idx = idx }
		elseif rank >= k.maxRank then
			k.maxRank, k.id, k.idx = rank, id, idx
		end
	end)
	-- Pass 2: look up cast time, range and cost once per spell, top rank only.
	-- Results are cached by spell ID (each rank has its own ID), so a proc that
	-- briefly makes a spell instant or free can't flip it on a later scan.
	for name, k in pairs(known) do
		local c = spellTraitCache[k.id]
		if not c then
			local castTime, maxRange = SpellCastInfo(k.id)
			local autoRepeat = IsAutoRepeatSpell and IsAutoRepeatSpell(name)
			c = {
				eligible = not EXCLUDE[name] and not autoRepeat
					and (castTime or 1) == 0 and (maxRange or 0) > 5 and IsHarmful(k.idx, k.id) and true or false,
				-- Physical and hunter abilities always use max rank; casters default to rank 1.
				maxOnly = ALWAYS_MAX[name] or playerClass == "HUNTER" or not UsesMana(k.id),
			}
			spellTraitCache[k.id] = c
		end
		k.eligible, k.maxOnly = c.eligible, c.maxOnly
	end
	return known
end

---------------------------------------------------------------------------
-- Spell resolution
---------------------------------------------------------------------------
local function Resolve()
	local known = ScanSpellbook()
	local s = { known = known }

	for _, name in ipairs(CLASS_DEFAULTS[playerClass] or {}) do
		if known[name] then s.defaultName = name break end
	end

	if db.spell and known[db.spell] then
		s.name, s.custom = db.spell, true
	else
		s.name = s.defaultName
	end

	if s.name then
		local info = known[s.name]
		s.info = info
		if not info.maxOnly and info.maxRank > 1 then
			local r = db.ranks[s.name] or 1
			if r ~= "max" then s.rank = math.min(r, info.maxRank) end
		end
		local spell = s.rank and ("%s(Rank %d)"):format(s.name, s.rank) or s.name
		s.label = s.rank and ("%s (Rank %d)"):format(s.name, s.rank) or s.name

		-- Warriors: Intercept in Berserker Stance, Charge otherwise.
		if playerClass == "WARRIOR" and s.name == "Charge" and not s.custom and known["Intercept"] then
			s.castLine = "/cast [harm,nodead,stance:3] Intercept; [harm,nodead] Charge"
			s.label = "Charge / Intercept"
		else
			s.castLine = "/cast [harm,nodead] " .. spell
		end
	end

	-- Everything the macros and options list depend on; equal signatures
	-- mean a rescan changed nothing worth rebuilding.
	local eligible = {}
	for name, k in pairs(known) do
		if k.eligible then eligible[#eligible + 1] = name .. "#" .. k.maxRank end
	end
	table.sort(eligible)
	s.signature = (s.castLine or "") .. "|" .. (s.defaultName or "") .. "|" .. table.concat(eligible, ",")
	return s
end

---------------------------------------------------------------------------
-- Secure find button (keybind / "/click QuickTargetFind")
---------------------------------------------------------------------------
local findButton = CreateFrame("Button", "QuickTargetFind", UIParent, "SecureActionButtonTemplate")
findButton:SetAttribute("type", "macro")
findButton:RegisterForClicks("AnyUp", "AnyDown")
-- Act on the release whatever "Cast on Key Down" (ActionButtonUseKeyDown)
-- says. A "/click QuickTargetFind" macro sends only a release, which the
-- secure template skips while that setting is on, so the macro did nothing.
-- The keybind sends both halves and fires on the release too.
findButton:SetAttribute("useOnKeyDown", false)
findButton:Hide()

-- The client cuts a secure button's macrotext off at 255 characters (the
-- same cap as a normal macro), which dropped the mark and cast lines once
-- two or more mobs were tracked. The find macro is therefore split over a
-- chain of hidden buttons: each part ends with "/click" on the next one, and
-- the mark and cast lines come last, in the final part.
local CHAIN_MAX = 8 -- QuickTargetFind plus up to 7 links
local chain = { findButton }
local function ChainButton(i)
	if chain[i] then return chain[i] end
	local b = CreateFrame("Button", "QuickTargetFind" .. i, UIParent, "SecureActionButtonTemplate")
	b:SetAttribute("type", "macro")
	b:RegisterForClicks("AnyUp", "AnyDown")
	b:SetAttribute("useOnKeyDown", false)
	b:Hide()
	chain[i] = b
	return b
end

-- Lines of the find macro for the given names (all tracked mobs, or one row).
local function MacroLines(names)
	local lines = { "/cleartarget" }
	for _, name in ipairs(names) do
		lines[#lines + 1] = "/tar [noexists] " .. name .. "\n/cleartarget [dead]"
	end
	local nTail = 0
	if db.icon > 0 then lines[#lines + 1] = "/tm [exists,nodead] !" .. db.icon; nTail = nTail + 1 end
	if state.castLine then lines[#lines + 1] = state.castLine; nTail = nTail + 1 end
	return lines, nTail
end

-- Packs lines into parts of at most MAX_MACRO characters, each but the last
-- ending with a /click on the next chain button. nil when it needs more
-- than CHAIN_MAX parts.
local function Pack(lines)
	local parts, cur, len = {}, {}, 0
	for _, l in ipairs(lines) do
		local link = #("/click QuickTargetFind" .. (#parts + 2)) + 1
		if #cur > 0 and len + 1 + #l + link > MAX_MACRO then
			cur[#cur + 1] = "/click QuickTargetFind" .. (#parts + 2)
			parts[#parts + 1] = table.concat(cur, "\n")
			cur, len = {}, 0
		end
		cur[#cur + 1] = l
		len = len + (len > 0 and 1 or 0) + #l
	end
	if #cur > 0 then parts[#parts + 1] = table.concat(cur, "\n") end
	if #parts > CHAIN_MAX then return nil end
	return parts
end

-- The find macro's parts, dropping names from the end if even the whole
-- chain can't hold them all.
local function BuildMacroParts(names)
	local list = { unpack(names) }
	local dropped = 0
	local parts = Pack((MacroLines(list)))
	while not parts and #list > 0 do
		table.remove(list)
		dropped = dropped + 1
		parts = Pack((MacroLines(list)))
	end
	if dropped > 0 and not warnedLength then
		Print(("Too many mobs for the find macro; %d name(s) at the end of the list are skipped."):format(dropped))
		warnedLength = true
	elseif dropped == 0 then
		warnedLength = false
	end
	return parts or {}
end

-- One row's macro: a single name, always well under the cap.
local function BuildMacro(names)
	return table.concat((MacroLines(names)), "\n")
end

-- Target events only matter while something is tracked.
local events = CreateFrame("Frame")
local targetEventsOn = false
local function UpdateTargetEvents()
	local want = #trackList > 0
	if want == targetEventsOn then return end
	targetEventsOn = want
	if want then
		events:RegisterEvent("RAID_TARGET_UPDATE")
		events:RegisterEvent("PLAYER_TARGET_CHANGED")
	else
		events:UnregisterEvent("RAID_TARGET_UPDATE")
		events:UnregisterEvent("PLAYER_TARGET_CHANGED")
	end
end

local findMacro = ""  -- macrotext currently on the find button

---------------------------------------------------------------------------
-- The "QuickTarget" macro: the addon finds your macro by that name (or
-- makes a character macro called that) and writes the targeting lines into
-- it directly, so pressing it targets without going through /click. When
-- the list is too long for one macro its last line clicks QuickTargetFind2
-- for the rest. Macros can't be edited in combat, so changes wait.
---------------------------------------------------------------------------
local USER_MACRO = "QuickTarget"
local USER_MACRO_ICON = (GetFileIDFromPath and GetFileIDFromPath(APP_ICON)) or 132212 -- Hunter's Mark
local EMPTY_BODY = "/run print(\"QuickTarget: nothing tracked\")"
local macrosReady = false            -- macros load after login; don't create a duplicate early
local userMacroBody = EMPTY_BODY
local userMacroPending = false
local warnedMacroFull = false

local function SyncUserMacro()
	if not (db and db.userMacro and macrosReady) then return end
	if InCombatLockdown() then userMacroPending = true; return end
	userMacroPending = false
	local index = GetMacroIndexByName(USER_MACRO)
	if index and index > 0 then
		if GetMacroBody(index) ~= userMacroBody then
			EditMacro(index, USER_MACRO, USER_MACRO_ICON, userMacroBody)
		end
		return
	end
	local ok, made = pcall(CreateMacro, USER_MACRO, USER_MACRO_ICON, userMacroBody, true)
	if ok and made then
		Print("Made a character macro called |cffffd100" .. USER_MACRO .. "|r; drag it to your bars (/m).")
	elseif not warnedMacroFull then
		warnedMacroFull = true
		Print("Couldn't make the " .. USER_MACRO .. " macro (your character macros may be full). "
			.. "Make one called " .. USER_MACRO .. " and it will be filled in.")
	end
end
ns.SyncUserMacro = SyncUserMacro

local function UpdateMacro()
	UpdateTargetEvents()
	if ns.OnListChanged then ns.OnListChanged() end
	local names = {}
	for i, entry in ipairs(trackList) do names[i] = entry.name end
	local parts = #names > 0 and BuildMacroParts(names) or {}
	local macro = table.concat(parts, "\0")
	local body = parts[1] or EMPTY_BODY
	if body ~= userMacroBody then
		userMacroBody = body
		SyncUserMacro()
	end
	-- Building the text is plain Lua and safe in combat; only an actual
	-- change needs the (combat-blocked) attribute write.
	if macro == findMacro then
		pendingMacro = false
		return
	end
	if InCombatLockdown() then
		if not pendingMacro then Print("In combat; the tracker and macros will update when combat ends.") end
		pendingMacro = true
		return
	end
	pendingMacro = false
	findMacro = macro
	for i = 1, math.max(#parts, #chain) do
		local b = i <= #parts and ChainButton(i) or chain[i]
		b:SetAttribute("macrotext", parts[i] or "")
	end
end

---------------------------------------------------------------------------
-- Tracker window
---------------------------------------------------------------------------
local FLAT_BACKDROP = {
	bgFile = "Interface\\Buttons\\WHITE8X8",
	edgeFile = "Interface\\Buttons\\WHITE8X8",
	edgeSize = 1,
}

local frame = CreateFrame("Frame", "QuickTargetFrame", UIParent, "BackdropTemplate")
frame:SetSize(WIDTH, TITLE_H)
frame:SetFrameStrata("MEDIUM")
frame:SetClampedToScreen(true)
frame:SetMovable(true)
frame:SetBackdrop(FLAT_BACKDROP)
frame:SetBackdropColor(0.06, 0.06, 0.08, 0.85)
frame:SetBackdropBorderColor(0, 0, 0, 1)
frame:Hide()

local titleBar = CreateFrame("Frame", nil, frame)
titleBar:SetPoint("TOPLEFT", 1, -1)
titleBar:SetPoint("TOPRIGHT", -1, -1)
titleBar:SetHeight(TITLE_H - 2)
titleBar:EnableMouse(true)
titleBar:RegisterForDrag("LeftButton")
-- Rows are secure buttons, which makes the window protected: it can't be
-- moved, shown, hidden or resized in combat. Layout changes wait for combat end.
-- A drag that began before combat and is released in it can't be stopped
-- until combat ends (StopMovingOrSizing is protected then too).
local moving, stopAfterCombat = false, false
local function FinishMove()
	stopAfterCombat = false
	if not moving then return end
	if InCombatLockdown() then
		stopAfterCombat = true
		return
	end
	moving = false
	frame:StopMovingOrSizing()
	local point, _, relPoint, x, y = frame:GetPoint()
	db.pos = { point, relPoint, x, y }
end
titleBar:SetScript("OnDragStart", function()
	if moving or InCombatLockdown() then return end
	moving = true
	frame:StartMoving()
end)
titleBar:SetScript("OnDragStop", FinishMove)

local titleBg = titleBar:CreateTexture(nil, "BACKGROUND")
titleBg:SetAllPoints()
titleBg:SetColorTexture(0.12, 0.12, 0.16, 1)

local appIcon = titleBar:CreateTexture(nil, "ARTWORK")
appIcon:SetSize(26, 26)
appIcon:SetPoint("LEFT", 4, 0)
appIcon:SetTexture(APP_ICON)
appIcon:SetTexCoord(0.08, 0.92, 0.08, 0.92)  -- trim the default icon border

local title = titleBar:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
title:SetPoint("TOPLEFT", appIcon, "TOPRIGHT", 6, 0)
title:SetText("QuickTarget")

local subtitle = titleBar:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
subtitle:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -3)
subtitle:SetPoint("RIGHT", -22, 0)
subtitle:SetJustifyH("LEFT")
subtitle:SetWordWrap(false)

local function TitleButton(label, xOff)
	local b = CreateFrame("Button", nil, titleBar)
	b:SetSize(16, 16)
	b:SetPoint("TOPRIGHT", xOff, -2)
	local t = b:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
	t:SetPoint("CENTER", 0, 1)
	t:SetText(label)
	b:SetFontString(t)
	b:SetScript("OnEnter", function() t:SetTextColor(1, 0.82, 0) end)
	b:SetScript("OnLeave", function() t:SetTextColor(1, 1, 1) end)
	return b, t
end

local closeBtn = TitleButton("x", -3)
local collapseBtn, collapseText = TitleButton("-", -19)
subtitle:SetPoint("RIGHT", -38, 0)

AddTooltip(titleBar, "QuickTarget", function()
	GameTooltip:SetText("QuickTarget", 1, 1, 1)
	GameTooltip:AddLine("Drag to move.", nil, nil, nil, true)
	GameTooltip:AddLine("Find all: keybind or |cffffd100/click QuickTargetFind|r", nil, nil, nil, true)
	GameTooltip:AddLine("Configure: |cffffd100/qtarget options|r", nil, nil, nil, true)
end)
AddTooltip(closeBtn, "Close", "Hide the tracker. It returns when you add a mob or type /qtarget show.")
AddTooltip(collapseBtn, "Minimize", function()
	GameTooltip:SetText(db.collapsed and "Expand" or "Minimize", 1, 1, 1)
	GameTooltip:AddLine(db.collapsed and "Show the tracked mob list." or "Collapse to just the title bar.",
		nil, nil, nil, true)
end)

local rows = {}
local Refresh, RefreshVisuals -- forward
local pendingLayout = false

local function EntryByName(name)
	for _, entry in ipairs(trackList) do
		if entry.name == name then return entry end
	end
end

local function RemoveByName(name)
	local i
	for idx, entry in ipairs(trackList) do
		if entry.name == name then i = idx break end
	end
	if not i then return end
	table.remove(trackList, i)
	if #trackList == 0 then forceShow = false end
	UpdateMacro()
	Refresh()
end

local function OnTargetFound()
	if not UnitExists("target") or UnitIsDead("target") then return end
	local name = UnitName("target")
	-- A secret name (12.x combat rules) can't be compared or lowered.
	if issecretvalue and issecretvalue(name) then name = nil end
	local i = type(name) == "string" and MatchTarget(name)
	local icon = GetRaidTargetIndex("target") or (db.icon > 0 and db.icon or nil)
	if i and icon then
		-- A raid icon can only be on one mob at a time.
		for j, entry in ipairs(trackList) do
			if j ~= i and entry.icon == icon then entry.icon = nil end
		end
		trackList[i].icon = icon
		RefreshVisuals()  -- icons only; no layout or macro changes needed
	end
end

local function GetRow(i)
	if rows[i] then return rows[i] end
	-- Secure button: clicking the name runs the find macro for just that mob.
	local row = CreateFrame("Button", "QuickTargetRow" .. i, frame, "SecureActionButtonTemplate")
	row:SetAttribute("type", "macro")
	row:RegisterForClicks("AnyUp", "AnyDown")
	row:SetScript("PostClick", OnTargetFound)
	row:SetHighlightTexture("Interface\\Buttons\\WHITE8X8")
	row:GetHighlightTexture():SetAlpha(0.08)
	row:SetHeight(ROW_H)
	row:SetPoint("TOPLEFT", PAD, -(TITLE_H + PAD + (i - 1) * ROW_H))
	row:SetPoint("TOPRIGHT", -PAD, -(TITLE_H + PAD + (i - 1) * ROW_H))

	row.icon = row:CreateTexture(nil, "ARTWORK")
	row.icon:SetSize(14, 14)
	row.icon:SetPoint("LEFT", 2, 0)
	row.icon:SetTexture("Interface\\TargetingFrame\\UI-RaidTargetingIcons")

	row.text = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	row.text:SetPoint("LEFT", row.icon, "RIGHT", 6, 0)
	row.text:SetPoint("RIGHT", -20, 0)
	row.text:SetJustifyH("LEFT")
	row.text:SetWordWrap(false)

	row.remove = CreateFrame("Button", nil, row)
	row.remove:SetSize(16, 16)
	row.remove:SetPoint("RIGHT", 0, 0)
	local x = row.remove:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	x:SetPoint("CENTER")
	x:SetText("x")
	x:SetTextColor(0.8, 0.3, 0.3)
	row.remove:SetFontString(x)
	row.remove:SetScript("OnEnter", function() x:SetTextColor(1, 0.4, 0.4) end)
	row.remove:SetScript("OnLeave", function() x:SetTextColor(0.8, 0.3, 0.3) end)
	row.remove:SetScript("OnClick", function() if row.name then RemoveByName(row.name) end end)
	AddTooltip(row.remove, "Remove", function()
		GameTooltip:SetText("Remove", 1, 1, 1)
		GameTooltip:AddLine("Stop tracking " .. (row.name or "this mob") .. ".", nil, nil, nil, true)
	end)
	AddTooltip(row, "", function()
		GameTooltip:SetText(row.name or "", 1, 1, 1)
		if not (row.name and EntryByName(row.name)) then
			GameTooltip:AddLine("Removed; updates after combat.", 0.6, 0.6, 0.6, true)
			return
		end
		GameTooltip:AddLine("Click to target this mob" .. (db.icon > 0 and ", mark it" or "")
			.. (state.label and (" and cast " .. state.label) or "") .. ".", nil, nil, nil, true)
		local entry = EntryByName(row.name)
		local from = {}
		for questID in pairs(entry.sources or {}) do
			from[#from + 1] = C_QuestLog.GetTitleForQuestID(questID) or ("quest " .. questID)
		end
		if #from > 0 then
			table.sort(from)
			GameTooltip:AddLine("For: " .. table.concat(from, ", "), 1, 0.82, 0, true)
			GameTooltip:AddLine(entry.manual and "Added by you too, so it stays after the quest."
				or "Removed automatically when that objective is done.", 0.6, 0.6, 0.6, true)
		end
	end)

	rows[i] = row
	return row
end

-- Non-protected updates, safe in combat: subtitle and row icons. Rows whose
-- mob was removed during combat are dimmed until the layout catches up.
RefreshVisuals = function()
	local sub = state.label or "No spell"
	if db.icon > 0 then sub = IconMarkup(db.icon) .. " " .. sub end
	subtitle:SetText(sub)

	for _, row in ipairs(rows) do
		local entry = row.name and EntryByName(row.name)
		if entry and entry.icon then
			SetRaidTargetIconTexture(row.icon, entry.icon)
			row.icon:Show()
		else
			row.icon:Hide()
		end
		row.text:SetAlpha(entry and 1 or 0.4)
	end
end

Refresh = function()
	if InCombatLockdown() then
		pendingLayout = true
		RefreshVisuals()
		return
	end
	pendingLayout = false

	local n = #trackList
	if db.hidden or (n == 0 and not forceShow) then
		frame:Hide()
		return
	end

	collapseText:SetText(db.collapsed and "+" or "-")
	for i, entry in ipairs(trackList) do
		local row = GetRow(i)
		if row.name ~= entry.name then
			row.name = entry.name
			row.text:SetText(entry.name)
		end
		-- Only touch the secure attribute when the macro actually changed.
		local macro = BuildMacro({ entry.name })
		if row.macro ~= macro then
			row.macro = macro
			row:SetAttribute("macrotext", macro)
		end
		row:SetShown(not db.collapsed)
	end
	for i = n + 1, #rows do
		rows[i].name = nil
		rows[i]:Hide()
	end
	RefreshVisuals()

	if db.collapsed or n == 0 then
		frame:SetHeight(TITLE_H)
	else
		frame:SetHeight(TITLE_H + PAD * 2 + n * ROW_H)
	end
	frame:Show()
end

collapseBtn:SetScript("OnClick", function()
	db.collapsed = not db.collapsed
	Refresh()
end)

-- Same as /qtarget hide; /qtarget show or adding a mob brings it back.
closeBtn:SetScript("OnClick", function()
	db.hidden = true
	forceShow = false
	Refresh()
end)

-- Runs after the secure macro; target is already set by then.
findButton:SetScript("PostClick", OnTargetFound)

-- Picks up raid icons placed by hand or by other players.
local function SyncTargetIcon()
	if UnitExists("target") and GetRaidTargetIndex("target") then OnTargetFound() end
end

---------------------------------------------------------------------------
-- Options window
---------------------------------------------------------------------------
local panel = CreateFrame("Frame", "QuickTargetOptions")
panel.name = "QuickTarget"
panel:Hide()
local RefreshOptions -- forward

-- `resolved` lets callers pass a Resolve() result they already computed.
local function ApplyChanges(resolved)
	state = resolved or Resolve()
	UpdateMacro()
	Refresh()
	if panel:IsShown() then RefreshOptions() end
end

-- Minimal flat dropdown.
local function CreateDropdown(parent, width, onSelect)
	local dd = CreateFrame("Button", nil, parent, "BackdropTemplate")
	dd:SetSize(width, 22)
	dd:SetBackdrop(FLAT_BACKDROP)
	dd:SetBackdropColor(0.1, 0.1, 0.12, 1)
	dd:SetBackdropBorderColor(0.3, 0.3, 0.35, 1)

	dd.text = dd:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	dd.text:SetPoint("LEFT", 8, 0)
	dd.text:SetPoint("RIGHT", -20, 0)
	dd.text:SetJustifyH("LEFT")
	dd.text:SetWordWrap(false)

	local arrow = dd:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	arrow:SetPoint("RIGHT", -8, 0)
	arrow:SetText("v")

	local list = CreateFrame("Frame", nil, dd, "BackdropTemplate")
	list:SetPoint("TOPLEFT", dd, "BOTTOMLEFT", 0, -1)
	list:SetWidth(width)
	list:SetFrameStrata("FULLSCREEN_DIALOG")
	list:SetBackdrop(FLAT_BACKDROP)
	list:SetBackdropColor(0.08, 0.08, 0.1, 0.98)
	list:SetBackdropBorderColor(0.3, 0.3, 0.35, 1)
	list:Hide()
	list.buttons = {}
	dd.list = list

	function dd:SetActive(active)
		self:SetEnabled(active)
		self.text:SetTextColor(active and 1 or 0.5, active and 1 or 0.5, active and 1 or 0.5)
		arrow:SetShown(active)
		if not active then list:Hide() end
	end

	dd:SetScript("OnHide", function() list:Hide() end)
	dd:SetScript("OnClick", function(self)
		if list:IsShown() then list:Hide() return end
		local items = self.items or {}
		for i, item in ipairs(items) do
			local b = list.buttons[i]
			if not b then
				b = CreateFrame("Button", nil, list)
				b:SetHeight(18)
				b:SetPoint("TOPLEFT", 1, -(1 + (i - 1) * 18))
				b:SetPoint("RIGHT", -1, 0)
				b:SetHighlightTexture("Interface\\Buttons\\WHITE8X8")
				b:GetHighlightTexture():SetAlpha(0.1)
				b.text = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
				b.text:SetPoint("LEFT", 7, 0)
				b:SetScript("OnClick", function(btn)
					list:Hide()
					onSelect(btn.item.value)
				end)
				AddTooltip(b, "", function(btn)
					local it = btn.item
					if it.spellID then
						GameTooltip:SetSpellByID(it.spellID)
					else
						GameTooltip:SetText(it.text, 1, 1, 1)
						if it.tip then GameTooltip:AddLine(it.tip, nil, nil, nil, true) end
					end
				end)
				list.buttons[i] = b
			end
			b.item = item
			b.text:SetText(item.text)
			b:Show()
		end
		for i = #items + 1, #list.buttons do list.buttons[i]:Hide() end
		list:SetHeight(#items * 18 + 2)
		list:Show()
	end)
	return dd
end

local function Label(text, anchor, yOff)
	local fs = panel:CreateFontString(nil, "OVERLAY", "GameFontNormal")
	fs:SetPoint("TOPLEFT", anchor, "BOTTOMLEFT", 0, yOff)
	fs:SetText(text)
	return fs
end

local header = panel:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
header:SetPoint("TOPLEFT", 16, -16)
header:SetText("|T" .. APP_ICON .. ":20|t QuickTarget  |cff888888v" .. VERSION .. "|r")

local desc = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
desc:SetPoint("TOPLEFT", header, "BOTTOMLEFT", 0, -8)
desc:SetWidth(560)
desc:SetJustifyH("LEFT")
desc:SetText("Choose the spell cast on a found mob and the raid icon placed on it. "
	.. "Only instant, ranged, harmful spells you have learned are listed.")

local spellLabel = Label("Tag spell", desc, -20)
local spellDD = CreateDropdown(panel, 260, function(value)
	db.spell = value or nil
	ApplyChanges()
end)
spellDD:SetPoint("TOPLEFT", spellLabel, "BOTTOMLEFT", 0, -6)

local rankLabel = Label("Rank", spellDD, -16)
local rankDD = CreateDropdown(panel, 160, function(value)
	if state.name then db.ranks[state.name] = value end
	ApplyChanges()
end)
rankDD:SetPoint("TOPLEFT", rankLabel, "BOTTOMLEFT", 0, -6)

-- Declared before the Rank tooltip below, which reads it.
local rankNote = panel:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")

AddTooltip(spellDD, "Tag spell", function()
	GameTooltip:SetText("Tag spell", 1, 1, 1)
	GameTooltip:AddLine("Cast on the mob after it is found and marked. "
		.. "Default picks the best spell your class has learned.", nil, nil, nil, true)
	if state.label then
		GameTooltip:AddLine("Currently: " .. state.label, 0.6, 0.8, 1, true)
	end
end)
AddTooltip(rankDD, "Rank", function()
	GameTooltip:SetText("Rank", 1, 1, 1)
	GameTooltip:AddLine("Which rank of the tag spell to cast.", nil, nil, nil, true)
	if not rankDD:IsEnabled() and rankNote:GetText() ~= "" then
		GameTooltip:AddLine(rankNote:GetText(), 0.6, 0.6, 0.6, true)
	end
end)

rankNote:SetPoint("LEFT", rankDD, "RIGHT", 10, 0)
rankNote:SetWidth(360)
rankNote:SetJustifyH("LEFT")

local iconLabel = Label("Raid icon", rankDD, -16)
local iconButtons = {}
for i = 0, 8 do
	local b = CreateFrame("Button", nil, panel, "BackdropTemplate")
	b:SetSize(26, 26)
	b:SetPoint("TOPLEFT", iconLabel, "BOTTOMLEFT", i * 30, -6)
	b:SetBackdrop(FLAT_BACKDROP)
	b:SetBackdropColor(0.1, 0.1, 0.12, 1)
	local t = b:CreateTexture(nil, "ARTWORK")
	t:SetPoint("TOPLEFT", 3, -3)
	t:SetPoint("BOTTOMRIGHT", -3, 3)
	if i == 0 then
		t:SetTexture("Interface\\Buttons\\UI-GroupLoot-Pass-Up")
	else
		t:SetTexture(ICON_PATH:format(i))
	end
	b:SetScript("OnClick", function()
		db.icon = i
		ApplyChanges()
	end)
	AddTooltip(b, i == 0 and "No mark" or (_G["RAID_TARGET_" .. i] or ("Icon " .. i)),
		i == 0 and "Don't place a raid icon on found mobs."
		or "Place this raid icon on found mobs." .. (i == DEFAULT_ICON and " (default)" or ""))
	iconButtons[i] = b
end

RefreshOptions = function()
	local known = state.known
	local defText = "Default (" .. (state.defaultName or "none for your class") .. ")"

	local items = { { text = defText, value = false,
		tip = "Use your class default, and switch automatically as you learn better spells." } }
	local names = {}
	for name, k in pairs(known) do
		if k.eligible then names[#names + 1] = name end
	end
	table.sort(names)
	for _, name in ipairs(names) do
		items[#items + 1] = { text = name, value = name, spellID = known[name].id }
	end
	spellDD.items = items

	if db.spell and not known[db.spell] then
		spellDD.text:SetText(db.spell .. " (not learned, using default)")
	else
		spellDD.text:SetText(db.spell or defText)
	end

	local info = state.info
	if not info then
		rankDD:SetActive(false)
		rankDD.text:SetText("-")
		rankNote:SetText("")
	elseif info.maxOnly or info.maxRank <= 1 then
		rankDD:SetActive(false)
		rankDD.text:SetText("Max rank")
		rankNote:SetText(info.maxRank <= 1 and "Only one rank learned."
			or "Physical, hunter and Faerie Fire spells always use the highest rank.")
	else
		rankDD:SetActive(true)
		local ritems = { { text = "Max rank", value = "max",
			tip = "Always cast your highest rank, including ranks learned later." } }
		for r = 1, info.maxRank do
			ritems[#ritems + 1] = { text = "Rank " .. r, value = r,
				tip = r == 1 and "Cheapest mana cost; enough to tag a mob." or nil }
		end
		rankDD.items = ritems
		rankDD.text:SetText(state.rank and ("Rank " .. state.rank) or "Max rank")
		rankNote:SetText("Caster spells default to Rank 1 to save mana.")
	end

	for i, b in pairs(iconButtons) do
		if i == db.icon then
			b:SetBackdropBorderColor(1, 0.82, 0, 1)
		else
			b:SetBackdropBorderColor(0.3, 0.3, 0.35, 1)
		end
	end
end

panel:SetScript("OnShow", RefreshOptions)

-- Defined with the minimap button at the end of the file.
local SetMinimapShown, IsMinimapShown

local minimapCheck = CreateFrame("CheckButton", nil, panel, "UICheckButtonTemplate")
minimapCheck:SetSize(26, 26)
minimapCheck:SetPoint("TOPLEFT", iconLabel, "BOTTOMLEFT", -4, -44)
local minimapLabel = minimapCheck:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
minimapLabel:SetPoint("LEFT", minimapCheck, "RIGHT", 4, 1)
minimapLabel:SetText("Show the minimap button")
minimapCheck:SetHitRectInsets(0, -(minimapLabel:GetStringWidth() + 8), 0, 0)
minimapCheck:SetScript("OnClick", function(self) SetMinimapShown(self:GetChecked()) end)
AddTooltip(minimapCheck, "Show the minimap button",
	"Click it to show or hide the tracker, shift-click to track your current target, "
	.. "right-click for this page. It's also in the addon compartment either way.")
panel:HookScript("OnShow", function() minimapCheck:SetChecked(IsMinimapShown()) end)

local category
if Settings and Settings.RegisterCanvasLayoutCategory then
	category = Settings.RegisterCanvasLayoutCategory(panel, panel.name)
	Settings.RegisterAddOnCategory(category)
elseif InterfaceOptions_AddCategory then
	InterfaceOptions_AddCategory(panel)
end

local function OpenOptions()
	if category and Settings.OpenToCategory then
		Settings.OpenToCategory(category:GetID())
	elseif InterfaceOptionsFrame_OpenToCategory then
		-- Called twice: the first call can fail to scroll to the entry.
		InterfaceOptionsFrame_OpenToCategory(panel)
		InterfaceOptionsFrame_OpenToCategory(panel)
	end
end

---------------------------------------------------------------------------
-- List operations
---------------------------------------------------------------------------
local function AddName(name)
	name = strtrim(name or "")
	if name == "" then return end
	local i = FindIndex(name)
	if i and trackList[i].manual then
		Print(name .. " is already tracked.")
	elseif i then
		trackList[i].manual = true
		Print(name .. " is already tracked for a quest; it now stays after the quest too.")
	else
		trackList[#trackList + 1] = { name = name, manual = true }
		Print("Tracking " .. name .. ".")
	end
	db.hidden = false
	UpdateMacro()
	Refresh()
end

-- Quest targets (Quests.lua). Names a quest adds carry the quest as a source;
-- removing the quest removes the names nothing else holds.

--- Add a quest's mobs. Returns how many names were new to the list.
function ns.AddQuestTargets(questID, names)
	local added = 0
	for _, name in ipairs(names) do
		local i = FindIndex(name)
		local entry = i and trackList[i]
		if not entry then
			entry = { name = name }
			trackList[#trackList + 1] = entry
			added = added + 1
		end
		entry.sources = entry.sources or {}
		entry.sources[questID] = true
	end
	db.hidden = false
	UpdateMacro()
	Refresh()
	return added
end

--- Drop a quest from these names (all of its names when `names` is nil).
--- Returns how many names left the list.
function ns.RemoveQuestTargets(questID, names)
	local only
	if names then
		only = {}
		for _, n in ipairs(names) do only[n:lower()] = true end
	end
	local removed = 0
	for i = #trackList, 1, -1 do
		local entry = trackList[i]
		if entry.sources and entry.sources[questID] and (not only or only[entry.name:lower()]) then
			entry.sources[questID] = nil
			if not entry.manual and not next(entry.sources) then
				table.remove(trackList, i)
				removed = removed + 1
			end
		end
	end
	if #trackList == 0 then forceShow = false end
	UpdateMacro()
	Refresh()
	return removed
end

--- Names on the list for this quest, or nil when none are.
function ns.QuestTargetsTracked(questID)
	local names
	for _, entry in ipairs(trackList) do
		if entry.sources and entry.sources[questID] then
			names = names or {}
			names[#names + 1] = entry.name
		end
	end
	return names
end

ns.Print = Print
ns.APP_ICON = APP_ICON
ns.MaxMacro = MAX_MACRO

---------------------------------------------------------------------------
-- Slash commands
---------------------------------------------------------------------------
SLASH_QUICKTARGET1 = "/qtarget"
SlashCmdList.QUICKTARGET = function(msg)
	msg = strtrim(msg or "")
	local cmd = msg:lower()

	if cmd == "" then
		if UnitExists("target") and UnitCanAttack("player", "target") then
			AddName(UnitName("target"))
		end
	elseif cmd == "hide" then
		db.hidden = true
		forceShow = false
		Refresh()
	elseif cmd == "show" then
		db.hidden = false
		forceShow = true
		Refresh()
	elseif cmd == "clear" then
		wipe(trackList)
		forceShow = false
		UpdateMacro()
		Refresh()
		Print("Cleared all tracked mobs.")
	elseif cmd == "find" then
		Print("Blizzard only allows targeting from a keybind or macro click. Either:")
		Print("  - Bind |cffffd100Find tracked mob|r under Key Bindings > AddOns > QuickTarget, or")
		Print("  - Make a macro: |cffffd100/click QuickTargetFind|r (capital Q, T and F)")
	elseif cmd == "macro" then
		db.userMacro = not db.userMacro
		if db.userMacro then
			Print("The |cffffd100" .. USER_MACRO .. "|r macro is kept up to date (made if missing).")
			SyncUserMacro()
		else
			Print("The " .. USER_MACRO .. " macro is no longer touched.")
		end
	elseif cmd == "debug" then
		local idx = GetMacroIndexByName(USER_MACRO)
		Print(("Macro %s: %s, %s"):format(USER_MACRO, db.userMacro and "managed" or "not managed",
			(idx and idx > 0) and ("found (#" .. idx .. ", " .. #(GetMacroBody(idx) or "") .. " chars)") or "not found"))
		-- What the find chain actually holds, button by button.
		Print(("Find macro: %d tracked, %d button(s), %s"):format(#trackList, #chain,
			pendingMacro and "update waiting for combat to end" or "up to date"))
		for _, b in ipairs(chain) do
			local text = b:GetAttribute("macrotext") or ""
			Print(("|cffffd100%s|r (%d chars, type %s, useOnKeyDown %s):"):format(b:GetName(), #text,
				tostring(b:GetAttribute("type")), tostring(b:GetAttribute("useOnKeyDown"))))
			for line in text:gmatch("[^\n]+") do Print("    " .. line) end
		end
	elseif cmd == "options" or cmd == "config" then
		OpenOptions()
	elseif cmd == "minimap" then
		SetMinimapShown(not IsMinimapShown())
		Print("The minimap button is " .. (IsMinimapShown() and "shown" or "hidden") .. ".")
	elseif cmd == "help" then
		Print("/qtarget [name] | hide | show | clear | find | options | minimap | macro | debug")
	else
		AddName(msg)
	end
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------
-- `events` is created near UpdateMacro; target events are toggled there.
local function TryRegister(event) pcall(events.RegisterEvent, events, event) end
TryRegister("ADDON_LOADED")
TryRegister("PLAYER_LOGIN")
TryRegister("PLAYER_REGEN_ENABLED")
TryRegister("UPDATE_MACROS")
TryRegister("PLAYER_ENTERING_WORLD")
TryRegister("SPELLS_CHANGED")
TryRegister("LEARNED_SPELL_IN_TAB")          -- classic
TryRegister("LEARNED_SPELL_IN_SKILL_LINE")   -- newer clients

-- Spells can't be learned in combat, so rescans wait until combat ends.
local rescanQueued, rescanAfterCombat = false, false
local function QueueRescan()
	if InCombatLockdown() then
		rescanAfterCombat = true
		return
	end
	if rescanQueued then return end
	rescanQueued = true
	C_Timer.After(0.5, function()
		rescanQueued = false
		if InCombatLockdown() then
			rescanAfterCombat = true
			return
		end
		local resolved = Resolve()
		-- SPELLS_CHANGED also fires on stance/form changes; skip the rebuild
		-- (and the in-combat notice) when nothing relevant changed.
		if resolved.signature == state.signature then
			state = resolved
			return
		end
		local old = state.label
		ApplyChanges(resolved)
		if old and state.label and old ~= state.label then
			Print("Now using " .. state.label .. ".")
		end
	end)
end

events:SetScript("OnEvent", function(_, event, arg1)
	if event == "ADDON_LOADED" then
		if arg1 ~= ADDON then return end
		QuickTargetDB = QuickTargetDB or {}
		db = QuickTargetDB
		db.list = nil  -- tracked mobs are session-only; drop data from older versions
		db.ranks = db.ranks or {}
		db.icon = db.icon or DEFAULT_ICON
		if db.userMacro == nil then db.userMacro = true end

		if db.pos then
			frame:ClearAllPoints()
			frame:SetPoint(db.pos[1], UIParent, db.pos[2], db.pos[3], db.pos[4])
		else
			frame:SetPoint("CENTER", UIParent, "CENTER", 300, 100)
		end
		events:UnregisterEvent("ADDON_LOADED")
	elseif not db then
		return
	elseif event == "PLAYER_LOGIN" then
		playerClass = select(2, UnitClass("player"))
		ApplyChanges()
	elseif event == "UPDATE_MACROS" then
		-- Also fires after our own edits; SyncUserMacro skips an equal body.
		macrosReady = true
		SyncUserMacro()
	elseif event == "PLAYER_ENTERING_WORLD" then
		events:UnregisterEvent("PLAYER_ENTERING_WORLD")
		-- Fallback in case UPDATE_MACROS came before we were listening.
		C_Timer.After(2, function()
			macrosReady = true
			SyncUserMacro()
		end)
	elseif event == "PLAYER_REGEN_ENABLED" then
		if stopAfterCombat then FinishMove() end
		if pendingMacro then UpdateMacro() end
		if userMacroPending then SyncUserMacro() end
		if pendingLayout then Refresh() end
		if rescanAfterCombat then
			rescanAfterCombat = false
			QueueRescan()
		end
	elseif event == "RAID_TARGET_UPDATE" or event == "PLAYER_TARGET_CHANGED" then
		SyncTargetIcon()
	elseif playerClass then
		-- SPELLS_CHANGED / LEARNED_SPELL_*: new spell or rank learned.
		QueueRescan()
	end
end)

---------------------------------------------------------------------------
-- Minimap button: a LibDataBroker launcher shown through LibDBIcon (both
-- embedded in Libs), so button-collector addons pick it up too.
--   Click        show or hide the tracker
--   Shift-click  track your current target
--   Right-click  options
---------------------------------------------------------------------------
local LDB = LibStub and LibStub("LibDataBroker-1.1", true)
local DBIcon = LibStub and LibStub("LibDBIcon-1.0", true)

local function MinimapDB()
	if type(db.minimap) ~= "table" then db.minimap = { hide = false } end
	return db.minimap
end

IsMinimapShown = function()
	return db ~= nil and not MinimapDB().hide
end

SetMinimapShown = function(show)
	if not db then return end
	MinimapDB().hide = not show
	if not DBIcon then return end
	if show then DBIcon:Show(ADDON) else DBIcon:Hide(ADDON) end
end

local function HostileTarget()
	return UnitExists("target") and UnitCanAttack("player", "target")
end

local function ToggleTracker()
	SlashCmdList.QUICKTARGET(frame:IsShown() and "hide" or "show")
end

local function OnTooltipShow(tt)
	tt:AddDoubleLine("QuickTarget", "v" .. VERSION, 1, 0.82, 0, 0.53, 0.53, 0.53)
	tt:AddDoubleLine("Tag spell", state.label or "none", 0.8, 0.8, 0.8, 1, 1, 1)
	tt:AddDoubleLine("Raid icon", db.icon and db.icon > 0 and IconMarkup(db.icon, 14) or "none",
		0.8, 0.8, 0.8, 1, 1, 1)
	if #trackList == 0 then
		tt:AddLine("No mobs tracked.", 0.6, 0.6, 0.6)
	else
		tt:AddLine("Tracking:", 0.8, 0.8, 0.8)
		for i, entry in ipairs(trackList) do
			if i > 10 then
				tt:AddLine(("  ...and %d more"):format(#trackList - 10), 0.6, 0.6, 0.6)
				break
			end
			tt:AddLine("  " .. entry.name, 1, 1, 1)
		end
	end
	tt:AddLine(" ")
	tt:AddLine("Click: " .. (frame:IsShown() and "hide" or "show") .. " the tracker", 0, 0.8, 1)
	if HostileTarget() then
		tt:AddLine("Shift-click: track " .. (UnitName("target") or "your target"), 0, 0.8, 1)
	else
		tt:AddLine("Shift-click: track your target", 0.5, 0.5, 0.5)
		tt:AddLine("Target an enemy first.", 1, 0.5, 0.25)
	end
	tt:AddLine("Right-click: options", 0, 0.8, 1)
	tt:AddLine("Drag: move this button", 0, 0.8, 1)
end

local minimapLoader = CreateFrame("Frame")
minimapLoader:RegisterEvent("PLAYER_LOGIN")
minimapLoader:SetScript("OnEvent", function()
	if not (LDB and DBIcon and db) then return end
	local launcher = LDB:NewDataObject(ADDON, {
		type = "launcher",
		text = ADDON,
		icon = APP_ICON,
		OnClick = function(_, button)
			if button == "RightButton" then
				OpenOptions()
			elseif IsShiftKeyDown() then
				if HostileTarget() then
					SlashCmdList.QUICKTARGET("")
				else
					Print("Target an enemy to track it.")
				end
			else
				ToggleTracker()
			end
		end,
		OnTooltipShow = OnTooltipShow,
	})
	DBIcon:Register(ADDON, launcher, MinimapDB())
end)

-- Minimap addon compartment (## AddonCompartmentFunc in the TOC).
function QuickTarget_OnAddonCompartmentClick()
	ToggleTracker()
end
