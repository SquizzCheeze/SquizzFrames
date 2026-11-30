--[[ SquizzFrames UnitFrames Module

    Standalone single-unit frames: player, target, targettarget, focus,
    focustarget. Cast bars live in CastBar.lua (a separate file: the
    UNIT_SPELLCAST_* subsystem and its secret-value handling are involved
    enough to stand on their own). Boss frames, portraits, auras and arena
    frames are still to come.

    WHY THIS IS A SEPARATE MODULE FROM PartyFrames:
    PartyFrames is built entirely around SecureGroupHeaderTemplate, which does
    unit assignment, RegisterUnitWatch, sorting and roster reaction for free.
    None of that applies to a frame whose unit token is fixed for the session,
    so sharing that file would have meant threading "am I a header child?"
    through 4,000 lines. The trade is that this module owns the whole
    lifecycle itself.

    The upside of fixed tokens: the single nastiest bug class in the party code
    -- an AuraContainer bound to the unit a button had at creation while the
    header silently reassigns tokens on every re-sort -- cannot happen here.
    "target" is always "target".

    SECRET NUMBERS ARE THE HARD PART. UnitHealth/UnitPower and friends return
    secret values in combat on 12.1. Every rule below was learned the painful
    way in BuiltIn_Update.lua's CheckHealthText -- read that comment before
    touching FormatToken:
      * NO Lua arithmetic on a health/power read. Not +, not /, not comparison.
      * Percentages come from UnitHealthPercent/UnitPowerPercent (C-level,
        secret-safe), NEVER from cur/max*100.
      * AbbreviateNumbers' RETURN STRING inherits the taint, so it may be
        concatenated and nil-checked but never compared (`s ~= ""` throws).
        Presence is tracked with plain booleans instead.
      * Bars are safe: SetMinMaxValues/SetValue take secrets at the C level.
    This is also why there is no "health deficit" text token -- max minus
    current is arithmetic on a secret, and there is no C-level API for it.
    Offering a token that breaks in combat is worse than not offering it.
]]

local SquizzFrames = _G["SquizzFrames"]
if not SquizzFrames then return end

local F = SquizzFrames.F
---@class AceModule
local UnitFrames = SquizzFrames:NewModule("UnitFrames", "AceEvent-3.0")

-- Local state
local frames = {}          -- [unitToken] = frame
local movers = {}          -- [unitToken] = non-secure drag frame
local castBars = {}        -- [unitToken] = cast bar (CastBar.lua)
-- Forward declaration: CreateFrames and the cast bar movers both call this,
-- and both are defined above it. Without the declaration here they would
-- capture a nil global instead of the local.
local ApplyLayout
local initialized = false
local applyingLayout = false
local applyRetryFrame
local totPoller
local anchorRetries = 0    -- see the cast bar anchor retry in ApplyLayout

-- Every unit this module spawns, in creation order. The token IS the settings
-- key (profile.unitFrames.frames[token]) and the frame's "unit" attribute --
-- one string, no mapping table to keep in sync.
local UNITS = {"player", "target", "targettarget", "focus", "focustarget"}

-- Boss frames. Read from the global rather than hardcoded to 5: it is
-- Blizzard's own count and has changed before.
local BOSS_COUNT = _G.MAX_BOSS_FRAMES or 5
local BOSS_UNITS = {}
for i = 1, BOSS_COUNT do BOSS_UNITS[i] = "boss" .. i end

-- Arena frames: the same kind of stack. Five, like Blizzard's own arena
-- frames (5v5 skirmish); rated brackets simply never fill the last ones.
local ARENA_COUNT = _G.MAX_ARENA_ENEMIES or 5
local ARENA_UNITS = {}
for i = 1, ARENA_COUNT do ARENA_UNITS[i] = "arena" .. i end

-- The stacks, by settings key (profile.unitFrames[key] is the one table
-- every frame in that stack shares).
local STACK_UNITS = {boss = BOSS_UNITS, arena = ARENA_UNITS}

