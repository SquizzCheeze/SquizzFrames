--[[ SquizzFrames Welcome / release notes

    The first-run greeting and the "what changed" note after an update.

    One frame serves both: they differ only in their heading and their body, and
    both are "say this once, then never again".

    Ported from Squizzumables' Core/Welcome.lua, which solved this first. Its
    hard-won details are carried over deliberately and noted where they matter
    -- the scrolling body, the three-way first-run/update/nothing decision, and
    reading the seen-version straight off the SavedVariable root.

    WHY THE NOTES ARE DUPLICATED HERE rather than read from CHANGELOG.txt: an
    addon cannot read its own text files at runtime. Anything shown in game has
    to live in Lua, and duplicating a 900-line changelog would guarantee the
    copy rots. A handful of lines per release is worth keeping in step by hand;
    the full history stays in CHANGELOG.txt for anyone who wants it.

    So this is a HIGHLIGHT list, not a changelog. Keep it to what a player
    would notice.
]]

local SquizzFrames = _G["SquizzFrames"]
if not SquizzFrames then return end

local addonName = "SquizzFrames"
local W = SquizzFrames.Widgets

local Welcome = {}
SquizzFrames.Welcome = Welcome

-- Highlights per version, newest first, keyed by the .toc Version string.
-- ADD A NEW ENTRY AS PART OF RELEASING -- see CLAUDE.md's Releasing section.
-- A version with no entry still shows the update frame, just without bullets.
local RELEASE_NOTES = {
    ["2.13"] = {
        "CC Indicator: no longer shows the wrong debuffs for a group member in another zone.",
        "Someone joining from far away no longer keeps a blank white frame: it redraws when their details arrive.",
    },
    ["2.12"] = {
        "Portraits: the elite dragon no longer flips from side to side on a portrait at the frame's left.",
        "WoW Forever: the elite dragon now sits round the portrait where Blizzard's does.",
    },
    ["2.11"] = {
        "Ready for patch 12.1.7.",
    },
    ["2.10"] = {
        "Unit frames: an Elite / Rare icon, gold for elites and bosses, silver for rares. On by default for target, focus and boss frames. Icons section.",
        "Portraits: Blizzard's elite dragon round the portrait, gold for elite, silver for rare, winged for a boss. Portrait section, on by default.",
        "Party and Raid: with Frame Opacity below 100%, the health bar no longer shows through the power bar and mana row.",
    },
    ["2.9"] = {
        "Unit frames: a Target Marker icon (skull, cross, star...) on every frame, on by default for your target. Icons section.",
        "Party and Raid: a Frame Opacity slider right on the page, under Layout Options.",
        "WoW Forever: click casting can cast a chosen spell rank per binding, or the highest as before.",
        "My Mana Row no longer lets the health bar show through around it.",
    },
    ["2.8"] = {
        "Mana in any form: an optional thin mana bar on the Resource Bar, your own party/raid frame and the player frame, shown while your power bar is on rage or energy (druid forms). Off by default.",
    },
    ["2.7"] = {
        "Unit frames: text moved over the portrait (the Level text, for example) now shows on top of it instead of behind it.",
    },
    ["2.6"] = {
        "Unit frames: the Level text can colour itself by difficulty (grey to red) for units you can attack. On by default, under Level.",
        "Click-casting no longer causes \"script ran too long\" in a full raid.",
        "WoW Forever: out-of-range fading works again.",
    },
    ["2.5"] = {
        "New Level Text indicator for party and raid frames (Indicators > Vitals). Off by default, and hides anyone at max level unless you untick it.",
        "Resource bar: Druids get Combo Points in Cat Form whatever their specialization, on retail and WoW Forever.",
    },
    ["2.4.1"] = {
        "WoW Forever: the spell lists on Healer HoTs and the other indicators no longer overlap. A spell with many ranks shows how many, and hovering it lists every ID.",
    },
    ["2.4"] = {
        "Unit Frames > General: \"Always Hide Blizzard's\" Player, Target and Focus Frame, even with your own frame switched off.",
        "A cast bar placed on its own, or attached elsewhere, keeps working with its unit frame switched off.",
        "Turning a party into a raid (or back) in combat now swaps frames straight away.",
        "Click-cast fixes: removed bindings stop working at once, and wheel/key bindings no longer stick after a frame disappears under the cursor.",
        "Less work in busy fights: the frames only listen for the units they show, not every nameplate on screen.",
    },
    ["2.3"] = {
        "WoW Forever: your hunter pet's happiness shows as an icon on your pet's frame, with mood, damage and loyalty in its tooltip.",
        "WoW Forever: Name Text can hide surnames (Indicators > Name Text > Hide Surname).",
    },
    ["2.2"] = {
        "Now runs on WoW Forever as well as retail, with Forever's spells in the indicators, click-casting and Party Cooldowns.",
        "Share profiles with Import / Export on the Profiles page. An import always arrives as a new profile.",
        "Members leaving, joining or being re-sorted during combat now update straight away, and a mid-fight joiner gets a full frame with all indicators.",
    },
    ["2.1"] = {
        "Party Cooldowns (Tools > Party Cooldowns): your group's defensives, externals and group-wide cooldowns as icons on their party frames, with countdowns - and it keeps working in combat and in keys. Off by default.",
        "Cooldown lengths follow each player's spec and talents, talent cooldowns nobody took are hidden, and two-charge spells show when a charge is left.",
        "Potions too: everyone's combat potion, plus your own health potion and Healthstone.",
        "Place them below, above or beside the frames, in as many rows as you like, and tick off any spell you don't care about.",
    },
    ["2.0.1"] = {
        "With Squizzumables, a resource bar or cast bar attached to a Cooldown Manager row no longer loads in the wrong place and jumps into position after login or /reload.",
    },
    ["2.0"] = {
        "A new options window, shared with Squizzumables: the theme's colours, a search box that finds any setting, and live previews down the right.",
        "One theme for both addons: Squizz Gold, Dark Glass, Class Colour, Rainbow or Minimal (General page).",
        "Edit Mode shows a full party or raid so you can place the frames without a group, and every frame gets click-to-select and arrow-key nudging. Blizzard's Edit Mode turns it on too.",
        "/squizz opens one window for SquizzFrames and Squizzumables together.",
        "Hover any setting for a tooltip saying what it does.",
        "The Status Icon no longer fades with out-of-range players.",
        "First-run setup: pick your role, the extras you want, place your frames and choose a theme. Run Setup below, or /sf setup any time.",
    },
    ["1.40"] = {
        "Fixed a \"LibSharedMedia: Attempt to register a file that doesn't exist\" error at login (seen with BigWigs installed).",
    },
    ["1.39"] = {
        "Dispels can pulse: Pulse Overlay fades the dispel overlay in and out while the debuff is up.",
        "Animated Border: a marching dashed border round the health bar in the dispel type's colour, like Blizzard's new 12.1.5 look. Pick its colour, dash length, thickness and speed, and give it its own Frame Level so it sits where you want among your icon rows.",
        "Both are off by default, work on party, raid and unit frames, and keep working in combat.",
    },
    ["1.38"] = {
        "The status text's timer works: AFK, Dead, Ghost and Offline now count up (\"Dead 1:05\").",
        "Don't Fade Dead Players (Layout page): dead or ghost group members stay at full opacity however far away they are.",
        "Someone joining out of range no longer shows another member's name, or a blank one, until they come into range.",
        "Status text stays fully visible on frames faded for range, its timer can sit on the other side of the bar (Timer on Other Side), and its Frame Level now works - above a shield overlay, background and all.",
    },
    ["1.37"] = {
        "Arena frames: a new Arena tab under Unit Frames, set up like the boss frames (one stack, drag the first to move them all), with cast bars, auras and a pre-match view of each opponent's spec before the gates open. Off by default.",
        "Arena frames show each enemy's trinket, the CC on them and their diminishing returns: Blizzard's own icons, moved beside our frames.",
        "Healer HoTs can outline a HoT in gold while it is in its refresh (pandemic) window, so you know when a recast won't waste time. Turn on Highlight When Refreshable in the Healer HoTs settings, and pick its colour with Highlight Color. On 12.1.5 it pulses too.",
    },
    ["1.36"] = {
        "Click-casting a spell on a dead player now does nothing, instead of the game casting it on you - no more Lay on Hands wasted on yourself. Resurrection spells still work on the dead.",
        "Out of range can still land on you while the game's Self Cast option is on Auto; set Options > Gameplay > Combat > Self Cast to Off or Key Press to stop that too.",
    },
    ["1.35"] = {
        "Every indicator now places itself with a single Anchor Point dropdown. To sit a row outside the frame, anchor it to that edge and use the offset. Indicators you had already placed stay exactly where they were.",
        "The built-in spell checklists show one row per spell, so a spell tracked under more than one ID (like Earth Shield) ticks and unticks in one go.",
    },
    ["1.34"] = {
        "Edit Mode has an alignment grid in your class colour, with a toolbar to dim or hide it and to turn Snap on.",
        "With Snap on, a dragged frame's centre snaps to the screen's centre lines and its edges to the screen edges and the nearest other frame - Squizzumables' included.",
        "Unit frames attached to a cooldown group can match its height (Position > Match Height of Attached Frame).",
    },
    ["1.33"] = {
        "Unit frames can attach to a cooldown group - Squizzumables' groups or Blizzard's Cooldown Manager rows - with a side and X/Y offsets, under Position. They follow the group when you move it.",
        "Cast bars can attach to the Resource Bar's power bar or points row, and every Attach To list now includes Squizzumables' cooldown groups.",
        "Tank Tracker rows have a Growth setting, so extra rows can stack above instead of below.",
        "Smoother in groups and raids: no more wasted aura scans on every aura change, and the periodic aura refreshes are spread out instead of all landing in one frame.",
    },
    ["1.32"] = {
        "The unit frames now start every element at an X/Y offset of 0,0 too: the Name, Health and Level text, the buff and debuff rows, and the aura stack counts.",
        "Your profiles were updated once: anything still at its old default offset moved to 0,0, and anything you had placed yourself kept its position.",
    },
    ["1.31"] = {
        "Every indicator now starts at an X/Y offset of 0,0 on its anchor instead of a few pixels off it - built-ins, the Healer preset and new custom indicators.",
        "Your profiles were updated once: an indicator still at its old default offset moved to 0,0. Anything you had moved yourself kept its position.",
    },
    ["1.30"] = {
        "Frame Opacity on the General page: one slider each for Party, Raid, Unit Frames, Pet Frames and the Tank Tracker. It works together with Fade Out of Range.",
        "Name, Health and Power Text each have a Custom Color picker in the Indicators tab.",
        "Fixed the transparency slider in every colour picker running backwards.",
        "Fixed the unit frames' preview ignoring \"Class Color the Bar\" on the cast bar.",
    },
    ["1.29"] = {
        "Emergency Soul Link is built into click casting: choose Item, then \"Emergency Soul Link (any quality)\". One binding covers both qualities, uses the better one you are carrying, and switches by itself when that runs out.",
        "Fixed item click-cast bindings on SquizzFrames' own frames, which did nothing but throw an error on every click.",
    },
    ["1.28"] = {
        "Ping Marker: when a group member is pinged, the marker the game draws on its own raid frames now appears on yours too. It follows your \"show pings on raid frames\" setting, and sits under Alerts in the Designer with its own position and size.",
        "Debuffs has a new Filter -- Everything, Priority debuffs, Boss & role mechanics, or both -- on the party/raid indicator and on the unit frames' debuff row. It sits alongside Hide Crowd Control rather than replacing it.",
        "Everything stays the default on purpose: the narrower filters rely on the game having flagged a debuff, and show nothing at all in an encounter it has not flagged.",
        "Tank Tracker now defaults to a new \"Encounter debuffs\" filter, which shows what a fight actually applies instead of relying on the game's boss and role tagging. The old default showed an empty row in encounters that were never tagged - The Lost Explorers being the fight that found it. A filter you picked yourself is kept.",
    },
    ["1.27"] = {
        "Name, Health and Power Text now offer the same settings as the unit frames' text: a single Anchor Point instead of two dropdowns, and one Format choice instead of the Show Percentage / Show Current / Show Max tickboxes. Your current settings carry across and nothing moves.",
        "Text Width is replaced by Max Length, measured in characters, with a \"...\" on anything longer.",
        "Power Text can show current / max, on the unit frames as well.",
        "Fixed text anchored to a corner lining itself up as though it were centred - a name anchored top-right looked like it was sitting top-left.",
    },
    ["1.26"] = {
        "The five Holy Power runes are available as a resource point shape. Point Style \"Shape\", then \"Holy Power Runes\" - the row lays all five out in order like the game's own bar, and they take any colour you pick exactly.",
        "Boss frames with aura rows above or below now make room for them, instead of the auras running into the next boss frame. Spacing is a minimum now: the gap opens up on its own to fit the rows.",
    },
    ["1.25"] = {
        "Font dropdowns show each font in its own typeface, so you can see what you are picking before you apply it.",
        "Open dropdown lists now follow the page when you scroll, instead of staying behind and floating away from their dropdown.",
        "Tank Tracker icon rows wrap onto a second line properly. The Rows setting never actually did anything before - on your frames or in the preview.",
        "The Tank Tracker's Max Icons slider is now called Max Per Row, which is what it always did. A row holds that many times Rows. Your settings are unchanged.",
    },
    ["1.24"] = {
        "Fixed the addon failing to start for anyone running few enough other addons, with a \"Cannot find a library instance of AceConfigDialog-3.0\" error.",
        "/rl now reloads your interface, the same as /reload. It is only claimed if no other addon already provides it.",
        "Supports patch 12.1.5 as well as 12.1.0.",
        "Removed the Show Unfiltered Auras option - a game hotfix in August made the situation it existed for stop happening, so it no longer did anything.",
    },
    ["1.23"] = {
        "With the resource points moved separately, the power bar and the points each have their own border switch.",
        "Unit frame cast bars can have a border.",
        "Fixed the frame rate hitching whenever someone joined or left the group - the frames no longer rebuild themselves when nothing about them has changed.",
        "Indicators you have switched off are no longer built at all, which cuts a large chunk of memory on joining a raid.",
    },
    ["1.22"] = {
        "The resource bar's power bar and resource points can now be moved separately: tick Move Points Separately on the Unit Frames page, then drag each one, attach it to another frame, or attach them to each other.",
        "Resource points can be shapes (round, star, heart, potion, bottle, nail polish and more) or Blizzard's own class art, and can be coloured rainbow, still or animated.",
        "Resource points have their own width settings, including Match a Frame, and the resource bar options are split into General, Power and Resource tabs.",
        "Each resource point can have its own border that follows its shape.",
        "When SquizzFrames updates at the same time as Squizzumables or Avatar Continued, their update notes now appear one after another instead of on top of each other.",
    },
    ["1.21"] = {
        "The Tank Tracker options page has a live, actual-size preview of a tank frame, with mock debuff and defensive icons showing their duration and stack text, so you can see changes as you make them.",
        "Tank Tracker settings are split into General, Debuffs and Defensives tabs.",
        "The tank name can be anchored anywhere on the bar, and the duration and stack text on each icon row have their own font, outline, size, colour, anchor and offsets.",
    },
    ["1.20"] = {
        "The unit frame preview now shows duration and stack text on its mock aura icons, so you can place them without going to find something with a debuff on it.",
        "Unit frame aura duration text sits in the middle of its icon by default, rather than under it.",
        "The dispel gradient overlay spans the whole health bar by default rather than half of it. Both default changes carry across once; anything you had set yourself is left alone.",
    },
    ["1.19"] = {
        "Every target could show the same person's nickname for a whole dungeon. Nickname lookups were remembered against the unit token, and \"target\" means something different every time you click - so the first target with a nickname became the name on every target after it, until the run ended.",
        "Nicknames now apply to your own frame only. The checkbox was only ever on the player frame, but target, focus and boss frames were quietly using them too.",
    },
    ["1.18"] = {
        "Unit frames can have a border, with its own thickness, padding and colour.",
        "Unit frame text has a font and outline picker. The setting was always there, it just had no control.",
        "Tank Tracker settings apply immediately instead of needing a reload. Changing which debuffs are shown did nothing to a row already on screen, which is also why co-tank debuff rows could come up empty.",
        "Dispel overlay and dispel icon on the unit frames, with per-type colours.",
        "Hover, target and aggro highlights on the unit frames, with their own colour and thickness per frame, separate from the party and raid indicators.",
        "Health bars can colour by how hurt someone is - green at full, through amber, to red - as a smooth blend or hard bands. Party, raid and pet frames share one switch; unit frames have their own per frame.",
        "This window is new: a short note about what changed, once per update.",
    },
    ["1.17"] = {
        "Tank Tracker duration and stack text now have an anchor and offset sliders, and the size sliders work.",
    },
    ["1.16"] = {
        "The cast bar's spell name and cast timer each have their own font, size, outline, colour and offsets.",
    },
    ["1.15"] = {
        "Right-clicking a party or raid member no longer gives a pet menu with no Remove from Group, for anyone out of range, zoned away or offline.",
        "Shield and heal-absorb overlays were drawing underneath the health bar, so they were invisible.",
        "Cast bars and the resource bar now follow a Cooldown Manager row across spec, talent and loadout changes.",
        "Buff and debuff rows on target/focus/boss frames no longer pile up duplicates or keep the previous target's auras.",
    },
    ["1.14"] = {
        "Unit Frames: player, target, target of target, focus, focus target and boss frames, each with health, power, four text readouts, portraits, cast bars, auras, absorbs and icons.",
        "A Resource Bar for your power plus your class's secondary resource - Holy Power, Combo Points, Chi, Soul Shards, Arcane Charges, Essence or Runes.",
        "Your own pet can have its own standalone frame, kept in one place in every group state.",
        "One Hide Blizzard Frames switch now covers party, raid, player, target, focus, boss, pet and the cast bar.",
    },
}

