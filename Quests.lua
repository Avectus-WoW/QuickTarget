---------------------------------------------------------------------------
-- QuickTarget - quest targets
--
-- Works out which mobs a quest wants you to kill, then:
--   * "Track this quest" on the quest details panel (world map quest log)
--   * a Hunter's Mark in each quest's use-item slot in the quest tracker
--     (EllesmereUI's, Blizzard's - which ElvUI skins - and Questie's)
-- both add those mobs to QuickTarget, and the mobs a quest added leave by
-- themselves when their objective is done or the quest leaves your log.
--
-- Where the mobs come from, best first:
--   1. QuestieDB (optional): the quest's kill and kill-credit objectives by
--      NPC, and for collect objectives the few NPCs most likely to drop the
--      item (by drop rate).
--   2. Text, when QuestieDB is missing or knows nothing for the quest:
--      "X slain: 0/8" objective lines, "Wanted: X" titles, and "Kill/Slay N X"
--      in the objective text. With QuestieDB loaded, names found this way are
--      checked against its NPC names (singular forms too).
---------------------------------------------------------------------------
local _, ns = ...

local QUESTIEDB_CONTRACT = 5
local MAX_DROPPERS = 3      -- per collect objective
local MAX_KILL_CREDIT = 4   -- per kill-credit objective (they can list dozens)
local MAX_TARGETS = 10      -- per quest; the find macro has room for about 20

---------------------------------------------------------------------------
-- QuestieDB (optional)
---------------------------------------------------------------------------
local dbChecked, db

local function DB()
	if dbChecked then return db end
	dbChecked = true
	local lib = rawget(_G, "LibQuestieDB")
	if lib and type(lib.RequireContract) == "function" and lib.RequireContract(QUESTIEDB_CONTRACT) then
		db = lib
	end
	return db
end

function ns.HasQuestieDB() return DB() ~= nil end

local function Read(entity, field, id)
	local lib = DB()
	local getter = lib and lib[entity] and lib[entity][field]
	if not getter then return nil end
	local ok, value = pcall(getter, id)
	return ok and value or nil
end

-- NPC name lookups need QuestieDB's name index: one pass over every NPC. It's
-- built a slice per frame after login so it never hitches; until it's ready,
-- text-found names are used without checking.
local nameIndexReady = false

local function BuildNameIndex()
	local lib = DB()
	if not (lib and lib.Npc and lib.Npc.BuildNameIndexAsync) then return end
	local co = coroutine.create(function() lib.Npc.BuildNameIndexAsync(400) end)
	C_Timer.NewTicker(0, function(ticker)
		local ok = coroutine.resume(co)
		if not ok or coroutine.status(co) == "dead" then
			ticker:Cancel()
			nameIndexReady = ok
		end
	end)
end

local function IsNpcName(name)
	if not nameIndexReady then return nil end
	local ok, ids = pcall(DB().Npc.IdsByName, name)
	return ok and ids ~= nil
end

---------------------------------------------------------------------------
-- Drop rates: QuestieDB ships them as Lua source, one block per item. Only
-- the block for the item asked about is cut out and read.
---------------------------------------------------------------------------
local dropRates = {}

local function DropRates(itemID)
	if dropRates[itemID] ~= nil then return dropRates[itemID] or nil end
	local rates = false
	local lib = DB()
	local mod = lib and lib.Support and lib.Support.Get and lib.Support.Get("QuestieClassicItemDrops")
	for _, key in ipairs({ "wowheadData", "cmangosData" }) do
		local src = mod and mod[key]
		if type(src) == "string" then
			local head = "\n    [" .. itemID .. "] = {"
			local s = src:find(head, 1, true)
			if s then
				local e = src:find("\n    }", s + #head, true) or #src
				rates = {}
				for npc, pct in src:sub(s + #head, e):gmatch("%[(%d+)%]%s*=%s*([%d%.]+)") do
					rates[tonumber(npc)] = tonumber(pct)
				end
				break
			end
		end
	end
	dropRates[itemID] = rates
	return rates or nil
end

---------------------------------------------------------------------------
-- Text heuristics
---------------------------------------------------------------------------

-- "Wolves" -> "Wolf", "Harpies" -> "Harpy", "Bandits" -> "Bandit": names
-- in objective text are often plural; the NPC is singular.
local function Singulars(name)
	local out = {}
	local function add(s) if s ~= name then out[#out + 1] = s end end
	-- Most likely form first: it's the guess used when nothing can be checked.
	if name:find("men$") then add((name:gsub("men$", "man"))) end
	if name:find("ves$") then add((name:gsub("ves$", "f"))) end
	if name:find("ies$") then add((name:gsub("ies$", "y"))) end
	if name:find("s$") and not name:find("ss$") then add((name:gsub("s$", ""))) end
	if name:find("es$") then add((name:gsub("es$", ""))) end
	return out
end

--- The NPC name to track for a name found in text: itself or a singular form
--- QuestieDB knows. Without a check available, the best guess.
local function ResolveName(name, plural)
	name = strtrim(name or ""):gsub("^[Tt]he ", "")
	if name == "" or #name < 3 then return nil end
	local known = IsNpcName(name)
	if known then return name end
	local forms = plural and Singulars(name) or {}
	for _, form in ipairs(forms) do
		if IsNpcName(form) then return form end
	end
	if known == false then return nil end -- checked and unknown
	-- No index: a plural guess still finds the mob, since /tar matches part of a name.
	return forms[1] or name
end

-- "%s slain: %d/%d" in the client's language, as a pattern.
local slainPattern
do
	local fmt = rawget(_G, "QUEST_MONSTERS_KILLED")
	if type(fmt) ~= "string" then fmt = "%s slain: %d/%d" end
	-- Positional specifiers ("%1$s slain: %2$d/%3$d") -> plain ones.
	fmt = fmt:gsub("%%(%d+)%$", "%%")
	-- Escape every magic character, % included, then turn the escaped
	-- "%%s" / "%%d" back into captures.
	local p = fmt:gsub("[%%%(%)%.%+%-%*%?%[%]%^%$]", "%%%0")
	p = p:gsub("%%%%s", "(.+)"):gsub("%%%%d", "%%d+")
	p = "^" .. p .. "$"
	-- A client string this still can't handle falls back to the English lines below.
	if pcall(string.match, "", p) then slainPattern = p end
end

--- Mob names from a "monster" objective line of the quest log.
local function NameFromObjectiveLine(text)
	if not text then return nil end
	local name = (slainPattern and text:match(slainPattern))
		or text:match("^(.-) slain: %d+/%d+$")
		or text:match("^(.-) killed: %d+/%d+$")
		or text:match("^(.-): %d+/%d+$")
	return name
end

-- "Kill 10 Kobold Vermin and 8 Kobold Workers." -> Kobold Vermin, Kobold Workers
local VERBS = { "[Kk]ill", "[Ss]lay", "[Dd]estroy", "[Dd]efeat", "[Hh]unt down", "[Hh]unt" }
local SMALL = { of = true, the = true, ["'s"] = true }

local function NamesFromText(text, out)
	if type(text) ~= "string" then return end
	-- The clause pattern needs an end mark; objective text often has none.
	text = text .. "."
	for _, verb in ipairs(VERBS) do
		for rest in text:gmatch(verb .. "%s+(.-)[%.;!\n]") do
			for part in (rest .. ","):gsub("%s+and%s+", ","):gmatch("([^,]+),") do
				part = strtrim(part):gsub("^%d+%s+", ""):gsub("^[Tt]he%s+", ""):gsub("^an?%s+", "")
				-- The leading run of capitalized words ("Riverpaw Gnoll Brutes").
				local words = {}
				for word in part:gmatch("%S+") do
					if word:find("^%u") or (SMALL[word] and #words > 0) then
						words[#words + 1] = word
					else
						break
					end
				end
				while #words > 0 and SMALL[words[#words]] do words[#words] = nil end
				if #words > 0 then
					out[#out + 1] = { name = table.concat(words, " "), plural = true }
				end
			end
		end
	end
end

---------------------------------------------------------------------------
-- A quest's targets
---------------------------------------------------------------------------

--- The quest log's objectives as { text, type, finished }.
local function LogObjectives(questID)
	local ok, objectives = pcall(C_QuestLog.GetQuestObjectives, questID)
	return ok and objectives or {}
end

--- Is the log objective whose text mentions `key` finished? nil when none matches.
local function ObjectiveFinished(questID, key)
	if not key then return nil end
	local lkey = key:lower()
	for _, obj in ipairs(LogObjectives(questID)) do
		if obj.text and obj.text:lower():find(lkey, 1, true) then
			return obj.finished and true or false
		end
	end
	return nil
end

local function Droppers(itemID, questZone)
	local npcs = Read("Item", "npcDrops", itemID)
	if not npcs or #npcs == 0 then return {} end
	local rates = DropRates(itemID) or {}
	local list = {}
	for _, npc in ipairs(npcs) do
		local spawns = Read("Npc", "spawns", npc)
		local inZone = questZone and spawns and spawns[questZone] ~= nil
		list[#list + 1] = { id = npc, rate = rates[npc] or 0, inZone = inZone and 1 or 0 }
	end
	table.sort(list, function(a, b)
		if a.rate ~= b.rate then return a.rate > b.rate end
		if a.inZone ~= b.inZone then return a.inZone > b.inZone end
		return a.id < b.id
	end)
	return list
end

--- { { name, key, via } } for the quest; key is the objective text that
--- tells when this mob is no longer needed. Finished objectives are left out
--- unless `all` is set.
local function Targets(questID, all)
	local out, seen = {}, {}
	local function add(name, key, via)
		if not name or #out >= MAX_TARGETS then return end
		local l = name:lower()
		if seen[l] then return end
		if not all and ObjectiveFinished(questID, key) then return end
		seen[l] = true
		out[#out + 1] = { name = name, key = key, via = via }
	end

	-- 1. QuestieDB objectives.
	local objectives = Read("Quest", "objectives", questID)
	if objectives then
		for _, o in ipairs(objectives[1] or {}) do -- { npcID, text?, count }
			local name = Read("Npc", "name", o[1])
			add(name, o[2] or name, "kill")
		end
		for _, o in ipairs(objectives[5] or {}) do -- { {npcIDs}, rootNpc, text?, count }
			local root = Read("Npc", "name", o[2])
			local key = o[3] or root
			local n = 0
			for _, npc in ipairs(o[1] or {}) do
				if n >= MAX_KILL_CREDIT then break end
				local before = #out
				add(Read("Npc", "name", npc), key, "kill")
				if #out > before then n = n + 1 end
			end
		end
		local zone = Read("Quest", "zoneOrSort", questID)
		zone = zone and zone > 0 and zone or nil
		for _, o in ipairs(objectives[3] or {}) do -- { itemID, text?, count }
			local itemName = Read("Item", "name", o[1])
			local key = o[2] or itemName
			local n = 0
			for _, d in ipairs(Droppers(o[1], zone)) do
				if n >= MAX_DROPPERS then break end
				local before = #out
				add(Read("Npc", "name", d.id), key, itemName and ("drops " .. itemName) or "drop")
				if #out > before then n = n + 1 end
			end
		end
	end

	-- 2. Text, for whatever QuestieDB didn't cover.
	for _, obj in ipairs(LogObjectives(questID)) do
		if obj.type == "monster" then
			local name = NameFromObjectiveLine(obj.text)
			if name and (all or not obj.finished) then add(ResolveName(name, false), name, "kill") end
		end
	end
	local title = C_QuestLog.GetTitleForQuestID(questID) or Read("Quest", "name", questID)
	local wanted = title and (title:match("^[Ww]anted:%s*(.-)[!%.]*$") or title:match("^[Bb]ounty:%s*(.-)[!%.]*$"))
	if wanted then add(ResolveName(wanted, false), nil, "wanted") end

	local found = {}
	for _, line in ipairs(Read("Quest", "objectivesText", questID) or {}) do NamesFromText(line, found) end
	local logIndex = C_QuestLog.GetLogIndexForQuestID(questID)
	if logIndex and GetQuestLogQuestText then
		local ok, _, objectiveText = pcall(GetQuestLogQuestText, logIndex)
		if ok then NamesFromText(objectiveText, found) end
	end
	for _, f in ipairs(found) do
		local name = ResolveName(f.name, f.plural)
		if name then add(name, f.name, "kill") end
	end
	return out
end
ns.QuestTargets = Targets

---------------------------------------------------------------------------
-- Tracking a quest
---------------------------------------------------------------------------
local keys = {} -- questID -> { [lowercase name] = objective key }, for cleanup

local function QuestTitle(questID)
	return C_QuestLog.GetTitleForQuestID(questID) or Read("Quest", "name", questID) or ("Quest " .. questID)
end

function ns.IsQuestTracked(questID)
	return ns.QuestTargetsTracked(questID) ~= nil
end

function ns.TrackQuest(questID)
	local targets = Targets(questID)
	if #targets == 0 then
		ns.Print(QuestTitle(questID) .. ": nothing left to kill for this quest.")
		return
	end
	local names, map = {}, keys[questID] or {}
	for _, t in ipairs(targets) do
		names[#names + 1] = t.name
		map[t.name:lower()] = t.key or false
	end
	keys[questID] = map
	ns.AddQuestTargets(questID, names)
	ns.Print(("Tracking %s for %s."):format(table.concat(names, ", "), QuestTitle(questID)))
end

function ns.UntrackQuest(questID)
	ns.RemoveQuestTargets(questID)
	keys[questID] = nil
end

function ns.ToggleQuest(questID)
	if ns.IsQuestTracked(questID) then ns.UntrackQuest(questID) else ns.TrackQuest(questID) end
end

-- Drop what a finished objective or a finished/abandoned quest no longer needs.
local function Cleanup()
	for questID, map in pairs(keys) do
		local names = ns.QuestTargetsTracked(questID)
		if not names then
			keys[questID] = nil
		elseif not C_QuestLog.GetLogIndexForQuestID(questID) or C_QuestLog.IsComplete(questID) then
			ns.UntrackQuest(questID)
		else
			local done = {}
			for _, name in ipairs(names) do
				if ObjectiveFinished(questID, map[name:lower()] or nil) then done[#done + 1] = name end
			end
			if #done > 0 then ns.RemoveQuestTargets(questID, done) end
		end
	end
end

---------------------------------------------------------------------------
-- Tooltip shared by both buttons
---------------------------------------------------------------------------
local function QuestTooltip(owner, questID)
	GameTooltip:SetOwner(owner, "ANCHOR_RIGHT")
	GameTooltip:SetText(QuestTitle(questID), 1, 0.82, 0, 1, true)
	local tracked = ns.IsQuestTracked(questID)
	local targets = tracked and {} or Targets(questID)
	if tracked then
		for _, name in ipairs(ns.QuestTargetsTracked(questID)) do targets[#targets + 1] = { name = name } end
		GameTooltip:AddLine("Tracking in QuickTarget:", 1, 1, 1)
	elseif #targets > 0 then
		GameTooltip:AddLine("Adds to QuickTarget:", 1, 1, 1)
	end
	for _, t in ipairs(targets) do
		GameTooltip:AddDoubleLine("  " .. t.name, t.via and t.via ~= "kill" and t.via or "",
			0.9, 0.9, 0.9, 0.6, 0.6, 0.6)
	end
	GameTooltip:AddLine(" ")
	if #targets == 0 then
		if C_QuestLog.IsComplete(questID) then
			GameTooltip:AddLine("All objectives are done; nothing to track.", 1, 0.5, 0.25, true)
		else
			GameTooltip:AddLine("No mobs found for this quest.", 1, 0.5, 0.25, true)
		end
	elseif tracked then
		GameTooltip:AddLine("Click: stop tracking these", 0, 0.8, 1)
	else
		GameTooltip:AddLine("Click: track these", 0, 0.8, 1)
		GameTooltip:AddLine("Each one leaves the tracker when its objective is done.", 0.6, 0.6, 0.6, true)
	end
	if not DB() then
		GameTooltip:AddLine("QuestieDB isn't loaded: mobs come from the quest text only, and "
			.. "item drops aren't found.", 1, 0.5, 0.25, true)
	end
	GameTooltip:Show()
end

---------------------------------------------------------------------------
-- Quest log details: "Track this quest"
---------------------------------------------------------------------------
local detailsButton

local function DetailsFrame()
	local qm = rawget(_G, "QuestMapFrame")
	return qm and (qm.DetailsFrame or (qm.QuestsFrame and qm.QuestsFrame.DetailsFrame))
end

local function ShownQuest()
	local det = DetailsFrame()
	local id = det and det.questID
	if not id or id == 0 then id = C_QuestLog.GetSelectedQuest() end
	return id and id > 0 and id or nil
end

local function UpdateDetailsButton()
	local b = detailsButton
	if not b then return end
	local questID = ShownQuest()
	b.questID = questID
	if not questID then b:Hide() return end
	local tracked = ns.IsQuestTracked(questID)
	local any = tracked or #Targets(questID) > 0
	b.text:SetText(tracked and "Stop tracking" or "Track this quest")
	b.icon:SetDesaturated(not any)
	b.text:SetTextColor(any and 1 or 0.5, any and 0.82 or 0.5, any and 0 or 0.5)
	b:SetWidth(b.text:GetStringWidth() + 26)
	b:Show()
	if GameTooltip:IsOwned(b) then QuestTooltip(b, questID) end
end

local function CreateDetailsButton()
	if detailsButton then return end
	local det = DetailsFrame()
	if not det then return end
	local parent = det.BackFrame or det
	local b = CreateFrame("Button", "QuickTargetQuestButton", parent)
	b:SetHeight(20)
	b:SetFrameLevel(parent:GetFrameLevel() + 5)
	b:SetPoint("RIGHT", parent, "RIGHT", -8, 0)
	if parent == det then
		b:ClearAllPoints()
		b:SetPoint("TOPRIGHT", det, "TOPRIGHT", -8, -6)
	end
	b.icon = b:CreateTexture(nil, "ARTWORK")
	b.icon:SetSize(18, 18)
	b.icon:SetPoint("LEFT")
	b.icon:SetTexture(ns.APP_ICON)
	b.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
	b.text = b:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
	b.text:SetPoint("LEFT", b.icon, "RIGHT", 4, 0)
	b:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")
	b:SetScript("OnClick", function(self)
		if self.questID then ns.ToggleQuest(self.questID) end
	end)
	b:SetScript("OnEnter", function(self) if self.questID then QuestTooltip(self, self.questID) end end)
	b:SetScript("OnLeave", function() GameTooltip:Hide() end)
	detailsButton = b

	det:HookScript("OnShow", UpdateDetailsButton)
	if type(rawget(_G, "QuestMapFrame_ShowQuestDetails")) == "function" then
		hooksecurefunc("QuestMapFrame_ShowQuestDetails", function() C_Timer.After(0, UpdateDetailsButton) end)
	end
	UpdateDetailsButton()
end

---------------------------------------------------------------------------
-- Quest trackers: a Hunter's Mark in each quest's use-item slot
--
--   EllesmereUI's tracker  its public row hook reserves a column right of the
--                          title, next to the item buttons
--   Blizzard's tracker     (what ElvUI and most UIs skin) the block's
--                          ItemButton spot, or just left of the item
--   Questie's tracker      the item column left of the title, or right of the
--                          title when the quest has an item there already
--
-- Buttons are plain (insecure) frames. They may anchor to the secure item
-- buttons, never the other way round, so nothing here is blocked in combat.
---------------------------------------------------------------------------
local buttons = setmetatable({}, { __mode = "k" }) -- host frame -> our button

local function MarkButton(host)
	local b = buttons[host]
	if b then return b end
	b = CreateFrame("Button", nil, host)
	b.border = b:CreateTexture(nil, "BACKGROUND")
	b.border:SetPoint("TOPLEFT", -1, 1)
	b.border:SetPoint("BOTTOMRIGHT", 1, -1)
	b.border:SetColorTexture(1, 0.82, 0, 0.9)
	b.icon = b:CreateTexture(nil, "ARTWORK")
	b.icon:SetAllPoints()
	b.icon:SetTexture(ns.APP_ICON)
	b.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
	b:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")
	b:SetScript("OnClick", function(self) if self.questID then ns.ToggleQuest(self.questID) end end)
	b:SetScript("OnEnter", function(self) if self.questID then QuestTooltip(self, self.questID) end end)
	b:SetScript("OnLeave", function() GameTooltip:Hide() end)
	buttons[host] = b
	return b
end

-- What each quest offers, so a tracker render doesn't redo the search.
-- Wiped whenever the quest log changes.
local hasTargets = {}

--- Set a host's button up for this quest. Returns it when it should be placed
--- and shown, or nil after hiding it (no quest, or nothing to track).
local function PrepareMark(host, questID)
	local b = MarkButton(host)
	b.questID = questID
	if type(questID) ~= "number" then b:Hide() return nil end
	local tracked = ns.IsQuestTracked(questID)
	if hasTargets[questID] == nil then hasTargets[questID] = #Targets(questID) > 0 end
	if not (tracked or hasTargets[questID]) then b:Hide() return nil end
	b.icon:SetDesaturated(not tracked)
	b.icon:SetAlpha(tracked and 1 or 0.6)
	b.border:SetShown(tracked)
	return b
end

-- EllesmereUI ----------------------------------------------------------------
local EUI_SIZE = 14

local function EUIRow(slot, questID)
	local b = PrepareMark(slot, questID)
	if not b then return end
	b:SetSize(EUI_SIZE, EUI_SIZE)
	b:ClearAllPoints()
	b:SetPoint("TOPLEFT", slot, "TOPLEFT", 3, 0)
	b:Show()
end

-- Blizzard -------------------------------------------------------------------
local BLIZZARD_TRACKERS = { "QuestObjectiveTracker", "CampaignQuestObjectiveTracker" }
local hookedTrackers = {}

-- EllesmereUI's own tracker mutes Blizzard's (alpha 0, click-through): our
-- buttons must not sit there invisible and clickable.
local function BlizzardTrackerVisible()
	local otf = rawget(_G, "ObjectiveTrackerFrame")
	return otf ~= nil and otf:IsShown() and otf:GetAlpha() > 0
end

local function BlizzardBlock(block)
	if type(block) ~= "table" or not block.GetObjectType then return end
	local b = PrepareMark(block, BlizzardTrackerVisible() and block.id or nil)
	if not b then return end
	local item = block.ItemButton or block.itemButton
	b:ClearAllPoints()
	if item and item:IsShown() then
		local w = item:GetWidth()
		b:SetSize(w, w)
		b:SetPoint("TOPRIGHT", item, "TOPLEFT", -3, 0)
	else
		b:SetSize(20, 20)
		b:SetPoint("TOPRIGHT", block, "TOPRIGHT", 0, 0)
	end
	b:Show()
end

local function EachBlizzardBlock(fn)
	for _, tracker in ipairs(hookedTrackers) do
		for _, byTemplate in pairs(tracker.usedBlocks or {}) do
			if type(byTemplate) == "table" then
				for _, block in pairs(byTemplate) do fn(block) end
			end
		end
	end
end

local function HookBlizzard()
	for _, name in ipairs(BLIZZARD_TRACKERS) do
		local tracker = rawget(_G, name)
		if tracker and tracker.AddBlock and not hookedTrackers[tracker] then
			hookedTrackers[tracker] = true
			hookedTrackers[#hookedTrackers + 1] = tracker
			hooksecurefunc(tracker, "AddBlock", function(_, block) BlizzardBlock(block) end)
		end
	end
end

-- Questie --------------------------------------------------------------------
local function QuestieModule(name)
	local loader = rawget(_G, "QuestieLoader")
	if not (rawget(_G, "Questie") and loader and loader._modules) then return nil end
	return loader._modules[name]
end

--- Does this Questie title line show a quest item button?
local function QuestieItemOn(line)
	if line.altButton and line.altButton:IsShown() and line.altButton:GetParent() == line then return true end
	for i = 1, 100 do
		local btn = _G["Questie_ItemButton" .. i]
		if not btn then break end
		if btn:GetParent() == line and btn:IsShown() then return true end
	end
	return false
end

local function QuestieLines()
	local pool, layout = QuestieModule("TrackerLinePool"), QuestieModule("TrackerLayout")
	if not (pool and pool.ForEachQuestTitleLine and layout and layout.GetMargins) then return end
	local ok, margins = pcall(layout.GetMargins)
	if not ok or type(margins) ~= "table" then return end
	local size = margins.itemButtonSize or 20
	-- Lines Questie reused for zones or objectives keep our old button: hide first.
	for host, b in pairs(buttons) do
		if host.mode ~= nil and host.mode ~= "quest" then b:Hide() end
	end
	pool.ForEachQuestTitleLine(function(line)
		local quest = line:IsShown() and line.Quest
		local b = PrepareMark(line, quest and quest.Id)
		if not b then return end
		b:SetSize(size, size)
		b:ClearAllPoints()
		if QuestieItemOn(line) then
			b:SetPoint("TOPLEFT", line.label or line, "TOPRIGHT", 4, 1)
		else
			b:SetPoint("TOPLEFT", line, "TOPLEFT", margins.itemButtonLeft or 0, 1)
		end
		b:Show()
	end)
end

local questieHooked = false
local function HookQuestie()
	if questieHooked then return end
	local tracker = QuestieModule("QuestieTracker")
	if not (tracker and tracker.Update) then return end
	questieHooked = true
	local queued = false
	hooksecurefunc(tracker, "Update", function()
		-- Update throttles and may finish its layout a moment later.
		if queued then return end
		queued = true
		C_Timer.After(0.2, function()
			queued = false
			QuestieLines()
		end)
	end)
end

-- All ------------------------------------------------------------------------
local function RefreshTrackers()
	local refresh = EllesmereUI and EllesmereUI.RefreshQuestTrackerRows
	if refresh and ns.euiHooked then refresh() end
	EachBlizzardBlock(BlizzardBlock)
	if questieHooked then QuestieLines() end
end

local function HookTrackers()
	if EllesmereUI and EllesmereUI.RegisterQuestTrackerRow and not ns.euiHooked then
		ns.euiHooked = EllesmereUI.RegisterQuestTrackerRow("QuickTarget", EUIRow, EUI_SIZE + 4)
	end
	HookBlizzard()
	HookQuestie()
end

---------------------------------------------------------------------------
-- Wiring
---------------------------------------------------------------------------
local pending = false
local function OnQuestLog()
	if pending then return end
	pending = true
	C_Timer.After(0.3, function()
		pending = false
		wipe(hasTargets)
		Cleanup()
		UpdateDetailsButton()
		RefreshTrackers()
	end)
end

-- QuickTarget.lua calls this on every change to the tracked list.
ns.OnListChanged = function()
	UpdateDetailsButton()
	RefreshTrackers()
end

local events = CreateFrame("Frame")
for _, e in ipairs({ "PLAYER_LOGIN", "PLAYER_ENTERING_WORLD", "ADDON_LOADED", "QUEST_LOG_UPDATE",
	"QUEST_REMOVED", "QUEST_TURNED_IN", "QUEST_ACCEPTED" }) do
	if not (C_EventUtils and C_EventUtils.IsEventValid) or C_EventUtils.IsEventValid(e) then
		events:RegisterEvent(e)
	end
end
events:SetScript("OnEvent", function(_, event, arg1)
	if event == "PLAYER_LOGIN" then
		BuildNameIndex()
		CreateDetailsButton()
		HookTrackers()
	elseif event == "PLAYER_ENTERING_WORLD" then
		-- Questie starts its tracker a little after login.
		C_Timer.After(3, function()
			HookTrackers()
			RefreshTrackers()
		end)
	elseif event == "ADDON_LOADED" then
		-- The world map (with its quest log) and Blizzard's tracker load on demand.
		if arg1 == "Blizzard_WorldMap" then CreateDetailsButton() end
		if arg1 == "Blizzard_ObjectiveTracker" then HookBlizzard() end
	else
		OnQuestLog()
	end
end)
