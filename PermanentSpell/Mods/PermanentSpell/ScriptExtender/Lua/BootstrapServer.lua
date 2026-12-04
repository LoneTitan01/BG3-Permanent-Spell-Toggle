-- Permanent Spell
-- Every playable character gets the PermanentSpell_Toggle passive. While a caster has it toggled on,
-- Until Long Rest statuses from spells they cast on a party member are swapped for their permanent
-- copies (PERMSPELL_<status>, see Shared.lua), which long rests do not remove.
-- To stay clear of story and cutscene statuses, a status is only swapped when the game says which
-- spell created it, the toggled caster started casting that spell moments ago, and that spell's own
-- data applies the status until long rest. Swaps and cantrip changes wait until dialogues end.
-- Anyone carrying a permanent copy gets the End Permanent Spells cantrip, which removes only those
-- copies. The toggle only decides what happens at cast time: switching it on or off never changes
-- spells that are already active.
-- Statuses that are used up when they trigger (Death Ward) still are: when the downed status that
-- removes the original lands, the permanent copy is removed too (see ConsumedBy in Shared.lua).

Ext.Require("Shared.lua")

local S = PermanentSpell
local get, stat = S.get, S.stat

local ModuleUUID = "92193c79-05ee-4f53-bd95-b530316b0a59"
local PASSIVE = "PermanentSpell_Toggle"
local MARKER = "PERMANENT_SPELL_ACTIVE"
local CANTRIP = "PermanentSpell_EndPermanentSpells"
-- How long after starting a cast its statuses still count (projectiles, multi-target casts).
local CAST_WINDOW_MS = 30000
-- Wait after a status lands before swapping it, so the game finishes applying it first.
local SWAP_DELAY_MS = 150

-- Used by the old restore-after-rest version. Kept registered so old saves load; cleared on load.
Ext.Vars.RegisterModVariable(ModuleUUID, "Records", {
    Server = true, WriteableOnServer = true, Persistent = true
})

-- Osiris names objects "<name>_<uuid>"; this keys on the bare UUID.
local function uuid(object)
    if type(object) ~= "string" then return nil end
    local id = object:match("%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$")
    if not id or id == "00000000-0000-0000-0000-000000000000" then return nil end
    return id:lower()
end

local function liveStatuses(target)
    local entity = Ext.Entity.Get(target)
    return entity and get(entity, "ServerCharacter", "StatusManager", "Statuses")
end

local function liveStatus(target, statusId)
    local list = liveStatuses(target)
    if not list then return nil end
    local ok, result = pcall(function()
        for _, status in pairs(list) do
            if status.StatusId == statusId then return status end
        end
    end)
    if ok then return result end
    return nil
end

local function causeUuid(cause)
    if cause == nil then return nil end
    local id = get(cause, "Uuid", "EntityUuid")
    if not id then
        local ok, entity = pcall(Ext.Entity.Get, cause)
        id = ok and entity and get(entity, "Uuid", "EntityUuid")
    end
    return uuid(id)
end