local function CurrentVersion()
    return (C_AddOns and C_AddOns.GetAddOnMetadata
        and C_AddOns.GetAddOnMetadata(addonName, "Version")) or "?"
end

local frame

-- ONE UPDATE NOTE AT A TIME, across all of the Squizz addons.
--
-- SquizzFrames, Squizzumables and Avatar Continued each carry a copy of this
-- window, and the copies were identical: same size, same spot, same DIALOG
-- strata, same frame level. Frames that tie on strata and level have no defined
-- draw order, so when two of them updated at the same login their notes drew
-- through each other and flickered as the order flipped.
--
-- The queue lives in _G and is created by whichever addon loads first. Notes
-- that come due at login wait behind one already on screen and appear when it
-- closes; notes opened by hand (/sf notes) show straight away, on top.
--
-- KEEP THIS BLOCK IDENTICAL IN ALL THREE ADDONS. They share the table, so its
-- shape is an interface between them.
local NotesQueue = _G.SquizzNotesQueue or { pending = {} }
_G.SquizzNotesQueue = NotesQueue

local function PresentNotes(f, queued)
    local active = NotesQueue.active
    if queued and active and active ~= f and active:IsShown() then
        for _, waiting in ipairs(NotesQueue.pending) do
            if waiting == f then return end
        end
        table.insert(NotesQueue.pending, f)
        return
    end
    NotesQueue.active = f
    f:Show()
    f:Raise()
