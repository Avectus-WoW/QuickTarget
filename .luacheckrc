-- luacheck config for QuickTarget (WoW Forever, Interface 16001)
-- Run from this folder:  luacheck .
std = "lua51"
max_line_length = false
exclude_files = { ".luacheckrc", "Libs/" }

-- Globals this addon defines
globals = {
    "QuickTargetDB",
    "BINDING_HEADER_QUICKTARGET",
    "SLASH_QUICKTARGET1",
    "SlashCmdList",
    "QuickTarget_OnAddonCompartmentClick",
}

-- WoW API and FrameXML globals the addon reads
read_globals = {
	"GetFileIDFromPath", "GetMacroIndexByName", "GetMacroBody", "EditMacro", "CreateMacro",
    "C_AddOns", "issecretvalue",
    "strtrim", "wipe",
    "C_Spell", "C_SpellBook", "C_Timer", "Enum",
    "CreateFrame", "UIParent", "GameTooltip", "DEFAULT_CHAT_FRAME", "InCombatLockdown", "IsShiftKeyDown",
    "BOOKTYPE_SPELL", "GetNumSpellTabs", "GetSpellTabInfo", "GetSpellBookItemInfo", "GetSpellBookItemName",
    "GetSpellInfo", "GetSpellPowerCost", "IsAutoRepeatSpell", "IsHarmfulSpell", "IsPassiveSpell",
    "GetRaidTargetIndex", "SetRaidTargetIconTexture",
    "UnitCanAttack", "UnitClass", "UnitExists", "UnitIsDead", "UnitName",
    "Settings", "InterfaceOptions_AddCategory", "InterfaceOptionsFrame_OpenToCategory",
    "LibStub",

    -- Quests (Quests.lua)
    "C_QuestLog", "C_EventUtils", "GetQuestLogQuestText", "hooksecurefunc", "EllesmereUI",
}
