--[[ SquizzFrames UnitFrames Icons

    Small state icons on the standalone unit frames:

      "combat"  the crossed-swords in-combat marker
      "leader"  the group leader crown, falling back to the assistant badge

    Both are offered on the PLAYER frame only. That restriction lives in
    UnitFramesPanel.lua's SecIcons, NOT here: nothing below is
    player-specific, so widening it later is deleting one check on the options
    page rather than writing new code.

    Both share one shape -- enabled / anchor / offsetX / offsetY / size /
    color -- so one factory serves them and a third icon costs a table entry
    rather than a file.

    SECRET VALUES. UnitIsGroupLeader, UnitIsGroupAssistant and
    UnitAffectingCombat all belong to the class of unit APIs that return
    SECRET booleans once a unit's identity is restricted (12.1). A secret
    boolean passes `if x then` harmlessly but throws the moment it is
    compared, so every read here goes through one of two paths:

      * plain branching, when F.IsValueNonSecret says the value is readable
      * SetAlphaFromBoolean, which consumes the boolean C-side without ever
        exposing it to Lua

    See the range-checks-in-combat note in Utils.lua for the same pattern on
    UnitInRange, and CLAUDE.md's "Secret Numbers" section for why type() is
    not a substitute for F.IsValueNonSecret.
]]

local SquizzFrames = _G["SquizzFrames"]
if not SquizzFrames then return end
local F = SquizzFrames.F

local Icons = {}
SquizzFrames.UnitFrameIcons = Icons

-- Settings key per icon is <element>Icon on the frame's config table, so
-- "combat" reads t.combatIcon. Kept derivable rather than listed twice.
Icons.ELEMENTS = {"combat", "leader", "raidTarget", "classification"}

-- Elite / rare marker: the nameplates' own icons (Blizzard_NamePlates'
-- classification frame), gold for elite and bosses, silver for rares, on
-- both clients. Plain rares get silver too, where the nameplate shows a star.
local CLASSIFICATION_ATLAS = {
    worldboss = "nameplates-icon-elite-gold",
    elite     = "nameplates-icon-elite-gold",
    rareelite = "nameplates-icon-elite-silver",
    rare      = "nameplates-icon-elite-silver",
}
Icons.CLASSIFICATION_ATLAS = CLASSIFICATION_ATLAS

local function SettingsKey(element)
    return element .. "Icon"
end
Icons.SettingsKey = SettingsKey

-- The in-combat swords. Blizzard's own PlayerFrame draws this from
-- UI-StateIcon, a four-quadrant sheet: the attack/combat quadrant is the
-- right half, the rest ("zzz") is the left. These texcoords are lifted from
-- PlayerFrame.xml's PlayerAttackIcon and have been stable across many
-- expansions -- there is no atlas name for it that this build guarantees.
local COMBAT_TEXTURE = "Interface\\CharacterFrame\\UI-StateIcon"
local COMBAT_TEXCOORD = {0.5, 1.0, 0.0, 0.49}

-- Same two files the party frames' leaderIcon indicator uses
-- (BuiltIn_Update.lua's CheckLeaderIcon), deliberately: one look for the same
-- concept across both frame types.
local LEADER_TEXTURE = "Interface\\GroupFrame\\UI-Group-LeaderIcon"
local ASSISTANT_TEXTURE = "Interface\\GroupFrame\\UI-Group-AssistantIcon"

-- Raid target markers: the same sheet and secret-safe lookup as the party
-- frames' playerRaidIcon (BuiltIn_Update.lua's CheckPlayerRaidIcon, whose
-- comment has the story). GetRaidTargetIndex can return a SECRET number, and
-- SetRaidTargetIconTexture silently draws nothing for one, so a readable
-- index picks the cell by texcoords and a secret one goes to the C-side
-- SetSpriteSheetCell.
local RAID_MARKER_TEXTURE = "Interface\\TargetingFrame\\UI-RaidTargetingIcons"
local RAID_MARKER_TEXCOORDS = {
    [1] = {0,    0.25, 0,    0.25},  -- Star
    [2] = {0.25, 0.5,  0,    0.25},  -- Circle
    [3] = {0.5,  0.75, 0,    0.25},  -- Diamond
    [4] = {0.75, 1,    0,    0.25},  -- Triangle
    [5] = {0,    0.25, 0.25, 0.5 },  -- Moon
    [6] = {0.25, 0.5,  0.25, 0.5 },  -- Square
    [7] = {0.5,  0.75, 0.25, 0.5 },  -- Cross
    [8] = {0.75, 1,    0.25, 0.5 },  -- Skull
}
Icons.RAID_MARKER_TEXTURE = RAID_MARKER_TEXTURE
Icons.RAID_MARKER_TEXCOORDS = RAID_MARKER_TEXCOORDS