end

local function OnNotesHidden(f)
    if NotesQueue.active ~= f then return end
    NotesQueue.active = nil
    local nextFrame = table.remove(NotesQueue.pending, 1)
    if nextFrame then
        PresentNotes(nextFrame, false)
    end
end

-- Narrower than the frame by the scroll bar's gutter, so a long note is not
-- drawn underneath it.
local BODY_WIDTH = 404

local function BuildFrame()
    if frame then return frame end

    frame = CreateFrame("Frame", "SquizzFramesWelcome", UIParent, "BackdropTemplate")
    frame:SetSize(460, 320)
    frame:SetPoint("CENTER", UIParent, "CENTER", 0, 60)
    frame:SetFrameStrata("DIALOG")
    frame:SetMovable(true)
    frame:EnableMouse(true)
    frame:RegisterForDrag("LeftButton")
    frame:SetScript("OnDragStart", frame.StartMoving)
    frame:SetScript("OnDragStop", frame.StopMovingOrSizing)
    frame:Hide()
    -- Clicking a notes window brings it in front of any other one, and closing
    -- it lets the next queued note through (see NotesQueue).
    frame:SetToplevel(true)
    frame:HookScript("OnHide", OnNotesHidden)
    -- 2.0 motion (Motion.lua): pops in, fades out; instant with Reduce Motion.
    if SquizzFrames.Motion then SquizzFrames.Motion.WrapShowHide(frame, { appear = 0.15, fromScale = 0.9, fade = 0.2 }) end
    if W and W.StylizeFrame then
        W.StylizeFrame(frame, {0.09, 0.09, 0.09, 0.96}, {0, 0, 0, 1})
    end

    local title = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", frame, "TOPLEFT", 18, -16)
    frame.title = title

    -- THE NOTES SCROLL, and that is not optional.
    --
    -- Squizzumables shipped this as one FontString on a fixed-height frame,
    -- which silently relied on every release having few enough bullets to fit.
    -- The release with eight ran under the buttons and off the bottom, and the
    -- last three were unreachable. Nothing warns you: the text simply draws
    -- outside its parent.
    --
    -- Bounded between the title and the buttons rather than sized to the text,
    -- so however long a future release's notes are, the frame stays put and the
    -- buttons stay reachable.
    local scroll = CreateFrame("ScrollFrame", nil, frame, "UIPanelScrollFrameTemplate")
    scroll:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -12)
    scroll:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -26, 52)
    frame.scroll = scroll

    local content = CreateFrame("Frame", nil, scroll)
    content:SetSize(BODY_WIDTH, 1)
    scroll:SetScrollChild(content)
    frame.content = content

    local body = content:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    body:SetPoint("TOPLEFT", content, "TOPLEFT", 0, 0)
    body:SetWidth(BODY_WIDTH)
    body:SetJustifyH("LEFT")
    body:SetJustifyV("TOP")
    body:SetSpacing(4)
    body:SetTextColor(0.78, 0.78, 0.78, 1)
    frame.body = body

    if W and W.CreateStyledButton then
        local settingsBtn = W.CreateStyledButton(frame, "Open Settings", "accent-hover",
            {130, 26}, function()
                frame:Hide()
                if SquizzFrames.ToggleOptions then SquizzFrames:ToggleOptions() end
            end)
        settingsBtn:SetPoint("BOTTOMLEFT", frame, "BOTTOMLEFT", 18, 16)

        -- 2.0: first-run setup again, for anyone updating (Setup.lua).
        local setupBtn = W.CreateStyledButton(frame, "Run Setup", "accent-hover",
            {110, 26}, function()
                frame:Hide()
                if SquizzFrames.ShowSetup then SquizzFrames.ShowSetup() end
            end)
        setupBtn:SetPoint("LEFT", settingsBtn, "RIGHT", 8, 0)

        local closeBtn = W.CreateStyledButton(frame, "Close", "accent-hover",
            {90, 26}, function() frame:Hide() end)
        closeBtn:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -18, 16)
    end

    return frame