-- Everything this module spawns. Stack frames (boss, arena) differ from the
-- five singles in exactly two ways -- a stack SHARES one settings table, and
-- it stacks -- so they ride the same creation, update, click-cast and
-- edit-mode paths and only diverge where those two facts matter.
local ALL_UNITS = {}
for _, u in ipairs(UNITS) do ALL_UNITS[#ALL_UNITS + 1] = u end
for _, u in ipairs(BOSS_UNITS) do ALL_UNITS[#ALL_UNITS + 1] = u end
for _, u in ipairs(ARENA_UNITS) do ALL_UNITS[#ALL_UNITS + 1] = u end

local function IsBossUnit(unit)
    return unit and unit:match("^boss%d+$") ~= nil
end

local function IsArenaUnit(unit)
    return unit and unit:match("^arena%d+$") ~= nil
end

-- The stack a unit belongs to ("boss"/"arena"), and its 1-based position in
-- it; both nil for a single frame.
local function StackKey(unit)
    if IsBossUnit(unit) then return "boss" end
    if IsArenaUnit(unit) then return "arena" end
    return nil
end

local function StackIndex(unit)
    local n = unit and (unit:match("^boss(%d+)$") or unit:match("^arena(%d+)$"))
    return n and tonumber(n) or nil
end

-- How far a frame's aura rows stick out past its own rect, per side, in raw
-- pixels. Every boss frame reads the ONE shared table, so both neighbours in a
-- stack carry identical rows and measuring once serves the whole stack.
--
-- Rows are always exactly one icon tall: the unit frame rows set no wrap width
-- (see Auras.lua's BuildSpec), so the container flows as a single unlimited
-- line and the protrusion never multiplies.
--
-- Direction comes from the anchor's own NAME rather than a second copy of
-- Auras.ANCHOR_POINTS' point pairs -- the vocabulary is literally
-- topleft/topright/bottomleft/bottomright/left/right.
local AURA_KINDS = {"buffs", "debuffs"}

local function AuraExtents(t)
    local above, below, left, right = 0, 0, 0, 0
    local w = t.width or 170
    for _, kind in ipairs(AURA_KINDS) do
        local cfg = t[kind]
        local anchor = cfg and cfg.anchor
        if anchor and anchor ~= "none" then
            local size = cfg.size or 20
            local run = size * (cfg.num or 8)
            local ox, oy = cfg.offsetX or 0, cfg.offsetY or 0
            -- A positive offsetY pushes an above-row further up and a
            -- below-row further onto the frame, hence the opposite signs.
            -- Floored at 0: an offset large enough to drag the row back over
            -- the frame protrudes nothing, it does not protrude negatively.
            if anchor:match("^top") then
                above = math.max(above, math.max(0, size + oy))
            elseif anchor:match("^bottom") then
                below = math.max(below, math.max(0, size - oy))
            elseif anchor == "left" then
                left = math.max(left, math.max(0, run - ox))
            elseif anchor == "right" then
                right = math.max(right, math.max(0, run + ox))
            end
            -- A row hung above or below still RUNS ALONG the frame, so a long
            -- one overhangs the side it grows towards. Only matters to a
            -- sideways stack, but it is the same measurement either way.
            if anchor == "topleft" or anchor == "bottomleft" then
                right = math.max(right, math.max(0, run + ox - w))
            elseif anchor == "topright" or anchor == "bottomright" then
                left = math.max(left, math.max(0, run - ox - w))
            end
        end
    end
    return above, below, left, right
end

-- Where boss frame `idx` sits relative to the stack's anchor (boss1), in raw
-- pixels. Computed from the index rather than by chaining each frame to the
-- previous one, so an encounter that drops a middle boss cannot collapse the
-- spacing of the ones after it.
--
-- Shared by ApplyLayout and the edit-mode drag. It used to live inline in
-- ApplyLayout only, which is why dragging boss1 moved boss1 alone and the
-- rest of the stack did not catch up until the next layout pass (a reload).
local function StackOffset(t, idx)
    if not t or not idx or idx <= 1 then return 0, 0 end
    local w = t.width or 170
    local h = t.height or 34
    local dir = t.growthDirection or "DOWN"

    -- The gap has to clear the rows that hang INTO it: on a vertical stack
    -- that is the upper frame's below-row plus the lower frame's above-row,
    -- and on a sideways stack the two facing side-rows. Rows pointing along
    -- the other axis cannot reach a neighbour, so they are not counted.
    --
    -- Spacing is a FLOOR, not the whole gap. Taking the larger of the two
    -- means a stack whose Spacing was already raised by hand to clear its
    -- auras keeps exactly the gap it has instead of jumping wider on the next
    -- reload, while one left at the default opens up on its own as soon as a
    -- row is switched on (user request 2026-09-17: "it would be nice ... that
    -- it would take that into consideration"). Boss aura rows default to
    -- anchor "none", so a stack with no rows on is untouched by any of this.
    local above, below, left, right = AuraExtents(t)
    local pad = (dir == "UP" or dir == "DOWN") and (above + below) or (left + right)
    local step = math.max(t.spacing or 26, pad)

    local n = idx - 1
    if dir == "UP" then return 0, n * (h + step) end
    if dir == "RIGHT" then return n * (w + step), 0 end
    if dir == "LEFT" then return -n * (w + step), 0 end
    return 0, -n * (h + step) -- DOWN
end

local portraits = {}       -- [unitToken] = portrait holder (Portrait.lua)
local auraRows = {}        -- [unitToken] = {buffs = wrapper, debuffs = wrapper}
local iconSets = {}        -- [unitToken] = state-icon holder (Icons.lua)
local absorbSets = {}      -- [unitToken] = absorb overlay holder (Absorbs.lua)

-- Which units need a target-of-target style refresh. UNIT_TARGET does fire for
-- "target"/"focus" when their target changes, but it is not reliable for every
-- transition (Blizzard's own CompactUnitFrame.lua carries a "PLEEEEEASE FIX ME"
-- comment about exactly this gap and falls back to an OnUpdate), so these get
-- a cheap backstop poll on top -- see EnsureTotPoller.
local DERIVED_UNITS = {targettarget = "target", focustarget = "focus"}
-- The owners above as a token list, for UnitEvents (kept, not rebuilt: the
-- router keys a token set by table identity).
local DERIVED_OWNER_UNITS = {"target", "focus"}

local function GetProfile()
    return SquizzFrames.db and SquizzFrames.db.profile
end

local function GetConfig()
    local prof = GetProfile()
    return prof and prof.unitFrames
end

-- A stack's frames all read ONE shared table (cfg.boss / cfg.arena), which
-- is what makes it look uniform without five sets of controls to keep in sync.
local function GetFrameConfig(unit)
    local cfg = GetConfig()
    if not cfg then return nil end
    local stack = StackKey(unit)
    if stack then return cfg[stack] end
    return cfg.frames and cfg.frames[unit]
end

-- The health/power bar texture is the SHARED Appearance setting
-- (profile.appearance.general.texture), not a per-frame one: PartyFrames owns
-- the LSM resolution and exposes it publicly for exactly this reuse, which is
-- how PetFrames gets it too. One dropdown on the Appearance tab therefore
-- drives party, pet and unit frames together, and they cannot drift apart.
--
-- Falls back to the stock Blizzard bar if PartyFrames somehow isn't loaded --
-- the same fallback string its own GetBarTexture uses.
local function GetBarTexture()
    local PartyFrames = SquizzFrames.modules and SquizzFrames.modules["PartyFrames"]
    return (PartyFrames and PartyFrames.GetBarTexture and PartyFrames.GetBarTexture())
        or [[Interface\TargetingFrame\UI-StatusBar]]
end

local function ModuleEnabled()
    local cfg = GetConfig()
    return (cfg and cfg.enabled) == true
end

local function FrameEnabled(unit)
    if not ModuleEnabled() then return false end
    local t = GetFrameConfig(unit)
    return (t and t.enabled) ~= false
end

-- Whether a unit's CAST BAR runs. It used to ride FrameEnabled outright, so
-- switching the player frame off (to have no player frame at all, Blizzard's
-- hidden too) took the cast bar with it even when it was placed elsewhere
-- (user report 2026-11-16). A bar with its own position ("free") or attached
-- to another frame ("anchor") now keeps working with its unit frame off; one
-- sitting ON the frame ("frame" mode) still goes with it, so a frame somebody
-- switched off years ago does not grow an orphan bar under empty space.
-- The module switch still gates everything.
local function CastBarEnabled(unit)
    if not ModuleEnabled() then return false end
    local t = GetFrameConfig(unit)
    local c = t and t.castBar
    if not (c and c.enabled) then return false end
    if t.enabled ~= false then return true end
    return (c.positionMode or "frame") ~= "frame"
end

-- Player <-> target mirroring (opt-in, see UnitFrames_Defaults.lua). The map
-- is symmetric so the same code serves a drag of either frame.
--
-- Declared AFTER FrameEnabled, which MirrorPartnerFor calls: as a `local
-- function` above it, that name would resolve to a nil global instead and
-- error the moment somebody dragged a frame.
local MIRROR_PARTNER = {player = "target", target = "player"}

local function MirrorEnabled()
    local cfg = GetConfig()
    return (cfg and cfg.mirrorPlayerTarget) == true
end

-- The partner unit whose position should follow `unit`, or nil. Requires the
-- partner frame to be ENABLED too: mirroring onto a frame nobody can see would
-- silently rewrite its saved position, so turning it back on later would land
-- it somewhere the user never put it.
-- Attached to a cooldown frame (see the attach section below) rather than
-- placed from anchorX/anchorY. Config-only, so it answers the same whether or
-- not the target has resolved yet.
local function IsAttached(unit)
    local t = GetFrameConfig(unit)
    return t ~= nil and t.positionMode == "anchor"
end

local function MirrorPartnerFor(unit)
    if not MirrorEnabled() then return nil end
    local partner = MIRROR_PARTNER[unit]
    if not partner then return nil end
    if not FrameEnabled(unit) or not FrameEnabled(partner) then return nil end
    -- A mirror is between two FREE positions. Either side riding a cooldown
    -- group has no anchorX/anchorY that means anything, and mirroring would
    -- rewrite the other one from a stale value.
    if IsAttached(unit) or IsAttached(partner) then return nil end
    return partner
end

-----------------------------------------------------------------------
-- Colour
-----------------------------------------------------------------------

-- Reaction colouring for NPCs, class colouring for players. Deliberately in
-- that order of preference and with no "colour NPCs by class" option: an NPC
-- has no class, and UnitClass on one returns something meaningless.
--
-- UnitClass/UnitReaction are on the 12.1 secret-value list when the unit's
-- identity is secret, so every read is nil-guarded and falls through to the
-- custom colour rather than being trusted. A secret classFile used as a table
-- key into RAID_CLASS_COLORS is exactly the kind of indexing that throws.
local function ResolveHealthColor(unit, t)
    local r, g, b = 0.2, 0.6, 0.2
    local custom = t and t.healthCustomColor
    if custom then r, g, b = custom[1] or r, custom[2] or g, custom[3] or b end

    if not unit or not UnitExists(unit) then return r, g, b end

    -- type() IS NOT A SECRET CHECK. A secret string still reports "string",
    -- so `type(classFile) == "string"` happily lets a secret through and the
    -- RAID_CLASS_COLORS lookup then dies with "attempted to index a table that
    -- cannot be indexed with secret keys". F.IsValueNonSecret is the only
    -- correct guard, and F.GetClassColor already applies it -- it exists so
    -- this table index is gated in exactly ONE place. Use it, don't re-roll it.
    -- Arena opponents: their class is hidden in arenas (it fell through to
    -- the default green, user report 2026-09-29), but their SPEC is not --
    -- the same GetArenaOpponentSpec the pre-match view reads -- and a spec
    -- names its class.
    local arenaIndex = t and t.healthClassColor and tonumber(unit:match("^arena(%d+)$"))
    if arenaIndex and GetArenaOpponentSpec then
        local specID = GetArenaOpponentSpec(arenaIndex)
        if specID and F.IsValueNonSecret(specID) and specID > 0 then
            local _, _, _, _, _, classFile = GetSpecializationInfoByID(specID)
            local c = classFile and F.IsValueNonSecret(classFile) and RAID_CLASS_COLORS[classFile]
            if c then return c.r, c.g, c.b end
        end
    end

    if t and t.healthClassColor and UnitIsPlayer(unit) then
        if F.IsValueNonSecret(F.GetClassFile(unit)) then
            local c = F.GetClassColor(unit)
            if c then return c.r, c.g, c.b end
        end
        -- Class is secret (12.1 identity restriction). Fall through to the
        -- user's configured colour rather than F.GetClassColor's white, which
        -- would read as a bug rather than as "unknown".
        return r, g, b
    end

    if t and t.healthReactionColor and not UnitIsPlayer(unit) then
        local reaction = UnitReaction(unit, "player")
        -- Same trap on the numeric side: `reaction >= 5` on a secret number
        -- throws just as hard as the table index above.
        if F.IsValueNonSecret(reaction) and type(reaction) == "number" then
            if reaction >= 5 then return 0.2, 0.65, 0.2      -- friendly
            elseif reaction == 4 then return 0.85, 0.8, 0.2  -- neutral
            else return 0.75, 0.2, 0.2 end                   -- hostile
        end
    end

    return r, g, b
end

-----------------------------------------------------------------------
-- Text tokens
-----------------------------------------------------------------------

-- Render one content token to a string, or nil when it has nothing to show.
--
-- EVERY branch here obeys the secret-number rules in this file's header.
-- Returning nil (rather than "") for "nothing" matters: the caller cannot
-- compare the returned string against "" without risking a secret-string
-- comparison error, so absence has to be signalled out of band.
local function FormatToken(unit, token)
    if not token or token == "none" then return nil end
    if not unit or not UnitExists(unit) then return nil end

    if token == "name" then
        -- Nicknames, exactly as the party nameText indicator does. N:Resolve
        -- returns a plain string or nil and the two never blend -- see
        -- Nicknames.lua's header for why `nickname or name` is a crash.
        --
        -- THE PLAYER FRAME ONLY, and that is now structural rather than a
        -- default anyone can flip (user request 2026-09-11). Resolve is
        -- unit-agnostic -- it matches on name and realm, not on token -- so
        -- it happily answered for "target" and "boss1" as well, and the
        -- options page has only ever offered the checkbox on the player
        -- frame, which left every other frame quietly running on a saved
        -- `useNicknames = true` nobody could see or turn off.
        --
        -- Scoping it here rather than per-frame keeps the rule in one place:
        -- a nickname is for yourself or for people in your group, and the
        -- group case is already served by the party/raid frames' own nameText
        -- indicator. The stale `useNicknames` key on the other frames is
        -- purged by Core.lua's MigrateUnitFrameNicknames.
        local t = GetFrameConfig(unit)
        if unit == "player" and (not t or t.useNicknames ~= false) then
            -- COLON call. N:Resolve(unit) is N.Resolve(N, unit); writing
            -- N.Resolve(unit) passes the token as `self`, leaves `unit` nil,
            -- and the function's own nil-guard then returns nil every single
            -- time -- a nickname that silently never appears.
            local N = SquizzFrames.modules and SquizzFrames.modules["Nicknames"]
            if N and N.Resolve then
                local nick = N:Resolve(unit)
                if nick then return nick end
            end
        end
        return UnitName(unit)

    elseif token == "health" then
        local cur = UnitHealth(unit, true)
        if cur and AbbreviateNumbers then return AbbreviateNumbers(cur) end

    elseif token == "healthPercent" then
        if UnitHealthPercent and CurveConstants then
            local pct = UnitHealthPercent(unit, true, CurveConstants.ScaleTo100)
            if pct then return string.format("%.0f%%", pct) end
        end

    elseif token == "healthBoth" or token == "healthMax" then
        local hasCur, curStr = false, nil
        local cur = UnitHealth(unit, true)
        if cur and AbbreviateNumbers then curStr = AbbreviateNumbers(cur); hasCur = true end

        if token == "healthMax" then
            local hasMax, maxStr = false, nil
            local max = UnitHealthMax(unit, true)
            if max and AbbreviateNumbers then maxStr = AbbreviateNumbers(max); hasMax = true end
            if hasCur and hasMax then return curStr .. " / " .. maxStr end
            if hasCur then return curStr end
            if hasMax then return maxStr end
        else
            local hasPct, pctStr = false, nil
            if UnitHealthPercent and CurveConstants then
                local pct = UnitHealthPercent(unit, true, CurveConstants.ScaleTo100)
                if pct then pctStr = string.format("%.0f%%", pct); hasPct = true end
            end
            if hasCur and hasPct then return curStr .. "  " .. pctStr end
            if hasCur then return curStr end
            if hasPct then return pctStr end
        end

    elseif token == "power" then
        local pType = UnitPowerType(unit)
        local cur = UnitPower(unit, pType)
        if cur and AbbreviateNumbers then return AbbreviateNumbers(cur) end

    elseif token == "powerMax" then
        -- Current / max. Both reads can be secret, and the pair is only ever
        -- CONCATENATED -- never compared, never measured -- for the same
        -- reason healthMax above is: arithmetic or comparison on a secret is a
        -- hard error. Presence is tracked with plain booleans set from
        -- nil-checks, which are safe on a secret.
        local pType = UnitPowerType(unit)
        local hasCur, curStr = false, nil
        local cur = UnitPower(unit, pType)
        if cur and AbbreviateNumbers then curStr = AbbreviateNumbers(cur); hasCur = true end
        local hasMax, maxStr = false, nil
        local max = UnitPowerMax(unit, pType)
        if max and AbbreviateNumbers then maxStr = AbbreviateNumbers(max); hasMax = true end
        if hasCur and hasMax then return curStr .. " / " .. maxStr end
        if hasCur then return curStr end
        if hasMax then return maxStr end

    elseif token == "powerPercent" then
        -- NOTE the pType second argument: UnitPowerPercent's signature is
        -- (unit, powerType, unmodified, curve), NOT UnitHealthPercent's
        -- (unit, unmodified, curve). Copying the health call shape here gives
        -- a silently wrong reading rather than an error.
        if UnitPowerPercent and CurveConstants then
            local pType = UnitPowerType(unit)
            local pct = UnitPowerPercent(unit, pType, true, CurveConstants.ScaleTo100)
            if pct then return string.format("%.0f%%", pct) end
        end

    elseif token == "level" or token == "levelClass" then
        -- Every read below is gated with F.IsValueNonSecret before it is
        -- COMPARED. type() does not detect secrets (see ResolveHealthColor),
        -- and `level < 0` / `classification == "elite"` on a secret throws the
        -- same way a secret table key does. Concatenation is safe, comparison
        -- is not -- which is why the class name needs no guard but the
        -- classification does.
        local level = UnitLevel(unit)
        local levelStr
        if F.IsValueNonSecret(level) and type(level) == "number" then
            -- -1 is Blizzard's "level is above what you can determine".
            levelStr = (level < 0) and "??" or tostring(level)
        end
        if token == "level" then return levelStr end

        local suffix
        if UnitIsPlayer(unit) then
            -- Only ever concatenated, never compared, so a secret class name
            -- flows through harmlessly and renders C-side.
            local className = UnitClass(unit)
            if className then suffix = className end
        else
            local classification = UnitClassification(unit)
            if F.IsValueNonSecret(classification) then
                if classification == "elite" or classification == "worldboss" then
                    suffix = "Elite"
                elseif classification == "rareelite" or classification == "rare" then
                    suffix = "Rare"
                end
            end
        end
        if levelStr and suffix then return levelStr .. " " .. suffix end
        return levelStr or suffix
    end

    return nil
end

-----------------------------------------------------------------------
-- Element updates
-----------------------------------------------------------------------

local function UpdateHealth(frame)
    local unit = frame.unit
    if not unit or not UnitExists(unit) then return end
    local bar = frame.healthBar
    if not bar then return end

    -- Straight to the C level, no arithmetic -- these two calls are the whole
    -- reason a health BAR works in combat while health TEXT needed a rewrite.
    bar:SetMinMaxValues(0, UnitHealthMax(unit) or 1)
    bar:SetValue(UnitHealth(unit) or 0)

    local t = GetFrameConfig(unit)
    -- Gradient first, flat colour as the fallback. ApplyHealthGradient returns
    -- false when it is off OR when the engine route is unavailable on this
    -- build, so an unsupported client silently keeps the ordinary colouring
    -- rather than losing the bar. See its comment in Utils.lua.
    if not (F.ApplyHealthGradient and F.ApplyHealthGradient(bar, unit, t.healthGradient)) then
        local r, g, b = ResolveHealthColor(unit, t)
        bar:SetStatusBarColor(r, g, b, 1)
    end

    -- Disconnected/dead get a flat grey so a stale bar can't read as a live
    -- one. A plain truthiness test is safe on a secret value even if this one
    -- ever joins the restricted set (it is COMPARISON and table-indexing that
    -- throw, not `if x then`), so this needs no IsValueNonSecret guard.
    if not UnitIsConnected(unit) then
        bar:SetStatusBarColor(0.4, 0.4, 0.4, 1)
    end
end

-- My Mana Row on the PLAYER frame: the same switch as the party/raid one
-- (appearance.powerBar.showMana / manaAlways, see PartyButtons.lua), a thin
-- bar of your mana just above the power bar while that bar shows something
-- else (druid forms), or always with manaAlways.
local MANA = Enum and Enum.PowerType and Enum.PowerType.Mana or 0

local function UpdateMana(frame)
    local bar = frame._sfMana
    local prof = GetProfile()
    local pb = prof and prof.appearance and prof.appearance.powerBar
    local power = frame.powerBar
    local want = frame.unit == "player" and pb and pb.showMana and power and power:IsShown()
    if want and not bar then
        -- A child of a secure frame: made out of combat only.
        if InCombatLockdown() then return end
        bar = CreateFrame("StatusBar", nil, frame)
        bar:SetFrameLevel(power:GetFrameLevel())
        -- Opaque, like the power bar's own backing, so the health bar it
        -- covers cannot show through.
        local bg = bar:CreateTexture(nil, "BACKGROUND", nil, -1)
        bg:SetAllPoints(bar)
        bg:SetColorTexture(0, 0, 0, 1)
        frame._sfMana = bar
    end
    if not bar then return end
    if want then
        local max = UnitPowerMax("player", MANA)
        if F.IsValueNonSecret(max) and type(max) == "number" then
            want = max > 0 and (pb.manaAlways or UnitPowerType("player") ~= MANA)
        end
    end
    if not want then
        bar:Hide()
        return
    end
    bar:ClearAllPoints()
    bar:SetPoint("BOTTOMLEFT", power, "TOPLEFT", 0, 0)
    bar:SetPoint("BOTTOMRIGHT", power, "TOPRIGHT", 0, 0)
    bar:SetHeight(math.max(1, power:GetHeight()))
    bar:SetStatusBarTexture(power:GetStatusBarTexture() and power:GetStatusBarTexture():GetTexture()
        or "Interface\\TargetingFrame\\UI-StatusBar")
    local pc = PowerBarColor and PowerBarColor["MANA"]
    bar:SetStatusBarColor(pc and pc.r or 0, pc and pc.g or 0, pc and pc.b or 1, 0.8)
    bar:SetMinMaxValues(0, UnitPowerMax("player", MANA) or 1)
    bar:SetValue(UnitPower("player", MANA) or 0)
    bar:Show()
end

local UpdatePowerBar
local function UpdatePower(frame)
    UpdatePowerBar(frame)
    if frame.unit == "player" or frame._sfMana then UpdateMana(frame) end
end

function UpdatePowerBar(frame)
    local unit = frame.unit
    if not unit or not UnitExists(unit) then return end
    local bar = frame.powerBar
    if not bar then return end

    local t = GetFrameConfig(unit)
    if not t or (t.powerHeight or 0) <= 0 then
        bar:Hide()
        return
    end
    bar:Show()

    local pType = UnitPowerType(unit)
    bar:SetMinMaxValues(0, UnitPowerMax(unit, pType) or 1)
    bar:SetValue(UnitPower(unit, pType) or 0)

    -- Power colour: class_color > custom_color > Blizzard's stock per-power-
    -- type colour (mana blue, rage red, ...). The same resolution the party
    -- frames use, reading the SAME appearance setting, so one control drives
    -- both and they cannot drift. Anything that isn't "class_color"/
    -- "custom_color" -- including a nil powerColor on a fresh profile -- falls
    -- through to the per-power-type branch, so "blizzard_default" needs no
    -- explicit case of its own.
    --
    -- F.GetPowerColor returns a KEYED table {r=,g=,b=}, NOT an array. Indexing
    -- it as colors[1] yields nil silently, and every power bar then comes out
    -- the same hardcoded fallback regardless of the unit's actual power type.
    local prof = GetProfile()
    local col = prof and prof.appearance and prof.appearance.powerBar
        and prof.appearance.powerBar.powerColor
    if col and col[1] == "class_color" then
        local cc = F.GetClassColor(unit)
        if cc then bar:SetStatusBarColor(cc.r, cc.g, cc.b, 0.8) end
    elseif col and col[1] == "custom_color" then
        bar:SetStatusBarColor(col[2] or 1, col[3] or 1, col[4] or 1, 0.8)
    else
        local colors = F.GetPowerColor and F.GetPowerColor(unit)
        if colors then bar:SetStatusBarColor(colors.r, colors.g, colors.b, 0.8) end
    end
end

-- Text elements. The settings live at t.texts[element]; the FontString lives
-- at frame[element .. "Text"] (nameText/healthText/powerText/levelText, from
-- UnitFrameButton.xml's parentKeys). One derived name rather than two parallel
-- key sets to keep in step.
-- Read from the defaults file (loaded earlier, per the .toc) rather than
-- redeclared, so the renderer, the options page and the migration all walk one
-- list. The literal is only a guard against load order changing under us.
local TEXT_ELEMENTS = SquizzFrames.UNITFRAME_TEXT_ELEMENTS
    or {"name", "health", "power", "level"}

local function TextFontString(frame, element)
    return frame[element .. "Text"]
end

-- justifyH follows the anchor, so a right-anchored readout grows leftward from
-- its corner instead of running off the frame. Without this a wide value like
-- "1.2M / 1.4M" anchored RIGHT still laid out left-justified from the anchor
-- point and overflowed the frame's edge.
local function TextJustify(anchor)
    if not anchor then return "CENTER" end
    if anchor:find("LEFT") then return "LEFT" end
    if anchor:find("RIGHT") then return "RIGHT" end
    return "CENTER"
end

-- How far to push a readout clear of an INSIDE portrait. Only elements on the
-- portrait's own side move; everything else keeps its configured offset.
local function TextInsetShift(anchor, inset, portraitSide)
    if not inset or inset <= 0 or not anchor or not portraitSide then return 0 end
    if portraitSide == "LEFT" and anchor:find("LEFT") then return inset end
    if portraitSide == "RIGHT" and anchor:find("RIGHT") then return -inset end
    return 0
end

-- Resolved colour for one element. classColor borrows the health bar's own
-- resolution (class for players, reaction for NPCs) and defaults OFF -- see
-- DefaultText in UnitFrames_Defaults.lua for why.
-- Blizzard's TargetFrameMixin:CheckLevel rule: a unit you can attack gets its
-- level coloured by C_PlayerInfo.GetContentDifficultyCreatureForPlayer ->
-- GetDifficultyColor (grey trivial, green easy, yellow fair, orange
-- difficult, red impossible). Anything else returns nil and the element's own
-- colour applies. Same API on retail and Forever.
local function DifficultyColor(unit)
    if not (C_PlayerInfo and C_PlayerInfo.GetContentDifficultyCreatureForPlayer
        and GetDifficultyColor) then return nil end
    local canAttack = UnitCanAttack("player", unit)
    if not (F.IsValueNonSecret(canAttack) and canAttack) then return nil end
    local ok, difficulty = pcall(C_PlayerInfo.GetContentDifficultyCreatureForPlayer, unit)
    if not ok or not F.IsValueNonSecret(difficulty) then return nil end
    local color = GetDifficultyColor(difficulty)
    if not color then return nil end
    return color.r, color.g, color.b
end

local function TextColor(unit, t, elem)
    if elem.difficultyColor and unit and UnitExists(unit) then
        local r, g, b = DifficultyColor(unit)
        if r then return r, g, b, 1 end
    end
    if elem.classColor and unit and UnitExists(unit) then
        local r, g, b = ResolveHealthColor(unit, t)
        return r, g, b, 1
    end
    local c = elem.color
    if c then return c[1] or 1, c[2] or 1, c[3] or 1, c[4] or 1 end
    return 1, 1, 1, 1
end

local function UpdateTextElement(frame, element)
    local fs = TextFontString(frame, element)
    if not fs then return end
    local unit = frame.unit
    local t = GetFrameConfig(unit)
    local elem = t and t.texts and t.texts[element]
    if not elem or not elem.enabled then
        fs:SetText("")
        return
    end

    local text = FormatToken(unit, elem.format)
    if not text then
        fs:SetText("")
        return
    end
    fs:SetText(text)
    fs:SetTextColor(TextColor(unit, t, elem))
end

local function UpdateTexts(frame)
    for _, element in ipairs(TEXT_ELEMENTS) do
        UpdateTextElement(frame, element)
    end
end

local function UpdateFrame(frame)
    if not frame or not frame.unit then return end
    if not UnitExists(frame.unit) then return end
    UpdateHealth(frame)
    UpdatePower(frame)
    UpdateTexts(frame)

    local t = GetFrameConfig(frame.unit)

    local P = SquizzFrames.UnitFramePortrait
    local holder = portraits[frame.unit]
    if P and holder then
        P.Update(holder, frame.unit, t)
    end

    local IC = SquizzFrames.UnitFrameIcons
    if IC and iconSets[frame.unit] then
        IC.Update(iconSets[frame.unit], frame.unit, t)
    end

    local AB = SquizzFrames.UnitFrameAbsorbs
    if AB and absorbSets[frame.unit] then
        AB.Update(absorbSets[frame.unit], frame.unit, t)
    end

    local HL = SquizzFrames.UnitFrameHighlights
    if HL then HL.Update(frame) end
end

local function UpdateAll()
    for _, frame in pairs(frames) do
        UpdateFrame(frame)
    end
end

-----------------------------------------------------------------------
-- Frame creation
-----------------------------------------------------------------------

-- OnLoad for the XML template. Mirrors PetButton.lua's own OnLoad -- see that
-- file for the fuller commentary on each step; the reasoning is identical.
function SquizzFramesUnitFrame_OnLoad(self)
    local name = self:GetName()
    if name then _G[name] = self end

    self:SetFrameStrata("MEDIUM")

    -- Hover ping support (EllesmereUIRaidFrames-derived recipe, same as
    -- UnitButton.lua and PetButton.lua). Without it a mouseover ping falls
    -- through these frames to the 3D world.
    if PingableType_UnitFrameMixin then
        Mixin(self, PingableType_UnitFrameMixin)
        self:SetAttribute("ping-receiver", true)
        self.GetTargetPingGUID = function(btn)
            local u = btn.unit or btn:GetAttribute("unit")
            if u and UnitExists(u) then return UnitGUID(u) end
        end
    end

    self.healthBar = self.healthBar or (name and _G[name .. "HealthBar"])
    self.powerBar  = self.powerBar  or (name and _G[name .. "PowerBar"])
    self.nameText   = self.nameText   or (name and _G[name .. "NameText"])
    self.healthText = self.healthText or (name and _G[name .. "HealthText"])
    self.powerText  = self.powerText  or (name and _G[name .. "PowerText"])
    self.levelText  = self.levelText  or (name and _G[name .. "LevelText"])

    -- The four readouts are declared as regions of the BUTTON in XML, which
    -- put them at the button's own frame level. That worked only for as long
    -- as nothing else was layered over the health bar: draw order between a
    -- parent's regions and a same-level child's is not something to rely on,
    -- and the absorb overlays (Absorbs.lua) landed on exactly that ambiguity
    -- -- pinned to the health bar's level they rendered UNDERNEATH its fill,
    -- and raising them a level would have put them over the text instead.
    --
    -- Reparenting the FontStrings onto a dedicated high-level host makes the
    -- stack explicit rather than emergent:
    --
    --     healthBar 1 -> powerBar / absorbs 2 -> icons 3 -> portrait 4 -> text 7
    --
    -- Preview.lua already builds its mock this way and says why in its own
    -- comment; this brings the real frame in line with it.
    --
    -- Done here, at OnLoad, and nowhere else: this runs once at frame
    -- creation, long before the button is carrying a unit or combat matters.
    -- Regions are not protected the way frames are, but reparenting anything
    -- belonging to a secure button mid-combat is not a thing to start doing.
    if not self.textHost then
        local textHost = CreateFrame("Frame", nil, self)
        textHost:SetAllPoints(self)
        textHost:SetFrameLevel((self:GetFrameLevel() or 1) + 6)
        self.textHost = textHost
    end
    for _, fs in ipairs({self.nameText, self.healthText, self.powerText, self.levelText}) do
        if fs and fs.SetParent then fs:SetParent(self.textHost) end
    end

    if self.healthBar then
        self.healthBar:SetMinMaxValues(0, 1)
        self.healthBar:SetValue(0)
        if not self.healthBackdrop then
            local backdrop = self.healthBar:CreateTexture(nil, "BACKGROUND", nil, -1)
            backdrop:SetAllPoints(self)
            backdrop:SetColorTexture(0, 0, 0, 0.6)
            self.healthBackdrop = backdrop
        end
    end
    if self.powerBar then
        self.powerBar:SetMinMaxValues(0, 1)
        self.powerBar:SetValue(0)
        if not self.powerBackdrop then
            local backdrop = self.powerBar:CreateTexture(nil, "BACKGROUND", nil, -1)
            backdrop:SetAllPoints(self.powerBar)
            backdrop:SetColorTexture(0, 0, 0, 1)
            self.powerBackdrop = backdrop
        end
    end

    -- Click-casting: installs the secure hover snippets. The actual
    -- typeN/spellN values are written by ClickCasting:ApplyToAll once
    -- CollectButtons picks this frame up via UnitFrames:IterateButtons.
    local cc = SquizzFrames.modules and SquizzFrames.modules["ClickCasting"]
    if cc and cc.SetBindingClicks then
        cc.SetBindingClicks(self)
    end

    -- HookScript, never SetScript -- see the template's Scripts comment.
    -- The highlight refresh sits alongside the tooltip rather than inside
        -- UpdateFrame: hovering changes no unit state, so nothing else would
        -- fire, and CheckTargetHighlight reads _sfHovered for its
        -- hover-beats-target priority.
    self:HookScript("OnEnter", function(btn)
        btn._sfHovered = true
        local HLmod = SquizzFrames.UnitFrameHighlights
        if HLmod then HLmod.Update(btn) end
        local prof = GetProfile()
        if prof and prof.tooltipsEnabled == false then return end
        local u = btn.unit or btn:GetAttribute("unit")
        if u and UnitExists(u) then
            GameTooltip_SetDefaultAnchor(GameTooltip, btn)
            GameTooltip:SetUnit(u)
            GameTooltip:Show()
        end
    end)
    self:HookScript("OnLeave", function(btn)
        btn._sfHovered = false
        local HLmod = SquizzFrames.UnitFrameHighlights
        if HLmod then HLmod.Update(btn) end
        if GameTooltip then GameTooltip:Hide() end
    end)
end

-- One-time, out-of-combat creation of every unit frame. Unit tokens are fixed
-- for the session, so the "unit" attribute is set exactly once here and never
-- rewritten -- the same guarantee PetFrames relies on, and the reason this
-- module is immune to the AuraContainer rebinding problem.
local function CreateFrames()
    if next(frames) then return end
    for _, unit in ipairs(ALL_UNITS) do
        local frameName = "SquizzFramesUnitFrame" .. unit:gsub("^%l", string.upper)
        local frame = CreateFrame("Button", frameName, UIParent, "SquizzFramesUnitFrameTemplate")
        frame:SetAttribute("unit", unit)
        frame.unit = unit
        -- Same reason PetFrames does this: a Button only answers LeftButtonUp
        -- by default, so every right/middle/extra-button click-cast binding
        -- would silently do nothing. Must be out of combat.
        frame:RegisterForClicks("AnyUp")
        frame:SetPoint("CENTER", UIParent, "CENTER", 0, 0)
        frame:Hide()
        frames[unit] = frame

        -- Portrait and cast bar are both created for every unit even when
        -- disabled: they are plain (non-secure) frames, so they cost nothing
        -- while hidden, and creating them lazily would mean creating a frame
        -- mid-combat the first time somebody enabled one.
        local P = SquizzFrames.UnitFramePortrait
        if P and P.Create then
            portraits[unit] = P.Create(frame, unit)
            -- PlayerModel widgets DROP their model while hidden, and these
            -- frames hide constantly (no target, loading screens, a boss
            -- despawning). Nothing else fires on the way back -- the unit
            -- token and its GUID are both unchanged -- so the re-show itself
            -- has to be the trigger, or a 3D portrait comes back empty and
            -- stays that way. 2D textures survive Hide/Show and do not need
            -- this, but re-running the whole update is cheap and keeps one
            -- path. HookScript, never SetScript: these are secure frames.
            frame:HookScript("OnShow", function(f) UpdateFrame(f) end)
        end

        -- The frame going away must take its cast bar with it. The bar is
        -- parented to UIParent rather than to the frame (so it is not
        -- combat-protected), which means it does NOT inherit the hide -- a
        -- boss frame vanishing at the end of an encounter otherwise left its
        -- cast bar floating on screen.
        --
        -- Aura rows need no equivalent: their wrappers ARE children of the
        -- frame, so they hide with it.
        frame:HookScript("OnHide", function(f)
            local CBmod = SquizzFrames.UnitFrameCastBar
            local bar = f.unit and castBars[f.unit]
            if CBmod and bar then CBmod.StopCast(bar, f.unit) end
        end)

        -- Aura rows. The WRAPPERS are cheap and made up front; the real
        -- AuraContainers are requested lazily by Auras.ApplySettings only for
        -- rows actually switched on, so a profile with no auras never pays for
        -- twenty containers' worth of pre-created buttons.
        local A = SquizzFrames.UnitFrameAuras
        if A and A.Create then
            auraRows[unit] = {
                buffs = A.Create(frame, unit, "buffs"),
                debuffs = A.Create(frame, unit, "debuffs"),
            }
        end

        -- State icons and absorb overlays. Created unconditionally for the
        -- same reason the portrait and cast bar are: plain frames cost
        -- nothing hidden, and building one lazily would mean building it
        -- mid-combat the first time somebody ticked the box.
        local IC = SquizzFrames.UnitFrameIcons
        if IC and IC.Create then iconSets[unit] = IC.Create(frame, unit) end

        local AB = SquizzFrames.UnitFrameAbsorbs
        if AB and AB.Create then absorbSets[unit] = AB.Create(frame, unit) end

        local CB = SquizzFrames.UnitFrameCastBar
        if CB and CB.Create then
            castBars[unit] = CB.Create(frame, unit)
            CB.CreateMover(castBars[unit], unit,
                function()
                    local t = GetFrameConfig(unit)
                    return t and t.castBar
                end,
                function() ApplyLayout() end)
        end
    end
end

-----------------------------------------------------------------------
-- Movers (edit mode)
-----------------------------------------------------------------------

-- A separate non-secure frame on top of each unit frame. Secure buttons
-- swallow mouse input, so the drag handler cannot live on the frame itself --
-- the same reason PartyFrames and PetFrames both use a dedicated mover.
local function CreateMover(unit)
    if movers[unit] then return movers[unit] end
    local frame = frames[unit]
    if not frame then return nil end

    local mover = CreateFrame("Frame", "SquizzFramesUnitFrameMover" .. unit, UIParent, "BackdropTemplate")
    mover:SetAllPoints(frame)
    mover:SetFrameStrata("DIALOG")
    mover:EnableMouse(true)
    mover:SetMovable(true)
    mover:Hide()

    local border = mover:CreateTexture(nil, "BACKGROUND")
    border:SetAllPoints(mover)
    border:SetColorTexture(0.33, 0.77, 0.99, 0.25)
    mover.border = border

    local label = mover:CreateFontString(nil, "OVERLAY")
    label:SetFont("Fonts\\FRIZQT__.TTF", 10, "OUTLINE")
    label:SetPoint("CENTER")
    label:SetText(unit)
    mover.label = label

    local dragging, dragX, dragY = false, 0, 0
    local StopDrag

    -- Deliberately NOT RegisterForDrag: Blizzard's drag detection waits for the
    -- cursor to clear a threshold first, which reads as the frame refusing to
    -- move. Start on the press, exactly as the other two movers do.
    local function StartDrag(self)
        if dragging or IsAttached(unit) then return end
        dragging = true
        local t = GetFrameConfig(unit)
        local uiScale = UIParent:GetEffectiveScale()
        local startX, startY = GetCursorPosition()
        startX, startY = startX / uiScale, startY / uiScale
        local sw, sh = GetScreenWidth(), GetScreenHeight()
        local offX = (sw / 2 + ((t and t.anchorX) or 0)) - startX
        local offY = (sh / 2 + ((t and t.anchorY) or 0)) - startY
        dragX = (t and t.anchorX) or 0
        dragY = (t and t.anchorY) or 0

        self:SetScript("OnUpdate", function(f)
            -- Self-heal for a mouse-up we never saw (cursor left the screen),
            -- which would otherwise glue the frame to the cursor.
            if not IsMouseButtonDown("LeftButton") then StopDrag(f) return end
            local cx, cy = GetCursorPosition()
            local s = UIParent:GetEffectiveScale()
            cx, cy = cx / s, cy / s
            local w, h = GetScreenWidth(), GetScreenHeight()
            dragX = (cx + offX) - w / 2
            dragY = (cy + offY) - h / 2
            local unitFrame = frames[unit]
            if unitFrame then
                -- Positioning a SECURE frame is combat-protected. Dragging only
                -- happens in edit mode, but a fight can start mid-drag.
                if InCombatLockdown() then StopDrag(f) return end
                local fs = unitFrame:GetScale() or 1
                unitFrame:ClearAllPoints()
                unitFrame:SetPoint("CENTER", UIParent, "CENTER", dragX / fs, dragY / fs)

                -- Snap (Edit Mode toolbar). Before the boss stack and the
                -- mirrored partner below, so they follow the snapped spot.
                local sdx, sdy = SquizzFrames.SnapDelta(unitFrame)
                if sdx ~= 0 or sdy ~= 0 then
                    dragX, dragY = dragX + sdx, dragY + sdy
                    unitFrame:ClearAllPoints()
                    unitFrame:SetPoint("CENTER", UIParent, "CENTER", dragX / fs, dragY / fs)
                end

                -- A stack (boss, arena): dragging its first frame carries
                -- 2..N with it. Without this only the dragged frame moved and
                -- the rest stayed put until the next full layout pass, which
                -- in practice meant a reload -- they were never actually
                -- mispositioned, they just had not been told yet.
                if StackIndex(unit) then
                    local bt = GetFrameConfig(unit)
                    for _, bu in ipairs(STACK_UNITS[StackKey(unit)]) do
                        local bf = frames[bu]
                        if bf and bu ~= unit then
                            local bdx, bdy = StackOffset(bt, StackIndex(bu))
                            local bs = bf:GetScale() or 1
                            bf:ClearAllPoints()
                            bf:SetPoint("CENTER", UIParent, "CENTER",
                                (dragX + bdx) / bs, (dragY + bdy) / bs)
                        end
                    end
                end

                -- Mirrored partner moves LIVE alongside the drag, not just on
                -- release: watching only one frame move and then seeing the
                -- other jump at the end makes the feature feel broken.
                local partner = MirrorPartnerFor(unit)
                local partnerFrame = partner and frames[partner]
                if partnerFrame then
                    local ps = partnerFrame:GetScale() or 1
                    partnerFrame:ClearAllPoints()
                    partnerFrame:SetPoint("CENTER", UIParent, "CENTER",
                        -dragX / ps, dragY / ps)
                    local pm = movers[partner]
                    if pm then pm:SetAllPoints(partnerFrame) end
                end
            end
        end)
    end

    function StopDrag(self)
        if not dragging then return end
        dragging = false
        self:SetScript("OnUpdate", nil)
        SquizzFrames.SnapClear()
        local t = GetFrameConfig(unit)
        if t then
            t.anchorX = dragX
            t.anchorY = dragY
        end

        -- Save the partner too. ApplyLayout normalises target from player
        -- whenever mirroring is on, so writing only the dragged frame would
        -- work when you drag the player and silently snap back when you drag
        -- the target.
        local partner = MirrorPartnerFor(unit)
        local pt = partner and GetFrameConfig(partner)
        if pt then
            pt.anchorX = -dragX
            pt.anchorY = dragY
        end
    end

    mover:SetScript("OnMouseDown", function(self, button)
        if button == "LeftButton" then StartDrag(self) end
    end)
    mover:SetScript("OnMouseUp", function(self, button)
        if button == "LeftButton" then StopDrag(self) end
    end)
    mover:SetScript("OnHide", function(self) StopDrag(self) end)

    -- Other frames can snap to this one (Edit Mode grid).
    SquizzFrames.SnapTarget(mover)
    movers[unit] = mover
    return mover
end

-- Names shown above each frame's Edit Mode box (a stack by its key).
local MOVER_NAMES = {
    player = "Player", target = "Target", targettarget = "Target of Target",
    focus = "Focus", focustarget = "Focus Target", boss = "Boss Frames", arena = "Arena Frames",
}

function UnitFrames:SetEditMode(enabled)
    local CB = SquizzFrames.UnitFrameCastBar
    for _, unit in ipairs(ALL_UNITS) do
        local mover = movers[unit] or (frames[unit] and CreateMover(unit))
        if mover then
            if enabled and FrameEnabled(unit) then
                -- SetAllPoints works on a HIDDEN frame -- it still has a valid
                -- rect -- which is what lets boss frames be positioned outside
                -- an encounter, when the units do not exist and the frames are
                -- therefore invisible.
                mover:SetAllPoints(frames[unit])
                -- Only the FIRST boss frame is draggable. The rest are placed
                -- by index off the shared anchor, so dragging one would apply
                -- boss1's maths to a frame that is not at boss1's position and
                -- make the whole stack jump. They stay as previews so you can
                -- still see where the stack lands.
                --
                -- An ATTACHED frame is placed by its cooldown group, so its
                -- handle is a grey, mouse-transparent preview -- the same
                -- look the cast bar's attached handle has. A drag would move
                -- it for one watcher tick and snap it straight back.
                local idx = StackIndex(unit)
                local attached = IsAttached(unit)
                local draggable = (idx == nil or idx == 1) and not attached
                mover:EnableMouse(draggable)
                if attached then
                    mover.border:SetColorTexture(0.45, 0.45, 0.5, 0.30)
                    mover.label:SetText(unit .. " (attached)")
                else
                    mover.border:SetColorTexture(0.33, 0.77, 0.99, 0.25)
                    mover.label:SetText(unit)
                end
                mover:Show()
                -- 2.0: the shared mover look (Grid/EditMover.lua), the same box
                -- as Squizzumables'. It replaces this mover's own tint and
                -- label. A stack's later frames get a box with no name (they
                -- follow the first); an attached frame gets its name and
                -- "(attached)" but no nudge -- its position is its target's.
                local EM = SquizzFrames.EditMover
                if EM then
                    mover.border:Hide()
                    mover.label:Hide()
                    local name = (idx and idx > 1) and ""
                        or ((MOVER_NAMES[StackKey(unit) or unit] or unit) .. (attached and " (attached)" or ""))
                    EM.Show(mover, name, {
                        nudge = draggable and function(dx, dy)
                            if InCombatLockdown() then return end
                            local t = GetFrameConfig(unit)
                            if not t then return end
                            t.anchorX = (t.anchorX or 0) + dx
                            t.anchorY = (t.anchorY or 0) + dy
                            -- Mirrored partner, as the drag saves it.
                            local partner = MirrorPartnerFor(unit)
                            local pt = partner and GetFrameConfig(partner)
                            if pt then
                                pt.anchorX = -t.anchorX
                                pt.anchorY = t.anchorY
                            end
                            ApplyLayout()
                        end or nil,
                    })
                end
            else
                mover:Hide()
                if SquizzFrames.EditMover then SquizzFrames.EditMover.Hide(mover) end
            end
        end
        -- Detached cast bars get their own handle. CastBar.SetEditMode does
        -- the free/enabled check itself, so a frame-anchored bar (which has no
        -- position of its own) never grows a handle that does nothing.
        local bar = castBars[unit]
        if CB and bar then
            local t = GetFrameConfig(unit)
            CB.SetEditMode(bar, enabled and CastBarEnabled(unit), t and t.castBar)
        end
    end

    -- Outside the loop, and NOT gated on FrameEnabled: the resource bar has
    -- its own enable and works with the unit frames switched off entirely.
    local RB = SquizzFrames.ResourceBar
    if RB and RB.SetEditMode then RB.SetEditMode(enabled) end
end

-----------------------------------------------------------------------
-- Layout
-----------------------------------------------------------------------

-- Font + per-slot anchoring. Declared before ApplyLayout (its only caller) so
-- it stays a file-local: as a global it would resolve fine at call time but
-- would also be reachable, and overwritable, from every other addon.
-- `inset` is the width an INSIDE portrait occupies, and `portraitSide` which
-- edge it sits on. Text on that side is pushed clear of it; text on the other
-- side is untouched. Both are 0/ignored when there is no inside portrait.
local function ApplyFrameFont(frame, t, inset, portraitSide)
    local fontFile = (F.ResolveFontFile and F.ResolveFontFile(t.font and t.font[1]))
        or "Fonts\\FRIZQT__.TTF"
    local outline = (t.font and t.font[3]) or "OUTLINE"
    inset = inset or 0

    for _, element in ipairs(TEXT_ELEMENTS) do
        local fs = TextFontString(frame, element)
        local cfg = t.texts and t.texts[element]
        if fs and cfg then
            fs:SetFont(fontFile, cfg.size or 12, outline)
            local anchor = cfg.anchor or "CENTER"
            fs:SetJustifyH(TextJustify(anchor))
            fs:ClearAllPoints()
            -- Anchored to the HEALTH bar, not the whole frame: with a power
            -- bar present, centring on the frame would sit the text
            -- noticeably low. This keeps text optically centred on the health
            -- bar regardless of the power bar's height.
            local anchorTo = frame.healthBar or frame
            local x = (cfg.x or 0) + TextInsetShift(anchor, inset, portraitSide)
            fs:SetPoint(anchor, anchorTo, anchor, x, cfg.y or 0)
        end
    end
end

-- Combat-guarded exactly like PartyFrames' ApplyLayout and PetFrames'
-- ApplyPetLayout: these are secure frames carrying a "unit" attribute, so
-- SetPoint/SetSize on them is protected once combat starts, and a
-- schedule-time-only check misses combat beginning before a deferred call runs.
-- Blanket opacity for every unit frame (unitFrames.opacity), cast bars
-- included: they are separate UIParent children, so the frame's alpha does
-- not reach them. Nothing else writes alpha on either frame (their own alpha
-- work is all on child textures), so a plain SetAlpha is enough, and it is
-----------------------------------------------------------------------
-- Attaching a frame to a cooldown group
-----------------------------------------------------------------------

-- positionMode "anchor" puts the frame against one side of a cooldown frame
-- (a Squizzumables group or a Blizzard viewer) instead of at anchorX/anchorY.
--
-- THIS IS A PLACEMENT, NOT A LIVE ANCHOR, and deliberately so. The unit frames
-- are SECURE. SetPoint(..., cooldownFrame, ...) would make WoW treat that
-- cooldown frame as protected too, for as long as the anchor exists, and from
-- then on addon code may not show, hide, move or resize it in combat.
-- Squizzumables toggles its group containers' visibility mid-fight as
-- cooldowns come and go, so a live anchor would turn every one of those into
-- a blocked action attributed to Squizzumables -- which is how this would
-- present, pointing at the wrong addon entirely. (The cast bar and resource
-- bar are plain frames and DO anchor live; this caution is only for us.)
--
-- So the target's edge is measured and the frame is placed against UIParent
-- at that spot, then re-measured out of combat by the watcher below whenever
-- the target moves or resizes. In combat the frame stays where it was --
-- which it would have to anyway, since a secure frame cannot be moved then.
-- Squizzumables defers its own container resizes until combat ends, so in
-- practice the target is not moving either.
--
-- Only cooldown frames are accepted (CastBar.IsCooldownTarget). That is what
-- was asked for, and it rules out anchor loops: nothing a cooldown group
-- anchors to can be one of our unit frames.

local ATTACH_WATCH_INTERVAL = 0.25
local attachWatcher
local attachSeen = {}      -- [unit] = rect signature the frame was last placed from

local function AttachTargetFor(t)
    if not (t and t.positionMode == "anchor") then return nil end
    local CB = SquizzFrames.UnitFrameCastBar
    if not (CB and CB.IsCooldownTarget) then return nil end
    local key = t.attachTo or CB.DefaultTarget()
    if not CB.IsCooldownTarget(key) then return nil end
    return CB.ResolveTarget(key)
end

-- The target, unless it is itself (through its anchor chain) riding `frame`.
-- Squizzumables groups can anchor to our cast bars, and a cast bar hangs off
-- its unit frame -- so "player frame on Utility" + "Utility under the player
-- cast bar" is a loop. Because this is a placement and not a real anchor, WoW
-- would not refuse it: the watcher would move the frame, which moves Utility,
-- which the watcher sees move, and the pair would walk off the screen a step
-- every quarter-second. Refused here instead; the frame stays free.
local function UsableAttachTarget(t, frame)
    local target = AttachTargetFor(t)
    local CB = SquizzFrames.UnitFrameCastBar
    if target and CB.DependsOn and CB.DependsOn(target, frame) then return nil end
    return target
end

-- Screen-pixel position of one of `f`'s anchor points. GetRect answers in the
-- frame's OWN scaled space, so it is multiplied out by its effective scale
-- before being compared with anything of ours -- the coordinate-space mix
-- this addon has already been bitten by three times.
local function ScreenPoint(f, point)
    local l, b, w, h = f:GetRect()
    if not (l and b and w and h) then return nil end
    local x = (point:find("LEFT") and l) or (point:find("RIGHT") and (l + w)) or (l + w / 2)
    local y = (point:find("TOP") and (b + h)) or (point:find("BOTTOM") and b) or (b + h / 2)
    local s = f:GetEffectiveScale()
    return x * s, y * s
end

-- Rect signature of a target, rounded so float jitter is not a "move".
local function RectSignature(f)
    if not f then return "none" end
    local l, b, w, h = f:GetRect()
    if not l then return "norect" end
    local s = f:GetEffectiveScale()
    return string.format("%.1f:%.1f:%.1f:%.1f", l * s, b * s, w * s, h * s)
end

-- Place one frame. Returns true when it was attached, false when the caller
-- should fall back to the free position (not attached, or the target does not
-- exist yet -- the watcher keeps looking and places it once it does).
-- Out of combat only; ApplyLayout and the watcher both guarantee that.
local function PlaceAttached(unit, frame, t, scale)
    local target = UsableAttachTarget(t, frame)
    attachSeen[unit] = RectSignature(target)
    if not target then return false end

    local CB = SquizzFrames.UnitFrameCastBar
    local pts = CB.AttachPoints(t.attachSide or "TOP")
    local tx, ty = ScreenPoint(target, pts[2])
    if not tx then return false end

    -- Boss stack: every boss frame is placed off the same edge and then
    -- stepped along exactly as the free stack is.
    local dx, dy = StackOffset(t, StackIndex(unit))
    local es = frame:GetEffectiveScale()
    frame:ClearAllPoints()
    frame:SetPoint(pts[1], UIParent, "BOTTOMLEFT",
        tx / es + ((t.attachX or 0) + dx) / scale,
        ty / es + ((t.attachY or 0) + dy) / scale)
    return true
end

-- "Match height of attached frame": the frame takes the height of the
-- cooldown group it is attached to (so a player frame to the LEFT of
-- Essential lines up top and bottom with it). Returns the height to use in the
-- frame's own units, or nil to keep t.height.
--
-- Fed into ApplyLayout's `h` rather than applied with a bare SetSize, because
-- the frame's whole layout hangs off it -- the health bar is h minus the power
-- bar and gap. Not offered for the boss stack: every boss frame would take the
-- group's height and the stack would stop meaning anything.
local function MatchedAttachHeight(unit, frame, t, scale)
    if not (t and t.matchAttachHeight and t.positionMode == "anchor") then return nil end
    if StackIndex(unit) then return nil end
    local target = UsableAttachTarget(t, frame)
    if not target then return nil end
    local ok, _, _, _, th = pcall(target.GetRect, target)
    if not ok or type(th) ~= "number" or (issecretvalue and issecretvalue(th)) then return nil end
    -- Target units -> UIParent units -> this frame's units.
    local k = target:GetEffectiveScale() / UIParent:GetEffectiveScale()
    local hUI = th * k
    if hUI < 10 then return nil end -- an empty group is ~1px; keep the set height
    return hUI / (scale or 1)
end

local function ScaleSetting()
    local prof = GetProfile()
    return (prof and prof.appearance and prof.appearance.general
            and prof.appearance.general.scale) or 1.0
end

-- The height a frame is actually using under "Match Height of Attached
-- Frame", or nil when it is not matching (or the group is not there). For the
-- options page: the preview draws at this height and the Height slider says
-- it is being overridden, instead of both quietly showing the slider's value
-- while the real frame is a different size (user report 2026-09-26).
function UnitFrames.MatchedHeight(unit)
    local frame = frames[unit]
    local t = GetFrameConfig(unit)
    if not (frame and t) then return nil end
    return MatchedAttachHeight(unit, frame, t, ScaleSetting())
end

local function WatchAttached(self, elapsed)
    self.t = (self.t or 0) + elapsed
    if self.t < ATTACH_WATCH_INTERVAL then return end
    self.t = 0
    if InCombatLockdown() or applyingLayout then return end

    local scale
    for _, unit in ipairs(ALL_UNITS) do
        local frame = frames[unit]
        local t = GetFrameConfig(unit)
        if frame and FrameEnabled(unit) and IsAttached(unit) then
            if RectSignature(UsableAttachTarget(t, frame)) ~= attachSeen[unit] then
                -- A matched height has to go through the full layout pass (the
                -- health bar is sized off it), which re-places the frame too.
                -- Only on a change, so it costs nothing while nothing moves.
                if t.matchAttachHeight and not StackIndex(unit) then
                    ApplyLayout()
                    return
                end
                scale = scale or ScaleSetting()
                if not PlaceAttached(unit, frame, t, scale) then
                    frame:ClearAllPoints()
                    local dx, dy = StackOffset(t, StackIndex(unit))
                    frame:SetPoint("CENTER", UIParent, "CENTER",
                        ((t.anchorX or 0) + dx) / scale, ((t.anchorY or 0) + dy) / scale)
                end
            end
        end
    end
end

-- Run the watcher only while something is attached. Called at the end of
-- every ApplyLayout, which is the only place an attachment can start or stop.
local function UpdateAttachWatcher()
    local any = false
    for _, unit in ipairs(ALL_UNITS) do
        if frames[unit] and FrameEnabled(unit) and IsAttached(unit) then any = true break end
    end
    if any and not attachWatcher then
        attachWatcher = CreateFrame("Frame")
        attachWatcher:SetScript("OnUpdate", WatchAttached)
    end
    if attachWatcher then attachWatcher:SetShown(any) end
end

-- ResourceBar.onApplied. A cast bar attached to one of the resource bar's
-- frames falls back under its own unit frame while that frame is hidden (see
-- CastBar.ApplyPosition), so every time the resource bar may have shown or
-- hidden one, the attached cast bars are placed again. Plain frames, so this
-- is fine in combat -- which matters, since a form change mid-fight can empty
-- the points row.
local function ReplaceResourceAttachedCastBars()
    local CB = SquizzFrames.UnitFrameCastBar
    if not (CB and CB.ApplyPosition and CB.RESOURCE_FRAME) then return end
    for unit, bar in pairs(castBars) do
        local t = GetFrameConfig(unit)
        local c = t and t.castBar
        if c and c.positionMode == "anchor"
           and CB.RESOURCE_FRAME[c.attachTo] and CastBarEnabled(unit) then
            CB.ApplyPosition(bar, frames[unit], c)
        end
    end
end

-- not a protected call, so it applies in combat too.
function UnitFrames.ApplyOpacity()
    local cfg = GetConfig()
    local a = (cfg and cfg.opacity) or 1
    for _, unit in ipairs(ALL_UNITS) do
        if frames[unit] then frames[unit]:SetAlpha(a) end
        local bar = _G["SquizzFramesCastBar" .. unit]
        if bar then bar:SetAlpha(a) end
    end
end

function ApplyLayout()
    UnitFrames.ApplyOpacity()
    if applyingLayout then return end
    if InCombatLockdown() then
        if not applyRetryFrame then
            applyRetryFrame = CreateFrame("Frame")
            applyRetryFrame:SetScript("OnEvent", function(self)
                self:UnregisterEvent("PLAYER_REGEN_ENABLED")
                ApplyLayout()
            end)
        end
        applyRetryFrame:RegisterEvent("PLAYER_REGEN_ENABLED")
        return
    end
    if not next(frames) then return end
    applyingLayout = true

    -- The resource bar's frames must EXIST before the per-unit loop places the
    -- cast bars, since a cast bar can attach to one; otherwise the first pass
    -- found nothing and burnt an anchor retry. It is still applied after the
    -- loop, below -- and its onApplied callback re-places those cast bars.
    local RBpre = SquizzFrames.ResourceBar
    if RBpre and not RBpre.bar then
        RBpre.Create()
        RBpre.CreateMover()
    end
    if RBpre then RBpre.onApplied = ReplaceResourceAttachedCastBars end

    local prof = GetProfile()
    local scale = (prof and prof.appearance and prof.appearance.general
                   and prof.appearance.general.scale) or 1.0

    -- Normalise the mirrored pair BEFORE placing anything, with player as the
    -- authority. This is what makes ticking the option take effect
    -- immediately: without it the target would keep whatever asymmetric
    -- position it already had until the next time somebody dragged one of
    -- them. Dragging the TARGET still works, because StopDrag writes both
    -- anchors, so player already holds the mirrored value by the time this
    -- runs.
    if MirrorPartnerFor("player") then
        local pt = GetFrameConfig("player")
        local tt = GetFrameConfig("target")
        if pt and tt then
            tt.anchorX = -(pt.anchorX or 0)
            tt.anchorY = pt.anchorY or 0
        end
    end

    for _, unit in ipairs(ALL_UNITS) do
        local frame = frames[unit]
        local t = GetFrameConfig(unit)
        if frame and t then
            if not FrameEnabled(unit) then
                UnregisterUnitWatch(frame)
                frame:Hide()
                -- Still scaled: a cast bar that outlives its frame (see
                -- CastBarEnabled) takes its scale from it.
                frame:SetScale(scale)
            else
                local w = t.width or 180
                local h = MatchedAttachHeight(unit, frame, t, scale) or t.height or 46
                local ph = t.powerHeight or 0
                local gap = (ph > 0) and (t.powerGap or 1) or 0

                -- Bar texture is applied here rather than in UpdateHealth/
                -- UpdatePower: it changes only on a settings edit, and both of
                -- those run on every health tick.
                local barTexture = GetBarTexture()
                if frame.healthBar then frame.healthBar:SetStatusBarTexture(barTexture) end
                if frame.powerBar then frame.powerBar:SetStatusBarTexture(barTexture) end

                -- Border. Created lazily rather than in OnLoad because
                -- BuiltIn_Update.lua loads AFTER this module, so the factory
                -- does not exist yet at frame-creation time -- but ApplyLayout
                -- only ever runs from OnEnable, long after everything is in
                -- memory. Same runtime-not-load-time reasoning as the resource
                -- bar's border.
                local bcfg = t.border
                if not frame.border then
                    local BU = SquizzFrames.modules and SquizzFrames.modules["BuiltIn_Update"]
                    if BU and BU.CreateBorderIndicator then
                        frame.border = BU.CreateBorderIndicator(frame, "Border")
                        -- Level 5: ABOVE the portrait (4) so the border closes
                        -- around an inside portrait rather than being cut by
                        -- it, and BELOW the text host (7) so the name still
                        -- reads over it. The documented stack is
                        -- healthBar 1 -> powerBar/absorbs 2 -> icons 3 ->
                        -- portrait 4 -> BORDER 5 -> text 7. Do not copy the
                        -- tank tracker's 4 here; that would collide.
                        frame.border:SetFrameLevel((frame:GetFrameLevel() or 1) + 5)
                    end
                end
                if frame.border then
                    if bcfg and bcfg.enabled then
                        local pad = bcfg.padding or 0
                        frame.border:ClearAllPoints()
                        frame.border:SetPoint("TOPLEFT", frame, "TOPLEFT", -pad, pad)
                        frame.border:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", pad, -pad)
                        frame.border:SetThickness(bcfg.thickness or 1)
                        local bc = bcfg.color or {0, 0, 0, 1}
                        frame.border:SetColor(bc[1] or 0, bc[2] or 0, bc[3] or 0, bc[4] or 1)
                        frame.border:Show()
                    else
                        frame.border:Hide()
                    end
                end

                frame:SetScale(scale)
                frame:SetSize(w, h)
                frame:ClearAllPoints()

                -- Attached to a cooldown group, or free. An attachment whose
                -- target has not appeared yet falls back to the free position
                -- until the watcher sees it arrive.
                if not PlaceAttached(unit, frame, t, scale) then
                    -- The stack: anchorX/anchorY place boss1 and every later
                    -- frame steps off it (StackOffset). 0,0 for everything else.
                    local dx, dy = StackOffset(t, StackIndex(unit))
                    frame:ClearAllPoints()
                    frame:SetPoint("CENTER", UIParent, "CENTER",
                        ((t.anchorX or 0) + dx) / scale, ((t.anchorY or 0) + dy) / scale)
                end

                -- The health bar is anchored TOP-LEFT/RIGHT in XML and given
                -- its height here, so the power bar (anchored to the bottom)
                -- and the gap between them come out of the frame's total
                -- height rather than overflowing it.
                if frame.healthBar then
                    frame.healthBar:SetHeight(math.max(1, h - ph - gap))
                end
                if frame.powerBar then
                    if ph > 0 then
                        frame.powerBar:SetHeight(ph)
                        frame.powerBar:Show()
                    else
                        frame.powerBar:Hide()
                    end
                end

                -- Portrait before the font pass: an INSIDE portrait eats into
                -- the space the text has, and ApplyFrameFont needs that inset.
                local P = SquizzFrames.UnitFramePortrait
                local inset = 0
                if P and portraits[unit] then
                    inset = P.ApplySettings(portraits[unit], frame, t) or 0
                    -- Text always draws OVER the portrait (and its 3D model,
                    -- one level above the holder), so a readout offset onto
                    -- the portrait stays visible. OnLoad sets the text host
                    -- high already; this only ever raises it.
                    local host = frame.textHost
                    local want = (portraits[unit]:GetFrameLevel() or 0) + 3
                    if host and host:GetFrameLevel() < want then
                        host:SetFrameLevel(want)
                    end
                end

                local pside = (t.portrait and t.portrait.side) or "LEFT"
                ApplyFrameFont(frame, t, inset, pside)

                -- Aura rows. Requested here rather than at creation so a
                -- container only exists for a row that is actually on.
                local A = SquizzFrames.UnitFrameAuras
                local rows = auraRows[unit]
                if A and rows then
                    A.ApplySettings(rows.buffs, frame, t, "buffs")
                    A.ApplySettings(rows.debuffs, frame, t, "debuffs")
                end

                -- AFTER the health bar has its final height above: the absorb
                -- overlays pin to the health bar, so applying them first would
                -- size them against the previous height.
                local IC = SquizzFrames.UnitFrameIcons
                if IC and iconSets[unit] then
                    IC.ApplySettings(iconSets[unit], frame, t)
                end

                local AB = SquizzFrames.UnitFrameAbsorbs
                if AB and absorbSets[unit] then
                    AB.ApplySettings(absorbSets[unit], frame, t, barTexture)
                end

                local HL = SquizzFrames.UnitFrameHighlights
                if HL then HL.ApplySettings(frame, t) end

                local DP = SquizzFrames.UnitFrameDispels
                if DP then DP.ApplySettings(frame, t) end

                RegisterUnitWatch(frame)
            end

            -- Cast bar settings are applied for DISABLED frames too: a bar
            -- placed elsewhere keeps running (CastBarEnabled), and otherwise
            -- its own enabled=false path hides a bar left over from before
            -- the frame was switched off.
            local CB = SquizzFrames.UnitFrameCastBar
            local bar = castBars[unit]
            if CB and bar then
                if CastBarEnabled(unit) then
                    CB.ApplySettings(bar, frame, t, GetBarTexture())
                    -- Re-derive immediately: enabling a bar mid-cast, or a
                    -- settings change during one, should show the cast in
                    -- progress rather than waiting for the next one.
                    CB.StartCast(bar, unit)
                else
                    CB.ApplySettings(bar, frame, {castBar = {enabled = false}})
                end
            end
        end
    end

    applyingLayout = false

    UpdateAttachWatcher()

    -- The resource bar. Applied here so a settings edit reaches it through the
    -- same UnitFramesChanged -> ApplyLayout path as everything else, but
    -- OUTSIDE the per-unit loop and gated only on its own `enabled` -- it is
    -- deliberately usable with the unit frames themselves switched off. See
    -- ResourceBar.lua's header.
    --
    -- BEFORE the anchor-retry check below, not after: it shares the cast bar's
    -- anchorRetryWanted flag (it can target the same load-on-demand CDM
    -- viewers), so applying it afterwards would leave its request sitting
    -- unread until some unrelated edit triggered the next layout pass.
    local RB = SquizzFrames.ResourceBar
    if RB then
        if not RB.bar then
            RB.Create()
            RB.CreateMover()
        end
        local prof2 = GetProfile()
        local rcfg = prof2 and prof2.unitFrames and prof2.unitFrames.resourceBar
        RB.ApplySettings(rcfg, GetBarTexture())
    end

    -- A bar asked to anchor to a frame that does not exist yet -- the
    -- Cooldown Manager viewers are load-on-demand, so the global is genuinely
    -- nil until Blizzard_CooldownViewer loads. Retry a few times rather than
    -- leaving the bar on its fallback for the session; the counter stops this
    -- becoming a permanent 2s poll when the target simply never appears.
    local CBmod = SquizzFrames.UnitFrameCastBar
    if CBmod and CBmod.anchorRetryWanted then
        CBmod.anchorRetryWanted = false
        anchorRetries = (anchorRetries or 0) + 1
        -- Half-second steps over the same ten seconds: a Squizzumables group
        -- turns up about half a second after login, and a 2s step left the
        -- resource bar visibly in the wrong place until the retry landed.
        if anchorRetries <= 20 then
            C_Timer.After(0.5, function() ApplyLayout() end)
        end
    end

    if SquizzFrames.editMode then
        UnitFrames:SetEditMode(true)
    end

    UpdateAll()
end

-----------------------------------------------------------------------
-- Derived-unit polling (target of target / focus target)
-----------------------------------------------------------------------

-- UNIT_TARGET covers most transitions, but not all of them, and there is no
-- event at all for "my target's target's health changed while the token stayed
-- the same". A 0.25s poll is what Blizzard itself falls back to. Self-stopping:
-- the ticker only exists while at least one derived frame is enabled and shown,
-- so the common case (both disabled) costs nothing.
local function EnsureTotPoller()
    local wanted = false
    for unit in pairs(DERIVED_UNITS) do
        local frame = frames[unit]
        if FrameEnabled(unit) and frame and frame:IsShown() then wanted = true break end
    end

    if not wanted then
        if totPoller then
            totPoller:Cancel()
            totPoller = nil
        end
        return
    end
    if totPoller then return end

    totPoller = C_Timer.NewTicker(0.25, function()
        local stillWanted = false
        for unit in pairs(DERIVED_UNITS) do
            local frame = frames[unit]
            if FrameEnabled(unit) and frame and frame:IsShown() then
                stillWanted = true
                UpdateFrame(frame)
            end
        end
        if not stillWanted and totPoller then
            totPoller:Cancel()
            totPoller = nil
        end
    end)
end

-----------------------------------------------------------------------
-- Public API (ClickCasting + Indicators reach the module through these,
-- matching PartyFrames'/PetFrames' own accessors exactly so the consumers
-- need no special-casing)
-----------------------------------------------------------------------

function UnitFrames:IterateButtons(func)
    for _, frame in pairs(frames) do
        func(frame)
    end
end

function UnitFrames.FindButtonByUnit(unit)
    return frames[unit]
end

function UnitFrames.ApplyLayout()
    ApplyLayout()
end

-- Re-render every frame's text slots. Called by Nicknames.RefreshAllNames --
-- these frames are outside the indicator system, so they have no
-- _sfNameUpdater closure for it to invoke; re-running the text pass is the
-- equivalent.
function UnitFrames.RefreshTexts()
    for _, frame in pairs(frames) do
        if frame.unit and UnitExists(frame.unit) then
            UpdateTexts(frame)
        end
    end
end

-- Exposed for the options-page preview (Preview.lua) so it renders text and
-- colours through the EXACT code the real frames use. A preview with its own
-- copy of the formatting rules is a preview that lies the moment either side
-- changes -- and this one has already had to encode a pile of secret-value
-- handling that would be miserable to duplicate.
UnitFrames.FormatToken = function(unit, token) return FormatToken(unit, token) end
UnitFrames.ResolveHealthColor = function(unit, t) return ResolveHealthColor(unit, t) end

-- Text-element rendering, likewise shared with the preview. The anchor,
-- justification, portrait-inset and colour rules all have to match the real
-- frame exactly or the preview stops being a preview -- it's the same reason
-- FormatToken is exported rather than reimplemented.
UnitFrames.TEXT_ELEMENTS = TEXT_ELEMENTS
UnitFrames.TextJustify = TextJustify
UnitFrames.TextInsetShift = TextInsetShift
UnitFrames.TextColor = function(unit, t, elem) return TextColor(unit, t, elem) end

function UnitFrames.HasVisibleFrames()
    for _, frame in pairs(frames) do
        if frame:IsShown() then return true end
    end
    return false
end

-----------------------------------------------------------------------
-- Lifecycle
-----------------------------------------------------------------------

function UnitFrames:OnInitialize()
    -- Registered on SELF, never on the SquizzFrames root: CallbackHandler keys
    -- by (owner, message) and keeps exactly one handler per pair, so
    -- registering these on the addon object would silently replace
    -- PartyFrames'/PetFrames' handlers for the same messages. This bit the
    -- project twice already -- see CLAUDE.md's "Event/Message Owner Collisions".
    self:RegisterMessage("UnitFramesChanged", function()
        ApplyLayout()
        EnsureTotPoller()
    end)
    self:RegisterMessage("ProfileChanged", function()
        ApplyLayout()
        EnsureTotPoller()
    end)
    -- The shared Appearance settings (bar texture above all) fire
    -- LayoutChanged, not UnitFramesChanged -- that dropdown predates this
    -- module and belongs to the party layout. Without this the texture only
    -- took effect on the next reload, which reads as "the setting is ignored".
    -- PetFrames listens for the same message for the same reason.
    self:RegisterMessage("LayoutChanged", function()
        ApplyLayout()
    end)
    self:RegisterMessage("FrameOpacityChanged", function() UnitFrames.ApplyOpacity() end)
    self:RegisterMessage("EditModeChanged", function(_, enabled)
        self:SetEditMode(enabled)
    end)
    self:RegisterMessage("LockChanged", function(_, isLocked)
        if isLocked and SquizzFrames.editMode then self:SetEditMode(false) end
    end)
end

function UnitFrames:OnEnable()
    local function init()
        if initialized then
            ApplyLayout()
            EnsureTotPoller()
            return
        end

        CreateFrames()
        ApplyLayout()
        UpdateAll()
        initialized = true

        -- Click-casting: same deterministic first apply PetFrames does, rather
        -- than waiting on an unrelated event to trigger the cascade.
        local cc = SquizzFrames.modules and SquizzFrames.modules["ClickCasting"]
        if cc and cc.ApplyToAll then cc:ApplyToAll() end

        -- Filtered to this module's own tokens (Utils.lua's UnitEvents) --
        -- ALL_UNITS is the very list `frames` is keyed by, so nothing else
        -- could match. Before, every nameplate's health tick reached here.
        local function onUnitEvent(_, unit)
            local frame = unit and frames[unit]
            if frame then UpdateFrame(frame) end
        end
        local UE = SquizzFrames.UnitEvents
        local function RegisterOwn(event, fn)
            UE.Register(self, ALL_UNITS, event, fn)
        end
        RegisterOwn("UNIT_HEALTH", onUnitEvent)
        RegisterOwn("UNIT_MAXHEALTH", onUnitEvent)
        RegisterOwn("UNIT_POWER_UPDATE", onUnitEvent)
        RegisterOwn("UNIT_MAXPOWER", onUnitEvent)
        RegisterOwn("UNIT_DISPLAYPOWER", onUnitEvent)
        RegisterOwn("UNIT_CONNECTION", onUnitEvent)
        RegisterOwn("UNIT_NAME_UPDATE", onUnitEvent)
        RegisterOwn("UNIT_LEVEL", onUnitEvent)
        RegisterOwn("UNIT_FACTION", onUnitEvent)

        -- Absorb overlays (Absorbs.lua). UNIT_HEALTH above already refreshes
        -- the shield bar whenever health moves, but an absorb can be applied
        -- or consumed with no health change at all -- a shield landing before
        -- the first hit is the common case -- so both absorb events are needed
        -- in their own right.
        RegisterOwn("UNIT_ABSORB_AMOUNT_CHANGED", onUnitEvent)
        RegisterOwn("UNIT_HEAL_ABSORB_AMOUNT_CHANGED", onUnitEvent)

        -- State icons (Icons.lua). No unit argument on either of these, so
        -- they refresh everything -- both are rare and the pass is cheap.
        --
        -- The combat icon needs REGEN_DISABLED/ENABLED rather than a unit
        -- event because UnitAffectingCombat changing is not itself an event;
        -- and the leader icon needs the roster because leadership changes
        -- hands with no per-unit event either.
        local function RefreshAll()
            for _, frame in pairs(frames) do
                if frame.unit and UnitExists(frame.unit) then UpdateFrame(frame) end
            end
        end
        -- Target highlight depends on who your TARGET is, which is a
        -- frame-wide question rather than a per-unit one -- every frame has to
        -- re-evaluate, not just the target frame. Threat drives the aggro
        -- border the same way.
        local function RefreshHighlights()
            local HLmod = SquizzFrames.UnitFrameHighlights
            if not HLmod then return end
            for _, f in pairs(frames) do
                if f.unit and UnitExists(f.unit) then HLmod.Update(f) end
            end
        end
        self:RegisterEvent("UNIT_THREAT_SITUATION_UPDATE", RefreshHighlights)

        self:RegisterEvent("PLAYER_REGEN_DISABLED", RefreshAll)
        self:RegisterEvent("PLAYER_REGEN_ENABLED", RefreshAll)
        self:RegisterEvent("GROUP_ROSTER_UPDATE", RefreshAll)
        self:RegisterEvent("PARTY_LEADER_CHANGED", RefreshAll)
        self:RegisterEvent("RAID_TARGET_UPDATE", RefreshAll)  -- raid target marker icon

        -- Token reassignment. RegisterUnitWatch handles the SHOW/HIDE of these
        -- frames on its own; what it does not do is refresh the contents when
        -- the token now points at somebody else, which is exactly what these
        -- three events mean.
        -- A token pointing at somebody new means the cast bar must be
        -- re-derived from scratch, not just left alone: the previous unit's
        -- cast has to clear, and the new one's cast (already in progress, so
        -- no START event is coming) has to appear.
        local function RederiveCast(unit)
            local CB = SquizzFrames.UnitFrameCastBar
            local bar = castBars[unit]
            if not (CB and bar and CastBarEnabled(unit)) then return end
            CB.StartCast(bar, unit)
        end

        -- Aura rows need the same treatment as the cast bar when a token is
        -- repointed, and for the same reason: the token string is unchanged,
        -- so nothing the container listens for tells it the unit behind
        -- "target" is now somebody else. Without this the row kept showing the
        -- previous target's auras. See Auras.ForceRefresh.
        local function RederiveAuras(unit)
            local A = SquizzFrames.UnitFrameAuras
            if A and A.ForceRefresh then A.ForceRefresh(unit) end
            -- Dispels bind a container the same way and go stale the same
            -- way, so they ride along rather than needing a second call site
            -- at every token-change event.
            local DPmod = SquizzFrames.UnitFrameDispels
            if DPmod and DPmod.Refresh then DPmod.Refresh(unit) end
        end

        self:RegisterEvent("PLAYER_TARGET_CHANGED", function()
            local f = frames.target;       if f then UpdateFrame(f) end
            local d = frames.targettarget; if d then UpdateFrame(d) end
            RederiveCast("target")
            RederiveCast("targettarget")
            RederiveAuras("target")
            RederiveAuras("targettarget")
            local HLmod = SquizzFrames.UnitFrameHighlights
            if HLmod then
                for _, f in pairs(frames) do
                    if f.unit and UnitExists(f.unit) then HLmod.Update(f) end
                end
            end
            EnsureTotPoller()
        end)
        self:RegisterEvent("PLAYER_FOCUS_CHANGED", function()
            local f = frames.focus;       if f then UpdateFrame(f) end
            local d = frames.focustarget; if d then UpdateFrame(d) end
            RederiveCast("focus")
            RederiveCast("focustarget")
            RederiveAuras("focus")
            RederiveAuras("focustarget")
            EnsureTotPoller()
        end)
        -- Fires on the OWNER token when that unit's target changes, which is
        -- the derived frames' primary (if imperfect) signal -- see
        -- EnsureTotPoller for why a poll backs it up.
        -- Only the owners' tokens: UNIT_TARGET fires every time ANY unit
        -- changes target, nameplates included, and only these two matter.
        UE.Register(self, DERIVED_OWNER_UNITS, "UNIT_TARGET", function(_, unit)
            for derived, owner in pairs(DERIVED_UNITS) do
                if unit == owner then
                    local f = frames[derived]
                    if f then UpdateFrame(f) end
                    RederiveAuras(derived)
                end
            end
        end)

        -- Vehicle transitions rewrite which unit the frame's secure attribute
        -- resolves to (toggleForVehicle), so the visible contents change
        -- without any unit event firing for them.
        RegisterOwn("UNIT_ENTERED_VEHICLE", onUnitEvent)
        RegisterOwn("UNIT_EXITED_VEHICLE", onUnitEvent)

        -- Portraits. UNIT_PORTRAIT_UPDATE covers the 2D texture going stale;
        -- UNIT_MODEL_CHANGED is what a 3D portrait needs when the unit's model
        -- is swapped (shapeshift, transformation) under an unchanged token.
        RegisterOwn("UNIT_PORTRAIT_UPDATE", onUnitEvent)
        RegisterOwn("UNIT_MODEL_CHANGED", onUnitEvent)
        -- Elite / rare icon and portrait dragon.
        RegisterOwn("UNIT_CLASSIFICATION_CHANGED", onUnitEvent)
        -- No unit argument: it means "portrait art that was not resolvable
        -- before now is". Without it, a portrait that failed the availability
        -- gate (unit not yet streamed) keeps its question-mark fallback until
        -- some unrelated event happens to refresh the frame.
        self:RegisterEvent("PORTRAITS_UPDATED", function()
            for _, frame in pairs(frames) do
                if frame.unit and UnitExists(frame.unit) then UpdateFrame(frame) end
            end
        end)

        -- Boss frames. RegisterUnitWatch drives show/hide off UnitExists, but
        -- it does not refresh CONTENTS when an encounter swaps which NPC is
        -- behind bossN -- that is what these two are for.
        -- UNIT_TARGETABLE_CHANGED additionally fires for a boss phasing out
        -- and back in mid-encounter, where the token never stops existing.
        local function RefreshBossFrames()
            for _, unit in ipairs(BOSS_UNITS) do
                local f = frames[unit]
                if f and FrameEnabled(unit) then
                    UpdateFrame(f)
                    -- bossN is the same stable-token/changing-unit shape as
                    -- target: an encounter swapping which NPC is behind it
                    -- leaves the aura row on the previous one.
                    RederiveAuras(unit)
                end
            end
        end
        self:RegisterEvent("INSTANCE_ENCOUNTER_ENGAGE_UNIT", RefreshBossFrames)
        self:RegisterEvent("UNIT_TARGETABLE_CHANGED", function(_, unit)
            if IsBossUnit(unit) or IsArenaUnit(unit) then
                local f = frames[unit]
                if f then UpdateFrame(f) end
                RederiveAuras(unit)
            end
        end)

        -- Arena frames. The same stable-token/changing-unit shape as boss:
        -- ARENA_OPPONENT_UPDATE fires as an opponent is first seen, goes out
        -- of sight (stealth) and comes back, and between rounds of a Solo
        -- Shuffle, where arenaN becomes somebody else.
        self:RegisterEvent("ARENA_OPPONENT_UPDATE", function(_, unit)
            if IsArenaUnit(unit) then
                local f = frames[unit]
                if f and FrameEnabled(unit) then
                    UpdateFrame(f)
                    RederiveAuras(unit)
                end
            end
        end)

        -- Cast bars. One handler for the whole UNIT_SPELLCAST_* family,
        -- dispatched by unit and delegated to CastBar's own event mapping so
        -- the event-to-action table lives next to the functions it drives.
        --
        -- arg2 is the castID/castGUID on every one of these events; CastBar
        -- uses it to ignore a stale stop for a cast that already ended.
        local CB = SquizzFrames.UnitFrameCastBar
        if CB then
            -- Deliberately does NOT forward the event's cast identifier: its
            -- argument position differs per event in this family, so there is
            -- no single arg to pass. CastBar re-derives from the API instead
            -- -- see the comment above CastBar.StopCast.
            local function onCastEvent(event, unit)
                local bar = unit and castBars[unit]
                if not bar then return end
                if not CastBarEnabled(unit) then return end
                CB.HandleEvent(bar, unit, event)
            end
            for _, event in ipairs(CB.EVENTS) do
                self:RegisterEvent(event, onCastEvent)
            end

            -- A frame tracked for width matching (the CDM viewers above all)
            -- resizes itself as its contents change, so re-run the layout when
            -- it does. Coalesced through ApplyLayout, which is idempotent.
            CB.SetMatchResizeCallback(function()
                if not applyingLayout then ApplyLayout() end
            end)
        end

        -- SPEC AND TALENT CHANGES. Nothing here listened for either, so a bar
        -- whose width matches a Cooldown Manager row kept the OLD spec's width
        -- indefinitely (user report). The OnSizeChanged hook above was meant
        -- to cover it and does not reliably: it only exists at all once a
        -- width actually resolved in "match" mode, and the CDM rows do not
        -- always resize the hooked frame itself when their contents change.
        -- Listening for the cause rather than inferring it from a side effect
        -- is the fix; the hook stays as the live-tracking path.
        --
        -- ProfileChanged was NOT already covering this. It only fires when
        -- profile auto-switching is on AND the new spec maps to a different
        -- profile -- change talents, or swap between two specs sharing one
        -- profile, and nothing fired at all.
        --
        -- Re-applied on a delay, and twice: Blizzard's Cooldown Manager
        -- relayouts on these same events, so reading its width in the same
        -- frame gets the width it is about to stop having.
        local function ReapplySoon()
            C_Timer.After(0.3, function() ApplyLayout() end)
            C_Timer.After(1.0, function() ApplyLayout() end)
        end
        -- Registered on the module object, which is its own CallbackHandler
        -- owner -- Core.lua registers PLAYER_SPECIALIZATION_CHANGED on the
        -- ADDON ROOT for profile switching, and one handler per (owner, event)
        -- means putting ours there would silently kill its.
        self:RegisterEvent("PLAYER_SPECIALIZATION_CHANGED", ReapplySoon)
        self:RegisterEvent("ACTIVE_PLAYER_SPECIALIZATION_CHANGED", ReapplySoon)
        self:RegisterEvent("PLAYER_TALENT_UPDATE", ReapplySoon)
        self:RegisterEvent("TRAIT_CONFIG_UPDATED", ReapplySoon)
        -- Swapping talent LOADOUTS changes the tracked cooldowns without
        -- necessarily firing any of the four above.
        self:RegisterEvent("ACTIVE_COMBAT_CONFIG_CHANGED", ReapplySoon)

        EnsureTotPoller()

        if SquizzFrames.editMode then self:SetEditMode(true) end
    end

    if InCombatLockdown() then
        local waiter = CreateFrame("Frame")
        waiter:RegisterEvent("PLAYER_REGEN_ENABLED")
        waiter:SetScript("OnEvent", function(self)
            self:UnregisterEvent("PLAYER_REGEN_ENABLED")
            init()
        end)
    else
        init()
    end
end

function UnitFrames:OnDisable()
    for _, frame in pairs(frames) do
        UnregisterUnitWatch(frame)
        frame:Hide()
    end
    if totPoller then totPoller:Cancel(); totPoller = nil end
    initialized = false
end

SquizzFrames.modules = SquizzFrames.modules or {}
SquizzFrames.modules["UnitFrames"] = UnitFrames