-----------------------------------------------------------------------
-- Creation
-----------------------------------------------------------------------

-- One holder frame per unit frame, carrying a Texture per element.
--
-- Parented ABOVE the health bar's level so an icon sitting over the bar is
-- visible, and below the portrait's (+3) so an icon anchored into a portrait
-- corner does not cover the face.
function Icons.Create(parent, unit)
    local holder = CreateFrame("Frame", nil, parent)
    holder:SetFrameStrata(parent:GetFrameStrata() or "MEDIUM")
    holder:SetFrameLevel((parent:GetFrameLevel() or 1) + 2)
    holder:SetAllPoints(parent)

    holder.textures = {}
    for _, element in ipairs(Icons.ELEMENTS) do
        local tex = holder:CreateTexture(nil, "OVERLAY")
        tex:SetSize(16, 16)
        tex:Hide()
        if element == "combat" then
            tex:SetTexture(COMBAT_TEXTURE)
            tex:SetTexCoord(unpack(COMBAT_TEXCOORD))
        elseif element == "raidTarget" then
            tex:SetTexture(RAID_MARKER_TEXTURE)
        end
        holder.textures[element] = tex
    end

    holder.unit = unit
    return holder
end

-----------------------------------------------------------------------
-- Settings
-----------------------------------------------------------------------

-- Anchor/size/colour. Split from Update (which handles STATE) because these
-- change only on a settings edit while Update runs on every combat and roster
-- event -- the same division Portrait.lua and CastBar.lua use.
function Icons.ApplySettings(holder, frame, t)
    if not holder or not frame then return end
    holder:ClearAllPoints()
    holder:SetAllPoints(frame)

    for _, element in ipairs(Icons.ELEMENTS) do
        local tex = holder.textures and holder.textures[element]
        local cfg = t and t[SettingsKey(element)]
        if tex then
            if not cfg or not cfg.enabled then
                tex:Hide()
            else
                local size = cfg.size or 16
                tex:SetSize(size, size)
                tex:ClearAllPoints()
                local anchor = cfg.anchor or "TOPRIGHT"
                -- Anchored to the whole FRAME, not the health bar: these are
                -- frame furniture rather than readouts of the bar's value, and
                -- a corner icon that shifts when the power bar's height
                -- changes reads as a bug.
                tex:SetPoint(anchor, frame, anchor, cfg.x or 0, cfg.y or 0)
                local c = cfg.color
                if c then
                    -- Vertex colour TINTS the existing art rather than
                    -- replacing it, which is the only thing a texture-based
                    -- icon can offer. White (the default) leaves it alone.
                    tex:SetVertexColor(c[1] or 1, c[2] or 1, c[3] or 1)
                    tex:SetAlpha(c[4] or 1)
                else
                    tex:SetVertexColor(1, 1, 1)
                    tex:SetAlpha(1)
                end
                -- Shown/hidden by state in Update; ApplySettings only decides
                -- whether it is eligible to show at all.
                tex:Show()
            end
        end
    end
end

-----------------------------------------------------------------------
-- State
-----------------------------------------------------------------------

-- Show/hide by live state, secret-safely.
--
-- ShowFromBoolean does not exist; SetAlphaFromBoolean is the one C-side
-- consumer of a possibly-secret boolean available here, so the icon is kept
-- SHOWN and driven to alpha 0/1 rather than being Show()n and Hide()n. That
-- also avoids a Show/Hide on every combat transition, which on a secure
-- frame's child would be one more thing to have to combat-guard.
local function ApplyBool(tex, value)
    if F and F.IsValueNonSecret and F.IsValueNonSecret(value) then
        tex:SetAlpha(value and (tex._sfAlpha or 1) or 0)
        return
    end
    if tex.SetAlphaFromBoolean then
        tex:SetAlphaFromBoolean(value, tex._sfAlpha or 1, 0)
    else
        -- No secret-safe path on this client. `if value then` is legal on a
        -- secret (it is comparison and table-indexing that throw), so this
        -- degrades to a correct-but-unguarded read rather than an error.
        tex:SetAlpha(value and (tex._sfAlpha or 1) or 0)
    end