end

-- queued: true for the automatic login note, which waits its turn behind
-- another addon's note; false/nil when opened by hand.
local function Show(titleText, bodyText, queued)
    local f = BuildFrame()
    f.title:SetText(titleText)
    f.body:SetText(bodyText)

    -- Size the scroll child to the text, AFTER SetText so the height is the
    -- wrapped height rather than the pre-layout one. Without this the child
    -- keeps its placeholder height of 1, the scroll frame decides there is
    -- nothing to scroll, and you get the overflow bug this replaced.
    f.content:SetHeight(math.max(1, f.body:GetStringHeight() + 4))

    -- Back to the top: the frame is reused, so re-opening through /sf notes
    -- would otherwise restore wherever the last read was left.
    f.scroll:SetVerticalScroll(0)

    PresentNotes(f, queued)
end

-- The greeting for someone who has never run the addon.
--
-- No setup questions: the shipped defaults are the sensible starting point and
-- everything is off by default anyway, so this explains what is there and
-- points at the options rather than interrogating a new player.
local function ShowFirstRun(queued)
    Show("Welcome to SquizzFrames",
        "SquizzFrames replaces your party and raid frames, and can replace your player, "
     .. "target, focus, boss and pet frames too.\n\n"
     .. "Your party and raid frames are already running. Everything else is OFF until you "
     .. "turn it on, so nothing has moved that you did not ask to move.\n\n"
     .. "Type /sf to open the options. Worth a look first:\n\n"
     .. "- Layout, for size, spacing and where the frames sit\n"
     .. "- Indicators, for HoTs, cooldowns, debuffs and dispels on each frame\n"
     .. "- Click Casting, to cast straight from the frames\n"
     .. "- Unit Frames, if you want the player/target/focus frames as well\n\n"
     .. "Use Edit Mode, in the title bar of the options, to drag anything into place.", queued)