-- Every status on the target as {id, caster}.
local function statusList(target)
    local list = liveStatuses(target)
    local found = {}
    if not list then return found end
    pcall(function()
        for _, status in pairs(list) do found[#found + 1] = {status.StatusId, status.Cause} end
    end)
    for _, entry in ipairs(found) do entry[2] = causeUuid(entry[2]) end
    return found
end

-- nil when the toggle state cannot be read.
local function passiveToggledOn(character)
    local entity = Ext.Entity.Get(character)
    local passives = entity and get(entity, "PassiveContainer", "Passives")
    if not passives then return nil end
    local ok, result = pcall(function()
        for _, item in pairs(passives) do
            local passive = item.Passive
            if passive and passive.PassiveId == PASSIVE then return passive.ToggledOn == true end
        end
        return nil
    end)
    if ok then return result end
    return nil
end

local function isToggled(character)
    if not character then return false end
    if Osi.HasActiveStatus(character, MARKER) == 1 then return true end
    return passiveToggledOn(character) == true
end

local function isPartyCharacter(target)
    return Osi.IsCharacter(target) == 1 and Osi.IsPartyMember(target, 0) == 1
end

local function spellsOf(live)
    local names = {}
    for _, key in ipairs({"Prototype", "OriginatorPrototype"}) do
        local name = get(live, "SourceSpell", key)
        if type(name) == "string" and name ~= "" then names[#names + 1] = name end
    end
    return names
end

-- Returns the spell when this status came from a spell that applies it until long rest. Statuses the
-- game does not tie to a spell (story, cutscene and scripted statuses) never qualify.
local function qualifyingSpell(target, statusId)
    S.EnsureCopies()
    if statusId == MARKER or S.isPermanentCopy(statusId) or not S.Copies[statusId] then return nil end
    local data = stat(statusId)
    if not data or S.hasFlag(get(data, "StatusPropertyFlags"), "IgnoreResting") then return nil end
    local live = liveStatus(target, statusId)
    if not live then return nil end
    local lifetime = tonumber(get(live, "LifeTime"))
    if lifetime and lifetime >= 0 then return nil end
    for _, spell in ipairs(spellsOf(live)) do
        if S.spellMakesPermanent(spell, statusId) and not S.isConcentration(spell) then return spell end
    end
    return nil
end

-- Osiris databases are nil until the story is bound.
local function players()
    local list = {}
    local ok, rows = pcall(function() return Osi.DB_Players:Get(nil) end)
    if ok and rows then
        for _, row in pairs(rows) do
            local id = uuid(row[1])
            if id then list[#list + 1] = id end
        end
    end
    return list
end

-- recentCasts[caster][spell] = time a toggled caster started casting it.
local recentCasts = {}

local function now()
    return Ext.Utils.MonotonicTime()
end

-- Matches a spell to its upcast variants (Target_Aid vs Target_Aid_3).
local function sameSpell(a, b)
    return a == b or a:sub(1, #b + 1) == b .. "_" or b:sub(1, #a + 1) == a .. "_"
end

-- True when this caster, with the toggle on, started casting this spell within the cast window.
local function castByToggled(caster, spell)
    local casts = recentCasts[caster]
    if not casts then return false end
    local time = now()
    for name, started in pairs(casts) do
        if time - started > CAST_WINDOW_MS then
            casts[name] = nil
        elseif sameSpell(name, spell) then
            return true
        end
    end
    return false
end

-- Dialogues and cutscenes (including night camp scenes) shuffle many statuses; stay out of the way.
local activeDialogs = {}
local pendingCantrips = {}
local pendingSwaps = {}
local pendingLeft = {}    -- characters who left the party mid-dialogue

local function inDialog()
    return next(activeDialogs) ~= nil
end

-- Gives the cantrip to characters carrying a permanent spell and takes it from everyone else.
local function refreshCantrip(target)
    if inDialog() then
        pendingCantrips[target] = true
        return
    end
    if not Ext.Entity.Get(target) or not isPartyCharacter(target) then return end
    local has = false
    for _, entry in ipairs(statusList(target)) do
        if S.Originals[entry[1]] then has = true break end
    end
    local known = Osi.HasSpell(target, CANTRIP) == 1
    if has and not known then
        Osi.AddSpell(target, CANTRIP, 0, 0)
    elseif not has and known then
        Osi.RemoveSpell(target, CANTRIP, 0)
    end
end

-- Status events fire before the status list settles, so check a moment later.
local function refreshCantripSoon(target)
    Ext.Timer.WaitFor(200, function() refreshCantrip(target) end)
end

local function makePermanent(target, statusId, caster)
    local copy = S.Copies[statusId]
    if not copy then return end
    Osi.RemoveStatus(target, statusId)
    Osi.ApplyStatus(target, copy, -1, 1, caster)
end

-- Swaps a status a moment after it lands, once the game is done applying it, re-checking first.
local function swapLater(target, statusId, caster, spell)
    Ext.Timer.WaitFor(SWAP_DELAY_MS, function()
        if inDialog() then
            pendingSwaps[#pendingSwaps + 1] = {target, statusId, caster, spell}
            return
        end
        if not Ext.Entity.Get(target) or Osi.HasActiveStatus(target, statusId) ~= 1 then return end
        if qualifyingSpell(target, statusId) ~= spell then return end
        makePermanent(target, statusId, caster)
    end)
end

-- Earlier versions also made shape changes and similar states permanent. Turn any of those still on
-- the party back into normal Until Long Rest statuses so they end at the next long rest.
local pendingCleanup = false

local function cleanUnsafe()
    if inDialog() then
        pendingCleanup = true
        return
    end
    pendingCleanup = false
    for _, player in ipairs(players()) do
        for _, entry in ipairs(statusList(player)) do
            local original = S.Unsafe[entry[1]]
            if original then
                Osi.RemoveStatus(player, entry[1])
                Osi.ApplyStatus(player, original, -1, 1, entry[2] or player)
            end
        end
        refreshCantripSoon(player)
    end
end

local function flushPending()
    if pendingCleanup then cleanUnsafe() end
    local swaps = pendingSwaps
    pendingSwaps = {}
    for _, swap in ipairs(swaps) do swapLater(swap[1], swap[2], swap[3], swap[4]) end
    local cantrips = pendingCantrips
    pendingCantrips = {}
    for target in pairs(cantrips) do refreshCantripSoon(target) end
    local left = pendingLeft
    pendingLeft = {}
    for id in pairs(left) do
        if Ext.Entity.Get(id) and not isPartyCharacter(id) and Osi.HasSpell(id, CANTRIP) == 1 then
            Osi.RemoveSpell(id, CANTRIP, 0)
        end
    end
end

-- Removes every permanent spell from this mod on the target. Other permanent effects are untouched.
local function removePermanentSpells(target)
    for _, entry in ipairs(statusList(target)) do
        if S.Originals[entry[1]] then Osi.RemoveStatus(target, entry[1]) end
    end
    refreshCantripSoon(target)
end

-- A status like DEATH_WARD_DOWNED just landed: remove the permanent copies it uses up, the same way
-- its own OnApplyFunctors remove the original. Runs immediately, even mid-dialogue, so the
-- protection is spent exactly once just like the normal spell.
local function consumePermanentCopies(target, statusId)
    local copies = S.ConsumedBy[statusId]
    if not copies then return false end
    for copy in pairs(copies) do
        if Osi.HasActiveStatus(target, copy) == 1 then Osi.RemoveStatus(target, copy) end
    end
    return true
end

-- Saves from the old restore-after-rest version listed spells cast with the toggle on.
-- Make those permanent once, then forget the list.
local function migrateOldRecords()
    local vars = Ext.Vars.GetModVariables(ModuleUUID)
    local old = vars.Records
    if type(old) ~= "table" then return end
    for target, statuses in pairs(old) do
        if Ext.Entity.Get(target) then
            for statusId, caster in pairs(statuses) do
                -- Only statuses that can be tied to an Until Long Rest spell.
                if Osi.HasActiveStatus(target, statusId) == 1 and qualifyingSpell(target, statusId) then
                    makePermanent(target, statusId, caster)
                end
            end
        end
    end
    vars.Records = nil
end

local function ensurePassive(character)
    if not Ext.Entity.Get(character) then return end
    if Osi.HasPassive(character, PASSIVE) == 0 then Osi.AddPassive(character, PASSIVE) end
    -- Keep the marker in step with the toggle if something stripped it.
    if passiveToggledOn(character) == true and Osi.HasActiveStatus(character, MARKER) == 0 then
        Osi.ApplyStatus(character, MARKER, -1, 1, character)
    end
end

Ext.Osiris.RegisterListener("LevelGameplayStarted", 2, "after", function()
    activeDialogs, pendingSwaps, pendingCantrips, pendingLeft, recentCasts = {}, {}, {}, {}, {}
    pendingCleanup = false
    Ext.Timer.WaitFor(500, function()
        S.EnsureCopies()
        for _, player in ipairs(players()) do ensurePassive(player) end
        migrateOldRecords()
        cleanUnsafe()
        for _, player in ipairs(players()) do refreshCantripSoon(player) end
    end)
end)

Ext.Osiris.RegisterListener("CharacterJoinedParty", 1, "after", function(character)
    ensurePassive(character)
    local id = uuid(character)
    if id then refreshCantripSoon(id) end
end)

Ext.Osiris.RegisterListener("CharacterLeftParty", 1, "after", function(character)
    local id = uuid(character)
    if not id then return end
    if inDialog() then
        pendingLeft[id] = true
    elseif Osi.HasSpell(id, CANTRIP) == 1 then
        Osi.RemoveSpell(id, CANTRIP, 0)
    end
end)

Ext.Osiris.RegisterListener("RespecCompleted", 1, "after", function(character)
    ensurePassive(character)
    local id = uuid(character)
    if id then refreshCantripSoon(id) end
end)

Ext.Osiris.RegisterListener("StatusApplied", 4, "after", function(object, statusId, causee, _)
    local target = uuid(object)
    if not target then return end
    if statusId == MARKER then return end
    S.EnsureCopies()
    if consumePermanentCopies(target, statusId) then return end
    if S.Originals[statusId] then
        refreshCantripSoon(target)
        return
    end
    if not S.Copies[statusId] or not isPartyCharacter(object) then return end
    local caster = uuid(causee) or causeUuid(get(liveStatus(target, statusId), "Cause"))
    if not caster then return end
    local spell = qualifyingSpell(target, statusId)
    if spell and castByToggled(caster, spell) then swapLater(target, statusId, caster, spell) end
end)

Ext.Osiris.RegisterListener("StatusRemoved", 4, "after", function(object, statusId, _, _)
    local target = uuid(object)
    if target and S.Originals[statusId] then refreshCantripSoon(target) end
end)

Ext.Osiris.RegisterListener("UsingSpell", 5, "after", function(caster, spell, _, _, _)
    local id = uuid(caster)
    if not id or type(spell) ~= "string" or spell == CANTRIP then return end
    if not isToggled(id) then return end
    recentCasts[id] = recentCasts[id] or {}
    recentCasts[id][spell] = now()
end)

Ext.Osiris.RegisterListener("DialogStarted", 2, "after", function(_, instance)
    activeDialogs[instance] = true
end)

Ext.Osiris.RegisterListener("DialogEnded", 2, "after", function(_, instance)
    activeDialogs[instance] = nil
    if not inDialog() then Ext.Timer.WaitFor(500, flushPending) end
end)

Ext.Osiris.RegisterListener("CastedSpell", 5, "after", function(caster, spell, _, _, _)
    if spell ~= CANTRIP then return end
    local id = uuid(caster)
    if id then removePermanentSpells(id) end
end)