end

function Icons.Update(holder, unit, t)
    if not holder or not unit then return end

    local combat = holder.textures and holder.textures.combat
    local combatCfg = t and t.combatIcon
    if combat then
        if not combatCfg or not combatCfg.enabled or not UnitExists(unit) then
            combat:SetAlpha(0)
        else
            combat._sfAlpha = (combatCfg.color and combatCfg.color[4]) or 1
            ApplyBool(combat, UnitAffectingCombat(unit))
        end
    end

    local leader = holder.textures and holder.textures.leader
    local leaderCfg = t and t.leaderIcon
    if leader then
        if not leaderCfg or not leaderCfg.enabled or not UnitExists(unit) then
            leader:SetAlpha(0)
        else
            leader._sfAlpha = (leaderCfg.color and leaderCfg.color[4]) or 1
            local isLeader = UnitIsGroupLeader(unit)
            if F and F.IsValueNonSecret and F.IsValueNonSecret(isLeader) then
                -- Readable: the full three-way (crown / badge / nothing).
                if isLeader then
                    leader:SetTexture(LEADER_TEXTURE)
                    leader:SetAlpha(leader._sfAlpha)
                else
                    -- The assistant flag is secret-capable on its own, so it
                    -- gets the same check before it is tested.
                    local isAssistant = UnitIsGroupAssistant(unit)
                    if F.IsValueNonSecret(isAssistant) and isAssistant then
                        leader:SetTexture(ASSISTANT_TEXTURE)
                        leader:SetAlpha(leader._sfAlpha)
                    else
                        leader:SetAlpha(0)
                    end
                end
            else
                -- Secret: the assistant distinction needs a comparison we
                -- cannot make, so this degrades to leader-or-nothing rather
                -- than throwing. An assistant simply shows no icon until the
                -- identity gate reopens.
                leader:SetTexture(LEADER_TEXTURE)
                ApplyBool(leader, isLeader)
            end
        end
    end

    local mark = holder.textures and holder.textures.raidTarget
    local markCfg = t and t.raidTargetIcon
    if mark then
        if not markCfg or not markCfg.enabled or not UnitExists(unit) then
            mark:SetAlpha(0)
        else
            -- nil means no marker; a nil-check is safe on a secret.
            local index = GetRaidTargetIndex(unit)
            if index then
                if issecretvalue and issecretvalue(index) then
                    if mark.SetSpriteSheetCell then
                        pcall(mark.SetSpriteSheetCell, mark, index, 4, 4, 64, 64)
                    end
                elseif RAID_MARKER_TEXCOORDS[index] then
                    local tc = RAID_MARKER_TEXCOORDS[index]
                    mark:SetTexCoord(tc[1], tc[2], tc[3], tc[4])
                end
                mark:SetAlpha((markCfg.color and markCfg.color[4]) or 1)
            else
                mark:SetAlpha(0)
            end
        end
    end

    local elite = holder.textures and holder.textures.classification
    local eliteCfg = t and t.classificationIcon
    if elite then
        local atlas
        if eliteCfg and eliteCfg.enabled and UnitExists(unit) then
            -- Secret where the unit's identity is restricted: then no icon.
            local ok, c = pcall(UnitClassification, unit)
            if ok and F.IsValueNonSecret(c) then atlas = CLASSIFICATION_ATLAS[c] end
            if not atlas and UnitIsBossMob then
                local okB, boss = pcall(UnitIsBossMob, unit)
                if okB and F.IsValueNonSecret(boss) and boss then
                    atlas = CLASSIFICATION_ATLAS.worldboss
                end
            end
        end
        if atlas then
            elite:SetAtlas(atlas, false)
            elite:SetAlpha((eliteCfg.color and eliteCfg.color[4]) or 1)
        else
            elite:SetAlpha(0)
        end
    end
end