end

-- The note after updating.
local function ShowUpdated(version, queued)
    local notes = RELEASE_NOTES[version]
    local body = "SquizzFrames has been updated to " .. version .. ".\n\n"
    if notes then
        for _, line in ipairs(notes) do
            body = body .. "- " .. line .. "\n"
        end
        body = body .. "\nThe full changelog is in CHANGELOG.txt in the addon folder."
    else
        body = body .. "See CHANGELOG.txt in the addon folder for what changed."
    end
    Show("SquizzFrames updated", body, queued)
end

-- Decide which, if either, to show.
--
-- Reads its key STRAIGHT OFF SquizzFramesDB, never through the profile. That
-- matters more here than it did in Squizzumables: this addon has full profile
-- support, so a profile switch or a /sf reset would otherwise be able to
-- re-greet somebody who has been using it for months.
local function CheckVersion()
    if not SquizzFramesDB then return end
    local version = CurrentVersion()
    local seen = SquizzFramesDB.lastSeenVersion

    if seen == nil then
        -- No record at all: either a genuinely new install, or an upgrade from
        -- a version that predates this file. SquizzFrames.hadSavedVariables,
        -- taken at the top of Core.lua's OnInitialize, is the only thing that
        -- can still tell them apart.
        --
        -- It cannot be taken any earlier or later. At file load the
        -- SavedVariables have not been loaded yet, so it is always nil (this
        -- file used to check there, and greeted upgraders as new players).
        -- After ProfileStore:Init it always exists, because Init creates it
        -- along with sv.profiles, sv.charProfileKeys and sv.autoSwitch.
        -- Squizzumables avoids needing this by testing its own settings table,
        -- which is only written once the user saves something; this addon has
        -- no equivalent key that stays absent.
        if SquizzFrames.hadSavedVariables then
            ShowUpdated(version, true)
        elseif SquizzFrames.ShowSetup then
            -- 2.0: a new install gets setup (Setup.lua) in place of the
            -- greeting; it says the same things and lets them be acted on.
            SquizzFrames.ShowSetup(true)
        else
            ShowFirstRun(true)
        end
    elseif seen ~= version then
        ShowUpdated(version, true)
    end

    SquizzFramesDB.lastSeenVersion = version
end

-- After PLAYER_LOGIN so the SavedVariables exist, and on a delay so it does not
-- land in the middle of the loading screen.
local loader = CreateFrame("Frame")
loader:RegisterEvent("PLAYER_LOGIN")
loader:SetScript("OnEvent", function()
    C_Timer.After(4, CheckVersion)
end)

-- /sf notes re-opens the current release notes on demand.
Welcome.ShowReleaseNotes = function() ShowUpdated(CurrentVersion()) end
Welcome.ShowFirstRun = ShowFirstRun
-- The login notes queue, for Setup.lua's window: shown in turn with the other
-- Squizz addons' notes, never drawn over one.
Welcome.PresentNotes = PresentNotes
Welcome.NotesHidden = OnNotesHidden
