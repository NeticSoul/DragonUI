-- Copyright (c) 2026 NeticSoul. Licensed under the MIT License; see LICENSE.

local addon = select(2, ...)
local L = addon.L
local class = addon._class

-- ============================================================================
-- MAINBARS MODULE FOR DRAGONUI
-- ============================================================================

-- Module state tracking (file scope for cross-function access)
local MainbarsModule = {
    initialized = false,
    applied = false,
    originalStates = {},
    registeredEvents = {},
    hooks = {},
    stateDrivers = {},
    frames = {},
    eventFrames = {},
    originalScales = {},
    originalPositions = {},
    originalTextures = {},
    originalVisibility = {},
    actionBarFrames = nil,
    pageDriverInstalled = false,
    pageDriverFrame = nil
}
addon.MainbarsModule = MainbarsModule  -- Expose globally for external access

-- Register with ModuleRegistry (if available)
if addon.RegisterModule then
    addon:RegisterModule("mainbars", MainbarsModule,
        addon.L["Main Bars"],
        addon.L["Main action bars, status bars, scaling and positioning"])
end

-- ============================================================================
-- CONFIGURATION FUNCTIONS (ALWAYS AVAILABLE)
-- ============================================================================

-- Bar sizing constants (used by CalculateFrameSize, ArrangeActionBarButtons, and grid layout)
local ACTION_BUTTON_SIZE = 36  -- Default WoW 3.3.5a action button size
local ACTION_BUTTON_SPACING = 7  -- Spacing between buttons (matches SetupActionButtons)
-- Horizontal padding: 2px each side, the same inset as ActionButton1's (2, 2) anchor on the main bar.
local DEFAULT_PADDING = 4
-- 2 below + 4 above the buttons; SlotRingEdges is measured against this split.
local DEFAULT_HEIGHT_PADDING = 6
-- One-shot copy of the legacy global spacing into per-bar keys so old profiles keep their look.
local function EnsureSpacingMigration(db)
    if not db or db.spacing_migrated then return end
    db.spacing_migrated = true
    local global = db.button_spacing
    if global and global ~= ACTION_BUTTON_SPACING then
        for _, key in ipairs({ "player", "bottom_left", "bottom_right", "right", "left" }) do
            if db[key] then db[key].button_spacing = global end
        end
    end
end

local function GetBarSpacing(db, barKey)
    if not db then return ACTION_BUTTON_SPACING end
    EnsureSpacingMigration(db)
    local cfg = db[barKey]
    return (cfg and cfg.button_spacing) or db.button_spacing or ACTION_BUTTON_SPACING
end

-- ============================================================================
-- GRID LAYOUT SYSTEM
-- ============================================================================

-- Calculate frame size needed for a given row/column layout
local function CalculateFrameSize(rows, columns, widthPadding, heightPadding, spacing)
    widthPadding = widthPadding or DEFAULT_PADDING
    heightPadding = heightPadding or DEFAULT_HEIGHT_PADDING
    spacing = spacing or ACTION_BUTTON_SPACING
    local width = (ACTION_BUTTON_SIZE * columns) + (spacing * (columns - 1)) + widthPadding
    local height = (ACTION_BUTTON_SIZE * rows) + (spacing * (rows - 1)) + heightPadding
    return width, height
end

local VALID_BUTTON_ORDERS = {
    top_left = true,
    bottom_left = true,
    top_right = true,
    bottom_right = true,
}

local function NormalizeOrderForSingleRow(order, defaultOrder)
    if order == "top_left" or order == "bottom_left" then
        if defaultOrder == "top_left" or defaultOrder == "bottom_left" then
            return defaultOrder
        end
    elseif order == "top_right" or order == "bottom_right" then
        if defaultOrder == "bottom_left" or defaultOrder == "bottom_right" then
            return "bottom_right"
        end
        return "top_right"
    end
    return order
end

local function ResolveBarButtonOrder(barCfg, defaultOrder, rows)
    defaultOrder = defaultOrder or "bottom_left"
    if type(barCfg) ~= "table" then
        return defaultOrder
    end

    local order = defaultOrder
    if barCfg.change_button_order then
        local picked = barCfg.button_order
        if VALID_BUTTON_ORDERS[picked] then
            order = picked
        else
            order = "top_left"
        end
    elseif barCfg.invert_button_order then
        if defaultOrder == "top_left" then
            order = "bottom_left"
        else
            order = "top_left"
        end
    end

    -- Single row: only horizontal direction matters; vertical anchor swap shifts the bar for no gain.
    if rows and rows <= 1 then
        order = NormalizeOrderForSingleRow(order, defaultOrder)
    end
    return order
end

local function SetBarGridButtonPoint(button, anchorFrame, row, col, order, hPad, edgePad, step)
    local sidePad = math.floor((hPad or 0) / 2)
    edgePad = edgePad or 0
    local x = sidePad + (col * step)
    local y = edgePad + (row * step)

    button:ClearAllPoints()
    if order == "top_left" then
        button:SetPoint("TOPLEFT", anchorFrame, "TOPLEFT", x, -y)
    elseif order == "bottom_left" then
        button:SetPoint("BOTTOMLEFT", anchorFrame, "BOTTOMLEFT", x, y)
    elseif order == "top_right" then
        button:SetPoint("TOPRIGHT", anchorFrame, "TOPRIGHT", -x, -y)
    else
        button:SetPoint("BOTTOMRIGHT", anchorFrame, "BOTTOMRIGHT", -x, y)
    end
end

local function GetSlotAtVisualColumn(row, colFromLeft, columns, slotsInRow, buttonsShown, buttonOrder)
    local gridCol = colFromLeft
    if buttonOrder == "top_right" or buttonOrder == "bottom_right" then
        gridCol = slotsInRow - 1 - colFromLeft
    end
    local slot = row * columns + gridCol + 1
    if slot < 1 or slot > buttonsShown then
        return nil
    end
    return slot
end

local function AnchorMainBarDividerOnButton(div, button)
    if not button or not div then
        return
    end
    if div.top then
        div.top:ClearAllPoints()
        div.top:SetPoint("TOPLEFT", button, "BOTTOMRIGHT", -3, 39)
    end
    if div.bottom then
        div.bottom:ClearAllPoints()
        div.bottom:SetPoint("TOPLEFT", button, "BOTTOMRIGHT", -3, 9)
    end
    if div.mid and div.top and div.bottom then
        div.mid:ClearAllPoints()
        div.mid:SetPoint("CENTER", div.top, 0, -15)
        div.mid:SetPoint("CENTER", div.bottom, 0, 15)
    end
end

local function IsMainBarBackgroundHidden()
    local buttons = addon.db and addon.db.profile and addon.db.profile.buttons
    return buttons and buttons.hide_main_bar_background
end

-- Dividers sit on visual column boundaries (left-to-right), not slot index order.
local function UpdateMainBarColumnDividers(columns, rows, buttonsShown, buttonOrder)
    if not addon.MainBarDividers then
        return
    end

    if IsMainBarBackgroundHidden() or columns <= 1 then
        for i = 1, 11 do
            local div = addon.MainBarDividers[i]
            if div then
                if div.top then div.top:Hide() end
                if div.mid then div.mid:Hide() end
                if div.bottom then div.bottom:Hide() end
            end
        end
        return
    end

    local dividerIndex = 0
    for i = 1, 11 do
        local div = addon.MainBarDividers[i]
        if div then
            if div.top then div.top:Hide() end
            if div.mid then div.mid:Hide() end
            if div.bottom then div.bottom:Hide() end
        end
    end

    for row = 0, rows - 1 do
        local slotsInRow = math.min(columns, buttonsShown - row * columns)
        if slotsInRow > 1 then
            for colFromLeft = 0, slotsInRow - 2 do
                dividerIndex = dividerIndex + 1
                if dividerIndex > 11 then
                    break
                end
                local div = addon.MainBarDividers[dividerIndex]
                local leftSlot = GetSlotAtVisualColumn(row, colFromLeft, columns, slotsInRow, buttonsShown, buttonOrder)
                local button = leftSlot and _G["ActionButton" .. leftSlot]
                if div and button then
                    AnchorMainBarDividerOnButton(div, button)
                    if div.top then div.top:Show() end
                    if div.mid then div.mid:Show() end
                    if div.bottom then div.bottom:Show() end
                end
            end
        end
        if dividerIndex > 11 then
            break
        end
    end
end

-- Main slots always show, except empty ones left to the grid by Hide Main Bar Art (buttons.lua).
local function IsMainSlotShown(button)
    if not (addon.MainSlotsFollowGrid and addon.MainSlotsFollowGrid()) then return true end
    if (button:GetAttribute("showgrid") or 0) > 0 then return true end
    return button.action ~= nil and HasAction(button.action) ~= nil
end

-- Arrange action bar buttons in a grid layout
-- buttonPrefix: e.g. "ActionButton", "MultiBarBottomLeftButton"
-- parentFrame: frame to resize (optional)
-- anchorFrame: frame to anchor button positions relative to
-- rows/columns: grid dimensions
-- buttonsShown: number of buttons to display (1-12)
-- widthPadding: total horizontal padding, split equally left/right (default 4 = 2px each side)
-- heightPadding: total vertical padding, split equally top/bottom
function addon.ArrangeActionBarButtons(buttonPrefix, parentFrame, anchorFrame, rows, columns, buttonsShown, widthPadding, heightPadding, spacing, buttonOrder)
    if InCombatLockdown() then return end

    buttonsShown = math.max(1, math.min(12, buttonsShown or 12))
    rows = math.max(1, rows or 1)
    columns = math.max(1, columns or 12)
    widthPadding = widthPadding or DEFAULT_PADDING
    heightPadding = heightPadding or DEFAULT_HEIGHT_PADDING
    spacing = spacing or ACTION_BUTTON_SPACING
    if not VALID_BUTTON_ORDERS[buttonOrder] then
        buttonOrder = "bottom_left"
    end

    -- Bottom inset for bottom_* growth orders. Must be covered by heightPadding
    -- (main bar: heightPadding=6 → edgePad=2). Multibars pass heightPadding=0 —
    -- if edgePad stayed 2, buttons sat at y=2 inside a height-G frame and stuck
    -- out the top by 2px (editor overlay looked shifted down).
    local edgePad = (heightPadding >= 2) and 2 or 0
    local step = ACTION_BUTTON_SIZE + spacing

    -- Is this the MAIN bar?  Main bar buttons show even when empty (Dragonflight look), see IsMainSlotShown.
    -- Multibar buttons must NOT be forced visible — Blizzard’s
    -- ActionButton_Update decides their visibility based on showgrid / CVar.
    local isMainBar = (buttonPrefix == "ActionButton")

    for index = 1, NUM_ACTIONBAR_BUTTONS do
        local button = _G[buttonPrefix .. index]
        if button then
            if index <= buttonsShown then
                local gridIndex = index - 1
                local row = math.floor(gridIndex / columns)
                local col = gridIndex % columns

                SetBarGridButtonPoint(button, anchorFrame, row, col, buttonOrder, widthPadding, edgePad, step)
                if isMainBar and IsMainSlotShown(button) then
                    button:Show()
                end
                -- Multibar buttons: do NOT call Show() — let ActionButton_Update handle visibility
            else
                -- Parked off-screen as well as hidden: ActionButton_Update re-Shows buttons that have an action.
                button:ClearAllPoints()
                button:SetPoint("CENTER", UIParent, "BOTTOM", 0, -666)
                button:Hide()
            end
        end
    end

    -- Resize parent frame to fit the VISIBLE layout (not max columns)
    if parentFrame and parentFrame.SetSize then
        local effectiveCols = math.min(columns, buttonsShown)
        local width, height = CalculateFrameSize(rows, effectiveCols, widthPadding, heightPadding, spacing)
        parentFrame:SetSize(width, height)
    end
end

local function IsModuleEnabled()
    return addon:IsModuleEnabled("mainbars")
end

-- Clause order is priority: vehicle/possess (11) beats manual paging, which beats forms.
local PAGE_CLAUSES_SHARED = "[overridebar] 14; [shapeshift] 13; [vehicleui] 12; [possessbar] 12; [bonusbar:5] 11; [bar:2] 2; [bar:3] 3; [bar:4] 4; [bar:5] 5; [bar:6] 6;"

local FORM_PAGE_CLAUSES = {
    DRUID = "[bonusbar:1,nostealth] 7; [bonusbar:1,stealth] 7; [bonusbar:2] 8; [bonusbar:3] 9; [bonusbar:4] 10;",
    MONK = "[bonusbar:1] 7; [bonusbar:2] 8; [bonusbar:3] 9;",
    WARRIOR = "[bonusbar:1] 7; [bonusbar:2] 8; [bonusbar:3] 9;",
    PRIEST = "[bonusbar:1] 7;",
    ROGUE = "[bonusbar:1] 7; [bonusbar:2] 8;",
}

-- The same pages keyed by form spell for "Page by Form": classless heroes' forms leave GetBonusBarOffset at 0.
local FORM_SPELL_PAGES = {
    [2457] = 7, [71] = 8, [2458] = 9, -- Battle, Defensive, Berserker Stance
    [768] = 7, [33891] = 8, [5487] = 9, [9634] = 9, [24858] = 10, -- Cat, Tree of Life, Bear, Dire Bear, Moonkin
    [1784] = 7, [51713] = 8, -- Stealth, Shadow Dance
    [15473] = 7, -- Shadowform
}

-- Paladin auras and death knight presences: not shapeshifts, so on a classless hero they stay up beside a stance.
local AURA_FORM_SPELLS = { 465, 7294, 19746, 19876, 19888, 19891, 32223, 48266, 48263, 48265 }

local function IsPageByForm()
    local db = addon.db and addon.db.profile and addon.db.profile.mainbars
    return db and db.page_by_form == true
end

-- Matched by name, as a stance slot's index shifts with the forms known and auras share the bar.
local function ReadFormSlots()
    local pageByName, auraByName = {}, {}
    for spellID, page in pairs(FORM_SPELL_PAGES) do
        local name = GetSpellInfo(spellID)
        if name then pageByName[name] = page end
    end
    for _, spellID in ipairs(AURA_FORM_SPELLS) do
        local name = GetSpellInfo(spellID)
        if name then auraByName[name] = true end
    end
    local pages, auras = {}, {}
    for index = 1, GetNumShapeshiftForms() do
        local _, name = GetShapeshiftFormInfo(index)
        pages[index] = name and pageByName[name] or false
        auras[index] = name and auraByName[name] or false
    end
    return pages, auras
end

-- The one page every paging form below this slot shares, or nil when they differ or there are none.
local function PageBelow(pages, slot)
    local shared
    for below = 1, slot - 1 do
        local page = pages[below]
        if page then
            if shared and shared ~= page then return nil end
            shared = page
        end
    end
    return shared
end

local function GetFormPageClauses()
    local pages, auras = ReadFormSlots()
    local parts = {}
    for index, page in ipairs(pages) do
        -- [stance:N] reports the highest active slot, so an aura above the stance answers in its place.
        if not page and auras[index] then page = PageBelow(pages, index) end
        if page then parts[#parts + 1] = "[stance:" .. index .. "] " .. page .. ";" end
    end
    return table.concat(parts, " ")
end

local function GetMainBarPageCondition()
    local parts = { PAGE_CLAUSES_SHARED }
    if IsPageByForm() then
        parts[#parts + 1] = GetFormPageClauses()
    else
        parts[#parts + 1] = FORM_PAGE_CLAUSES[class]
    end
    parts[#parts + 1] = "1"
    return table.concat(parts, " ")
end

local function RegisterMainBarPageDriver(mainBar)
    MainbarsModule.pageCondition = GetMainBarPageCondition()
    RegisterStateDriver(mainBar, "page", MainbarsModule.pageCondition)
end

-- Main bar pages are driven through ActionButton actionpage attributes.
-- Keep BonusAction buttons click-through so they never steal mouse clicks
-- when form/stance bars toggle visibility.
local function EnsureBonusButtonsClickThrough()
    if InCombatLockdown() then
        if addon.CombatQueue then
            addon.CombatQueue:Add("mainbars_bonus_buttons_clickthrough", EnsureBonusButtonsClickThrough)
        end
        return
    end

    if BonusActionBarFrame and BonusActionBarFrame.EnableMouse then
        BonusActionBarFrame:EnableMouse(false)
    end

    for i = 1, NUM_ACTIONBAR_BUTTONS do
        local button = _G["BonusActionButton" .. i]
        if button and button.EnableMouse then
            button:EnableMouse(false)
        end
    end
end
-- ============================================================================
-- PET BAR FUNCTION (ALWAYS AVAILABLE)
-- ============================================================================

-- Update pet bar visibility and positioning
function addon.UpdatePetBarVisibility()
    if InCombatLockdown() then
        return
    end

    local petBar = PetActionBarFrame
    if not petBar then
        return
    end

    local petbarModuleEnabled = addon.IsModuleEnabled and addon:IsModuleEnabled("petbar")
    if petbarModuleEnabled then
        -- Petbar module reparents pet buttons to its own secure frame.
        -- Keep Blizzard's PetActionBarFrame non-interactive to avoid
        -- stale invisible hitboxes in its old location.
        petBar:EnableMouse(false)
        petBar:SetAlpha(0)
        petBar:Hide()
        return
    end

    -- Check if player has a pet or is in a vehicle
    local hasPet = UnitExists("pet") and UnitIsVisible("pet")
    local inVehicle = UnitInVehicle("player")
    local hasVehicleActionBar = HasVehicleActionBar and HasVehicleActionBar()

    -- Show pet bar if player has a pet or relevant vehicle controls
    if hasPet or (inVehicle and hasVehicleActionBar) then
        if not petBar:IsShown() then
            petBar:Show()
        end

        -- Ensure proper positioning and scaling
        local db = addon.db and addon.db.profile and addon.db.profile.mainbars
        if db and db.scale_petbar then
            petBar:SetScale(db.scale_petbar)
        end

        -- Update pet action buttons
        for i = 1, NUM_PET_ACTION_SLOTS do
            local button = _G["PetActionButton" .. i]
            if button then
                button:Show()
            end
        end
    else
        -- Hide pet bar when no pet and not in vehicle
        if petBar:IsShown() then
            petBar:Hide()
        end
    end
end

-- ============================================================================
-- MAIN BAR INTERNALS
-- ============================================================================
-- Frames and per-login state are created by InitializeMainbars(); these are
-- declared here so the functions below close over them at file scope.

local config, event, functions = addon.config, addon.package, addon.functions
local select, pairs, ipairs, format = select, pairs, ipairs, string.format
local _G, UIParent, hooksecurefunc, UnitFactionGroup = _G, UIParent, hooksecurefunc, UnitFactionGroup
local MainMenuBarMixin = {}

local function ShareActionButtonRefs(header, count)
    for slot = 1, count do
        local refName = "ActionButton" .. slot
        local slotButton = _G[refName]
        if slotButton then
            header:SetFrameRef(refName, slotButton)
        end
    end
end

local IsWidgetAtDefaultPosition
-- Keep in sync with database.lua's widgets defaults; a saved position equal to these was never moved.
local defaultBottomPositions = {
    mainbar         = { posX = 0,    posY = 22  },
    bottombarleft   = { posX = 0,    posY = 67  },
    bottombarright  = { posX = 0,    posY = 106 },
    petbar          = { posX = 1,    posY = 146 },
    vehicleExit     = { posX = -251, posY = 145 },
    xpbar           = { posX = 1,    posY = 7   },
    repbar          = { posX = 1,    posY = 23  },
}
-- Art hidden: only bare buttons show; left/right sit closer so gaps main/left/right match (12x1 at 0.9).
local hiddenBackgroundBottomY = { bottombarleft = 64.35, bottombarright = 104 }
-- Makes main frame top -> left slots equal left slots -> right slots (1.65) at the default 0.9 scales.
local FRAMED_STACK_DROP = 1.32
local framedStackWidgets = { bottombarleft = true, bottombarright = true, petbar = true }

-- With neither XP nor rep the bars drop only this far: a full slot sank the gryphons off screen.
local EMPTY_BARS_DROP = 6

local function NearBaseY(savedY, baseY, slot)
    local d = savedY - baseY
    return math.abs(d) <= 1 or math.abs(d - slot) <= 1 or math.abs(d + slot) <= 1
        or math.abs(d + EMPTY_BARS_DROP) <= 1
end

local function GetFramedStackDrop()
    return IsMainBarBackgroundHidden() and 0 or FRAMED_STACK_DROP
end

-- Where a bar left at its default is drawn, given the main bar art; nil when the stored Y applies.
local function ArtDefaultY(widgetName)
    local known = defaultBottomPositions[widgetName]
    if not (known and framedStackWidgets[widgetName]) then return nil end
    if IsMainBarBackgroundHidden() then
        return hiddenBackgroundBottomY[widgetName] or known.posY
    end
    return known.posY - FRAMED_STACK_DROP
end

-- The editor saves the Y a bar stands at, so a bar never moved can hold either art's default.
local function IsNearArtDefaultY(widgetName, savedY, slot)
    local known = defaultBottomPositions[widgetName]
    if not (known and framedStackWidgets[widgetName]) then return false end
    local hiddenY = hiddenBackgroundBottomY[widgetName]
    return NearBaseY(savedY, known.posY - FRAMED_STACK_DROP, slot)
        or (hiddenY ~= nil and NearBaseY(savedY, hiddenY, slot))
end

-- Y for a bar still at its default spot; a moved bar keeps whatever it has.
local function ResolveDefaultBarY(widgetName, posY)
    local artY = ArtDefaultY(widgetName)
    if artY and IsWidgetAtDefaultPosition(widgetName) then
        return artY
    end
    return posY
end
local dfXpBar = nil   -- custom XP bar frame
local dfRepBar = nil  -- custom Rep bar frame
local mainBarFrame, mainBarArt, UpdateGryphonStyle, xpRepEventFrame, mainbarsEventFrame

-- Container frames, filled in by InitializeMainbars. Declared here because the functions below run from
-- the module registry, which can refresh before initialization on a profile load.
addon.ActionBarFrames = addon.ActionBarFrames or {
    mainbar = nil,
    rightbar = nil,
    leftbar = nil,
    bottombarleft = nil,
    bottombarright = nil,
    xpbar = nil,
    repbar = nil
}

local function SetupMainBarPageDriver(mainBar)
    mainBar = mainBar or addon.MainBar or _G.DragonUI_MainActionBar
    if not mainBar then return end

    if InCombatLockdown() then
        if addon.CombatQueue then
            addon.CombatQueue:Add("mainbars_page_driver", SetupMainBarPageDriver, mainBar)
        end
        return
    end

    -- Init-once behavior: keep the page driver
    -- stable and avoid repeated RegisterStateDriver churn.
    if MainbarsModule.pageDriverInstalled and MainbarsModule.pageDriverFrame == mainBar then
        return
    end

    -- If the driver was previously attached to a different frame, detach it
    -- before reattaching. This path is rare but keeps ownership explicit.
    if MainbarsModule.pageDriverInstalled and MainbarsModule.pageDriverFrame and MainbarsModule.pageDriverFrame ~= mainBar then
        pcall(UnregisterStateDriver, MainbarsModule.pageDriverFrame, 'page')
        MainbarsModule.pageDriverInstalled = false
        MainbarsModule.pageDriverFrame = nil
        MainbarsModule.stateDrivers.page = nil
    end

    ShareActionButtonRefs(mainBar, 12)

    -- Globals set by Execute persist in this header's restricted environment for _onstate-page.
    mainBar:Execute([[
        mainPageButtons = newtable()
        for slot = 1, 12 do
            local handle = self:GetFrameRef("ActionButton" .. slot)
            if handle then
                mainPageButtons[#mainPageButtons + 1] = handle
            end
        end
    ]])
    mainBar:SetAttribute("_onstate-page", [[
        local page = tonumber(newstate)
        for _, handle in ipairs(mainPageButtons) do
            handle:SetAttribute("actionpage", page)
        end
    ]])
    RegisterMainBarPageDriver(mainBar)
    MainbarsModule.stateDrivers.page = { frame = mainBar, state = 'page' }
    MainbarsModule.pageDriverInstalled = true
    MainbarsModule.pageDriverFrame = mainBar
end

-- GetBonusBarOffset() is still 0 at ADDON_LOADED; re-registering re-parses the condition on the spot.
-- Re-registering forces SecureStateDriverManager to re-evaluate now; it otherwise only polls every 0.2s,
-- which is why a reload inside a vehicle drew one frame of page 1 before settling on page 11.
local function RefreshMainBarPageState()
    if InCombatLockdown() then return end

    if not MainbarsModule.pageDriverInstalled then
        SetupMainBarPageDriver()
    end

    local mainBar = MainbarsModule.pageDriverFrame
    if not mainBar then return end

    RegisterMainBarPageDriver(mainBar)
end

-- Re-registers only when the condition text changed: the form list, the profile or "Page by Form".
local function SyncMainBarPageCondition()
    local mainBar = MainbarsModule.pageDriverFrame
    if not mainBar or GetMainBarPageCondition() == MainbarsModule.pageCondition then return end
    if InCombatLockdown() then
        addon.CombatQueue:Add("mainbars_page_condition", SyncMainBarPageCondition)
        return
    end
    RegisterMainBarPageDriver(mainBar)
end
addon.RefreshMainBarPaging = SyncMainBarPageCondition

-- Out of combat every slot is readable, so page by the form actually up once the driver has had its pass.
local function CorrectFormPage()
    local mainBar = MainbarsModule.pageDriverFrame
    if not mainBar or not IsPageByForm() or InCombatLockdown() then return end
    local state = tonumber(mainBar:GetAttribute("state-page"))
    -- Bar, possess and vehicle pages are exact; only the form clauses and the default can be fooled by an aura.
    if state ~= 1 and not (state and state >= 7 and state <= 10) then return end
    local page = 1
    for index, formPage in ipairs((ReadFormSlots())) do
        if formPage and select(3, GetShapeshiftFormInfo(index)) then page = formPage end
    end
    if ActionButton1:GetAttribute("actionpage") == page then return end
    mainBar:SetAttribute("form-page", page)
    mainBar:Execute([[
        local page = self:GetAttribute("form-page")
        for _, handle in ipairs(mainPageButtons) do
            handle:SetAttribute("actionpage", page)
        end
    ]])
end

-- The state driver re-reads conditions on the frame after UPDATE_SHAPESHIFT_FORM, so wait past it.
local function QueueFormPageCheck()
    if IsPageByForm() then addon:After(0.1, CorrectFormPage) end
end

local DIVIDER_PIECES = { top = "dividerTop", mid = "dividerMid", bottom = "dividerBottom" }

local CHAINED_ROWS = {
    { prefix = "ActionButton", spacingKey = "player", adopt = true },
    { prefix = "MultiBarBottomLeftButton", spacingKey = "bottom_left" },
    { prefix = "MultiBarBottomRightButton", spacingKey = "bottom_right" },
    { prefix = "BonusActionButton", spacingKey = "player" },
}

-- Only the first child (MainMenuExpBar) moves; MainMenuBar's other children must stay with it.
local function AdoptBlizzardBarChildren(newParent)
    local leadChild = MainMenuBar:GetChildren()
    if leadChild then
        leadChild:SetParent(newParent)
    end
    local artChildren = { MainMenuBarArtFrame:GetChildren() }
    for index = 1, #artChildren do
        artChildren[index]:SetParent(newParent)
    end
end

local function RecordMainBarDivider(slot)
    local record = {}
    for key, field in pairs(DIVIDER_PIECES) do
        local piece = mainBarFrame[field]
        if piece then
            piece._isDragonUIDivider = true
        end
        record[key] = piece
    end
    addon.MainBarDividers[slot] = record
end

-- buttons.lua pins our slot ring this far outside each button.
local RING_OUTSET, RING_OUTSET_TOP = 2.2, 2.3
local MAIN_BAR_EDGE_PAD, MAIN_BAR_TOP_PAD = 2, DEFAULT_HEIGHT_PADDING - 2
-- Rails tuck 0.2 under the ring's black rim; its bottom rim is near-clear, so a 0.75 shadowed gap stands in.
local BORDER_OUTSET = { left = 2.8, top = 2.8, right = 2.8, bottom = 3.75 }

-- Bottom/right redrawn as mirrors of the top/left art: the stock ones shade outward, so no offset matched.
local MIRRORED_BORDER_PIECES = {
    { "TopRightCorner", "ui-hud-actionbar-frame-nineslice-cornertopleft", 1, 0, 0, 1 },
    { "BottomLeftCorner", "ui-hud-actionbar-frame-nineslice-cornertopleft", 0, 1, 1, 0 },
    { "BottomRightCorner", "ui-hud-actionbar-frame-nineslice-cornertopleft", 1, 0, 1, 0 },
    { "RightEdge", "!ui-hud-actionbar-frame-nineslice-edgeleft", 1, 0, 0, 1 },
    { "BottomEdge", "_ui-hud-actionbar-frame-nineslice-edgetop", 0, 1, 1, 0 },
}

-- After the atlas: SetAtlasTexture replaces texcoords, which is why the nine-slice's own mirror flag is lost.
local function MirrorBorderPieces(border)
    for _, spec in ipairs(MIRRORED_BORDER_PIECES) do
        local piece = border[spec[1]]
        if piece then
            piece:SetAtlasTexture(spec[2], true)
            piece:SetSubTexCoord(spec[3], spec[4], spec[5], spec[6])
        end
    end
end

-- Our slot rings' outer edges as offsets from mainBarFrame's matching edges (+x right, +y up).
local function SlotRingEdges()
    -- buttons.lua grows the slots to 37 from their BOTTOMLEFT anchor, so only the top and right edges move.
    local growX = ActionButton1:GetWidth() - ACTION_BUTTON_SIZE
    local growY = ActionButton1:GetHeight() - ACTION_BUTTON_SIZE
    return MAIN_BAR_EDGE_PAD - RING_OUTSET,
        growY - MAIN_BAR_TOP_PAD + RING_OUTSET_TOP,
        growX - MAIN_BAR_EDGE_PAD + RING_OUTSET,
        MAIN_BAR_EDGE_PAD - RING_OUTSET
end

-- Retail draws the bar frame under the slots; above them its inward rail shadow lands on the icons.
local function SeatBorderArt()
    local border = mainBarFrame and mainBarFrame.BorderArt
    if not border then return end
    -- utils.xml leaves BorderArt unanchored, so a skipped seat would hide the frame until the next refresh.
    if InCombatLockdown() then
        if addon.CombatQueue then
            addon.CombatQueue:Add("mainbars_seat_border_art", SeatBorderArt)
        end
        return
    end
    MirrorBorderPieces(border)
    local left, top, right, bottom = SlotRingEdges()
    border:ClearAllPoints()
    border:SetPoint("TOPLEFT", mainBarFrame, "TOPLEFT", left - BORDER_OUTSET.left, top + BORDER_OUTSET.top)
    border:SetPoint("BOTTOMRIGHT", mainBarFrame, "BOTTOMRIGHT",
        right + BORDER_OUTSET.right, bottom - BORDER_OUTSET.bottom)

    local lowest
    for slot = 1, NUM_ACTIONBAR_BUTTONS do
        local button = _G["ActionButton" .. slot]
        local level = button and button:GetFrameLevel()
        if level and (not lowest or level < lowest) then
            lowest = level
        end
    end
    if lowest then
        border:SetFrameLevel(math.max(mainBarFrame:GetFrameLevel(), lowest - 1))
    end
end

function MainMenuBarMixin:SetupActionButtons()
    if InCombatLockdown() then return end

    AdoptBlizzardBarChildren(mainBarFrame)
    ShareActionButtonRefs(mainBarFrame, NUM_ACTIONBAR_BUTTONS)

    addon.MainBarDividers = addon.MainBarDividers or {}
    -- AddBarDividers hangs the pieces on the button's parent, so the buttons must already be ours.
    for slot = 1, 11 do
        functions.AddBarDividers(_G["ActionButton" .. slot])
        RecordMainBarDivider(slot)
    end
    if IsMainBarBackgroundHidden() then
        UpdateMainBarColumnDividers()
    end

    local barsDb = addon.db and addon.db.profile and addon.db.profile.mainbars
    local gapFor = {}
    for _, key in ipairs({ "player", "bottom_left", "bottom_right" }) do
        gapFor[key] = GetBarSpacing(barsDb, key)
    end

    for slot = 2, 12 do
        for _, row in ipairs(CHAINED_ROWS) do
            local current, previous = _G[row.prefix .. slot], _G[row.prefix .. (slot - 1)]
            if current and previous then
                if row.adopt then
                    current:SetParent(mainBarFrame)
                end
                current:SetSinglePoint("LEFT", previous, "RIGHT", gapFor[row.spacingKey], 0)
            end
        end
    end
    local btnLevel = mainBarFrame:GetFrameLevel() + 5
    for slot = 1, NUM_ACTIONBAR_BUTTONS do
        local btn = _G["ActionButton" .. slot]
        if btn then
            btn:SetParent(mainBarFrame)
            btn:SetFrameLevel(btnLevel)
            btn:EnableMouse(true)
        end
    end
    if ActionBarUpButton then ActionBarUpButton:SetFrameLevel(btnLevel) end
    if ActionBarDownButton then ActionBarDownButton:SetFrameLevel(btnLevel) end
end

function MainMenuBarMixin:SetupActionBarArt()
    if MainMenuBarArtFrame then
        MainMenuBarArtFrame:EnableMouse(false)
        MainMenuBarArtFrame:SetAlpha(0)
    end
    for _, region in ipairs({ MainMenuBarLeftEndCap, MainMenuBarRightEndCap }) do
        if region then
            region:SetParent(mainBarArt)
            if region.SetDrawLayer then
                region:SetDrawLayer("OVERLAY", 7)
            end
        end
    end
    self:update_main_bar_background()
    if UpdateGryphonStyle then
        UpdateGryphonStyle()
    end
end

function MainMenuBarMixin:update_main_bar_background()
    if addon.RefreshActionBarVisibility then
        addon.RefreshActionBarVisibility()
    end
end

local PAGE_ARROWS = {
    { button = "ActionBarUpButton", art = "pageuparrow", y = 8 },
    { button = "ActionBarDownButton", art = "pagedownarrow", y = -14 },
}

local SECONDARY_BAR_SCALES = {
    { bar = "MultiBarRight", key = "scale_rightbar" },
    { bar = "MultiBarLeft", key = "scale_leftbar" },
    { bar = "MultiBarBottomLeft", key = "scale_bottomleft", fallback = 0.9 },
    { bar = "MultiBarBottomRight", key = "scale_bottomright", fallback = 0.9 },
}

function MainMenuBarMixin:SetupActionBar()
    local homeBar = mainBarFrame
    local leadButton = ActionButton1
    leadButton:SetParent(homeBar)
    leadButton:SetSinglePoint("BOTTOMLEFT", homeBar, "BOTTOMLEFT", 2, 2)
    SeatBorderArt()

    local pageCfg = config.buttons.pages
    local pageLabel = MainMenuBarPageNumber
    if pageCfg.show then
        for _, arrow in ipairs(PAGE_ARROWS) do
            functions.SetupPageArrow(_G[arrow.button], mainBarArt, arrow.art, arrow.y)
        end
        pageLabel:SetParent(mainBarArt)
        pageLabel:SetSinglePoint("CENTER", ActionBarDownButton, "CENTER", -1, 12)
        local fontPath, fontSize, fontFlags = unpack(pageCfg.font)
        pageLabel:SetFont(fontPath, fontSize, fontFlags)
        pageLabel:SetDrawLayer("OVERLAY", 7)
        pageLabel:SetShadowOffset(1.2, -1.2)
        pageLabel:SetShadowColor(0, 0, 0, 1)
    else
        for _, arrow in ipairs(PAGE_ARROWS) do
            _G[arrow.button]:Hide()
        end
        pageLabel:Hide()
    end

    MultiBarBottomRight:EnableMouse(false)

    local barsCfg = config.mainbars
    for _, entry in ipairs(SECONDARY_BAR_SCALES) do
        local bar = _G[entry.bar]
        if bar then
            bar:SetScale(barsCfg[entry.key] or entry.fallback)
        end
    end
end

local function PositionSideBarButtons(barPrefix, barFrame, containerFrame, count, columns, spacing, buttonOrder)
    if not barFrame then return end

    count   = math.max(1, math.min(12, count or 12))
    columns = math.max(1, math.min(12, columns or 1))
    spacing = spacing or ACTION_BUTTON_SPACING
    if not VALID_BUTTON_ORDERS[buttonOrder] then
        buttonOrder = "top_left"
    end
    local step = ACTION_BUTTON_SIZE + spacing

    -- Position visible buttons in a grid
    -- Side bars are always multibars — do NOT call :Show() on their
    -- buttons.  Blizzard’s ActionButton_Update handles visibility via
    -- the showgrid attribute and the "Always Show Action Bars" CVar.
    for index = 1, NUM_ACTIONBAR_BUTTONS do
        local button = _G[barPrefix .. index]
        if button then
            if index <= count then
                local gridIndex = index - 1
                local row = math.floor(gridIndex / columns)
                local col = gridIndex % columns
                SetBarGridButtonPoint(button, barFrame, row, col, buttonOrder, 0, 0, step)
                -- NOT calling button:Show() — let ActionButton_Update decide
            else
                button:ClearAllPoints()
                button:SetPoint("CENTER", UIParent, "BOTTOM", 0, -666)
                button:Hide()
            end
        end
    end

    -- Resize barFrame to fit the button grid (prevents invisible overhang on orientation change).
    local effectiveCols = math.min(columns, count)
    local rows = math.ceil(count / columns)
    local w = effectiveCols * ACTION_BUTTON_SIZE + (effectiveCols - 1) * spacing
    local h = rows       * ACTION_BUTTON_SIZE + (rows       - 1) * spacing
    barFrame:SetSize(w, h)

    if containerFrame then
        barFrame:ClearAllPoints()
        barFrame:SetPoint("TOPLEFT", containerFrame, "TOPLEFT", 0, 0)
    end
end

local function StabilizeSecondaryBarLayering()
    if InCombatLockdown() then
        return
    end

    -- MultiActionBars.xml puts these in HIGH, where they cut through every window the panel
    -- manager raises to the top of MEDIUM: the world map, the bags, the character panel.
    local secondaryBars = {MultiBarBottomLeft, MultiBarBottomRight, MultiBarRight, MultiBarLeft,
        BonusActionBarFrame, VehicleMenuBarActionButtonFrame}
    for _, bar in pairs(secondaryBars) do
        if bar and bar.SetToplevel then
            bar:SetToplevel(false)
            bar:SetFrameStrata("MEDIUM")
        end
    end

    local secondaryPrefixes = {"MultiBarBottomLeftButton", "MultiBarBottomRightButton", "MultiBarRightButton", "MultiBarLeftButton"}
    for _, prefix in ipairs(secondaryPrefixes) do
        for index = 1, NUM_ACTIONBAR_BUTTONS do
            local button = _G[prefix .. index]
            if button and button.SetToplevel then
                button:SetToplevel(false)
            end
        end
    end
end

function addon.PositionActionBars()
    if InCombatLockdown() then
        return
    end

    local db = addon.db and addon.db.profile and addon.db.profile.mainbars
    if not db then
        return
    end

    -- Right bar: grid layout using columns (horizontal = 12 cols, vertical = 1 col)
    if MultiBarRight then
        local containerFrame = addon.ActionBarFrames and addon.ActionBarFrames.rightbar
        local rightCfg = db.right or {}
        local rightCount = rightCfg.buttons_shown or 12
        local rightCols = rightCfg.columns or 1
        local rightRows = math.ceil(rightCount / rightCols)
        PositionSideBarButtons("MultiBarRightButton", MultiBarRight, containerFrame,
            rightCount, rightCols, GetBarSpacing(db, "right"),
            ResolveBarButtonOrder(rightCfg, "top_left", rightRows))
    end

    -- Left bar: grid layout using columns
    if MultiBarLeft then
        local containerFrame = addon.ActionBarFrames and addon.ActionBarFrames.leftbar
        local leftCfg = db.left or {}
        local leftCount = leftCfg.buttons_shown or 12
        local leftCols = leftCfg.columns or 1
        local leftRows = math.ceil(leftCount / leftCols)
        PositionSideBarButtons("MultiBarLeftButton", MultiBarLeft, containerFrame,
            leftCount, leftCols, GetBarSpacing(db, "left"),
            ResolveBarButtonOrder(leftCfg, "top_left", leftRows))
    end
end

local function ResizeContainerStable(container, newW, newH)
    if not container then return end
    local oldW, oldH = container:GetWidth(), container:GetHeight()
    if oldW == newW and oldH == newH then return end -- nothing to do

    -- Remember the visual center of the container in screen pixels
    local cx, cy = container:GetCenter()
    if not cx or not cy then
        -- Frame not yet shown; just resize without compensation
        container:SetSize(newW, newH)
        return
    end

    -- Resize
    container:SetSize(newW, newH)

    -- After resize the anchor point is the same but the visual center
    -- shifted because the frame grew/shrank around its anchor.  Read
    -- the NEW center and calculate the delta.
    local cx2, cy2 = container:GetCenter()
    if not cx2 or not cy2 then return end

    local dx = cx - cx2
    local dy = cy - cy2
    if math.abs(dx) < 0.5 and math.abs(dy) < 0.5 then return end

    -- Shift the anchor to cancel the visual movement
    local point, rel, relPoint, px, py = container:GetPoint(1)
    if point then
        container:SetPoint(point, rel, relPoint, (px or 0) + dx, (py or 0) + dy)
    end
end

local function BarContainerSize(cols, count, spacing)
    cols  = math.max(1, cols or 1)
    count = math.max(1, count or 12)
    spacing = spacing or ACTION_BUTTON_SPACING
    local effectiveCols = math.min(cols, count)
    local rows = math.ceil(count / cols)
    local w = effectiveCols * ACTION_BUTTON_SIZE + (effectiveCols - 1) * spacing
    local h = rows * ACTION_BUTTON_SIZE + (rows - 1) * spacing
    return w, h
end

-- heightPadding 6 / edgePad 2 puts 2px under the buttons and 4px over; this shift re-centers them.
local function GetMainBarButtonCenterOffsetY()
    local edgePad = 2
    return (DEFAULT_HEIGHT_PADDING / 2) - edgePad
end

function addon.UpdateOverlaySizes()
    local db = addon.db and addon.db.profile and addon.db.profile.mainbars
    if not db then return end

    if addon.ActionBarFrames.mainbar and addon.MainBar then
        local w, h = addon.MainBar:GetSize()
        local scale = db.scale_actionbar or 0.9
        ResizeContainerStable(addon.ActionBarFrames.mainbar, w * scale, h * scale)
        if not InCombatLockdown() then
            local oy = GetMainBarButtonCenterOffsetY() * scale
            addon.MainBar:ClearAllPoints()
            addon.MainBar:SetPoint("CENTER", addon.ActionBarFrames.mainbar, "CENTER", 0, oy)
        end
    end

    if addon.ActionBarFrames.rightbar then
        local cfg = db.right or {}
        local w, h = BarContainerSize(cfg.columns or 1, cfg.buttons_shown or 12, GetBarSpacing(db, "right"))
        local scale = db.scale_rightbar or 0.9
        ResizeContainerStable(addon.ActionBarFrames.rightbar, w * scale, h * scale)
    end

    if addon.ActionBarFrames.leftbar then
        local cfg = db.left or {}
        local w, h = BarContainerSize(cfg.columns or 1, cfg.buttons_shown or 12, GetBarSpacing(db, "left"))
        local scale = db.scale_leftbar or 0.9
        ResizeContainerStable(addon.ActionBarFrames.leftbar, w * scale, h * scale)
    end

    if addon.ActionBarFrames.bottombarleft then
        local cfg = db.bottom_left or {}
        local w, h = BarContainerSize(cfg.columns or 12, cfg.buttons_shown or 12, GetBarSpacing(db, "bottom_left"))
        local scale = db.scale_bottomleft or 0.9
        ResizeContainerStable(addon.ActionBarFrames.bottombarleft, w * scale, h * scale)
    end

    if addon.ActionBarFrames.bottombarright then
        local cfg = db.bottom_right or {}
        local w, h = BarContainerSize(cfg.columns or 12, cfg.buttons_shown or 12, GetBarSpacing(db, "bottom_right"))
        local scale = db.scale_bottomright or 0.9
        ResizeContainerStable(addon.ActionBarFrames.bottombarright, w * scale, h * scale)
    end
end

local function GetXpRepConfig()
    return addon.db and addon.db.profile and addon.db.profile.xprepbar
end

local function GetXpBarStyle()
    local cfg = GetXpRepConfig()
    return cfg and cfg.style or "dragonflightui"
end

local function GetXpBarHeight(styleOverride)
    local cfg = GetXpRepConfig() or {}
    local s = styleOverride or GetXpBarStyle()
    if s == "retailui" then
        return cfg.bar_height_retailui or 9
    else
        return cfg.bar_height_dfui or 14
    end
end

-- No level-cap test: custom servers show 53/1 at the cap, and noop kills MainMenuExpBar's events.
local function IsXpBarVisible()
    local maxXP = UnitXPMax("player")
    if not maxXP or maxXP <= 0 then return false end
    local currXP = UnitXP("player") or 0
    return currXP < maxXP
end

-- The defaults leave room for one bar: a slot up with XP and rep, a short drop with neither (max level).
local function GetDualBarVerticalOffset()
    local xpShown = IsXpBarVisible()
    if xpShown ~= (GetWatchedFactionInfo() ~= nil) then return 0 end
    if not IsWidgetAtDefaultPosition("xpbar") or not IsWidgetAtDefaultPosition("repbar") then return 0 end
    local slot = GetXpBarHeight() + 2
    return xpShown and slot or -math.min(slot, EMPTY_BARS_DROP)
end

function MainMenuBarMixin:SetupStatusBars()
    if PetActionBarFrame then
        local db = addon.db and addon.db.profile and addon.db.profile.mainbars
        if db and db.scale_petbar then
            PetActionBarFrame:SetScale(db.scale_petbar)
        elseif config.mainbars.scale_petbar then
            PetActionBarFrame:SetScale(config.mainbars.scale_petbar)
        end

            local petbarModuleEnabled = addon.IsModuleEnabled and addon:IsModuleEnabled("petbar")
            if petbarModuleEnabled then
                PetActionBarFrame:EnableMouse(false)
                PetActionBarFrame:SetAlpha(0)
                PetActionBarFrame:Hide()
            else
                PetActionBarFrame:EnableMouse(true)
            end
    end

    -- Hide Blizzard XP/Rep text by default (both styles manage their own)
    if MainMenuBarExpText then MainMenuBarExpText:Hide() end
    if ReputationWatchBarText then ReputationWatchBarText:Hide() end
end

-- 3.3.5a StatusBars squash the whole texture into the fill; crop it so the capped art keeps its shape.
local function CropStatusBarFill(bar)
    local vmin, vmax = bar:GetMinMaxValues()
    if not vmax or vmax <= vmin then return end
    local pct = (bar:GetValue() - vmin) / (vmax - vmin)
    bar:GetStatusBarTexture():SetTexCoord(0, math.max(0, math.min(pct, 1)), bar.texTop or 0, bar.texBottom or 1)
end

-- The 16px-tall rep sheets sit lower than RepYellow/XP\Main; this stretches their rows onto the frame.
local SHORT_REP_TEXTOP, SHORT_REP_TEXBOTTOM = 0.0605, 0.9677

local function ShowXpBarTooltip(owner)
    local currXP, maxXP = UnitXP("player"), UnitXPMax("player")
    if not maxXP or maxXP <= 0 then return end
    local restedXP = GetXPExhaustion() or 0
    local pct = 100 * currXP / maxXP

    GameTooltip_SetDefaultAnchor(GameTooltip, owner)
    GameTooltip:SetText(format("%s%d / %d (%.1f%%)", L["XP: "], currXP, maxXP, pct), 1, 1, 1)
    GameTooltip:AddDoubleLine(L["Remaining: "], format("|cFFFFFFFF%d (%.1f%%)", maxXP - currXP, 100 - pct))
    if restedXP > 0 then
        GameTooltip:AddDoubleLine(L["Rested: "],
            format("|cFFFFFFFF%d (%.1f%%)", restedXP, 100 * restedXP / (maxXP * 1.5)))
    end
    local _, stateName, multiplier = GetRestState()
    if stateName and multiplier then
        GameTooltip:AddLine(" ")
        GameTooltip:AddLine(format(EXHAUST_TOOLTIP1, stateName, multiplier * 100))
    end
    GameTooltip:Show()
end

local function ShowExhaustionTickTooltip(tick)
    local stateID, stateName, multiplier = GetRestState()
    if not stateID then return end
    local text = format(EXHAUST_TOOLTIP1, stateName, multiplier * 100)
    if IsResting() then
        local secs = GetTimeToWellRested()
        if secs then text = text .. format(EXHAUST_TOOLTIP4, math.ceil(secs / 60)) end
    elseif stateID == 4 or stateID == 5 then
        text = text .. EXHAUST_TOOLTIP2
    end
    GameTooltip_SetDefaultAnchor(GameTooltip, tick)
    GameTooltip:SetText(text)
    GameTooltip:Show()
end

-- The tick overhangs the main bar, so it rides just under the gryphons instead of with its own bar.
local function GetExhaustionTickLevel(fill)
    local level = fill:GetFrameLevel() + 1
    if mainBarArt then level = math.max(level, mainBarArt:GetFrameLevel() - 1) end
    return level
end

-- The 1137-texel strips ship as NAME (texels 0-1023) and NAME_r: past column 1024 d3d9ex draws nothing.
local function CreateXpStrip(bar, parent, layer, file, inset)
    local left = parent:CreateTexture(nil, layer)
    left:SetTexture(addon._dir .. file)
    left:SetPoint("TOPLEFT", parent, "TOPLEFT", 0, inset)
    left:SetPoint("BOTTOMLEFT", parent, "BOTTOMLEFT", 0, -inset)
    local right = parent:CreateTexture(nil, layer)
    right:SetTexture(addon._dir .. file .. "_r")
    right:SetTexCoord(0, 113 / 128, 0, 1)
    right:SetPoint("TOPLEFT", left, "TOPRIGHT", 0, 0)
    right:SetPoint("BOTTOMRIGHT", parent, "BOTTOMRIGHT", 0, -inset)
    left.right = right
    local function fit()
        left:SetWidth(math.max(1, bar:GetWidth() * 1024 / 1137))
    end
    bar:HookScript("OnSizeChanged", fit)
    fit()
    return left
end

local function CreateDragonflightUIXPBar()
    if dfXpBar then return dfXpBar end

    local cfg = GetXpRepConfig() or {}
    local sizeX = cfg.bar_width or 466
    local sizeY = GetXpBarHeight("dragonflightui")

    local f = CreateFrame("Frame", "DragonUI_XPBar", UIParent)
    f:SetSize(sizeX, sizeY)
    f:SetFrameLevel(2)

    -- Background layer
    f.Background = CreateXpStrip(f, f, "BACKGROUND", "XP\\Background", 0)

    -- Rested XP background bar (shows the TOTAL rested range behind main fill)
    f.RestedBar = CreateFrame("StatusBar", nil, f)
    f.RestedBar:SetPoint("TOPLEFT", 0, 0)
    f.RestedBar:SetPoint("BOTTOMRIGHT", 0, 0)
    f.RestedBar.Texture = f.RestedBar:CreateTexture(nil, "ARTWORK")
    f.RestedBar.Texture:SetTexture(addon._dir .. "XP\\RestedBackground")
    f.RestedBar.Texture:SetAllPoints()
    f.RestedBar.Texture:SetDrawLayer("ARTWORK", 0)
    f.RestedBar:SetStatusBarTexture(f.RestedBar.Texture)
    f.RestedBar:SetFrameLevel(3)
    f.RestedBar:SetAlpha(0.69)
    hooksecurefunc(f.RestedBar, "SetValue", CropStatusBarFill)

    -- Rested mark tick (small indicator at the end of rested range)
    local markSizeX, markSizeY = 14, sizeY + 6
    f.RestedBarMark = CreateFrame("Frame", nil, f)
    f.RestedBarMark:SetSize(markSizeX, markSizeY)
    f.RestedBarMark.Texture = f.RestedBarMark:CreateTexture(nil, "OVERLAY")
    f.RestedBarMark.Texture:SetTexture(addon._dir .. "XP\\uiexperiencebar")
    f.RestedBarMark.Texture:SetTexCoord(596 / 1024, 618 / 1024, 457 / 1024, 487 / 1024)
    f.RestedBarMark.Texture:SetAllPoints()

    -- Main XP progress bar
    f.Bar = CreateFrame("StatusBar", nil, f)
    f.Bar:SetPoint("TOPLEFT", 0, 0)
    f.Bar:SetPoint("BOTTOMRIGHT", 0, 0)
    f.Bar.Texture = f.Bar:CreateTexture(nil, "ARTWORK")
    f.Bar.Texture:SetTexture(addon._dir .. "XP\\Main")
    f.Bar.Texture:SetAllPoints()
    f.Bar:SetStatusBarTexture(f.Bar.Texture)
    f.Bar.Texture:SetDrawLayer("ARTWORK", 1)
    f.Bar:SetFrameLevel(4)
    f.Bar:EnableMouse(true)
    hooksecurefunc(f.Bar, "SetValue", CropStatusBarFill)

    -- Border overlay
    f.Border = CreateXpStrip(f, f.Bar, "OVERLAY", "XP\\Overlay", 1)

    -- Text (shown on hover via HIGHLIGHT, or always via OVERLAY)
    f.Text = f.Bar:CreateFontString(nil, "HIGHLIGHT", "SystemFont_Outline_Small")
    f.Text:SetTextColor(1, 1, 1, 1)
    f.Text:SetPoint("CENTER", 0, 1)

    f.TextPercent = f.Bar:CreateFontString(nil, "HIGHLIGHT", "SystemFont_Outline_Small")
    f.TextPercent:SetTextColor(1, 1, 1, 1)
    f.TextPercent:SetPoint("LEFT", f.Text, "RIGHT", 0, 0)

    -- Compatibility: forward right-click to Blizzard XP bar handler
    -- so server-side XP rate dropdowns still work when using custom DFUI bar.
    f.Bar:SetScript("OnMouseDown", function(self, button)
        if button ~= "RightButton" or not MainMenuExpBar then return end
        local handler = MainMenuExpBar:GetScript("OnMouseDown")
        if handler then
            handler(MainMenuExpBar, button)
        end
    end)

    f.Bar:SetScript("OnEnter", ShowXpBarTooltip)
    f.Bar:SetScript("OnLeave", function() GameTooltip:Hide() end)

    dfXpBar = f
    return f
end

local function CreateDragonflightUIRepBar()
    if dfRepBar then return dfRepBar end

    local cfg = GetXpRepConfig() or {}
    local sizeX = cfg.bar_width or 466
    local sizeY = GetXpBarHeight("dragonflightui")

    local f = CreateFrame("Frame", "DragonUI_RepBar", UIParent)
    f:SetSize(sizeX, sizeY)
    f:SetFrameLevel(2)

    -- Background
    f.Background = CreateXpStrip(f, f, "BACKGROUND", "XP\\Background", 0)

    -- Main rep progress bar
    f.Bar = CreateFrame("StatusBar", nil, f)
    f.Bar:SetPoint("TOPLEFT", 0, 0)
    f.Bar:SetPoint("BOTTOMRIGHT", 0, 0)
    f.Bar.Texture = f.Bar:CreateTexture(nil, "ARTWORK")
    f.Bar.Texture:SetTexture(addon._dir .. "Reputation\\Rep")
    f.Bar.Texture:SetAllPoints()
    f.Bar:SetStatusBarTexture(f.Bar.Texture)
    f.Bar:EnableMouse(true)
    f.Bar.texTop, f.Bar.texBottom = SHORT_REP_TEXTOP, SHORT_REP_TEXBOTTOM
    hooksecurefunc(f.Bar, "SetValue", CropStatusBarFill)

    -- Border overlay
    f.Border = CreateXpStrip(f, f.Bar, "OVERLAY", "XP\\Overlay", 1)

    -- Text (hover by default)
    f.Text = f.Bar:CreateFontString(nil, "HIGHLIGHT", "SystemFont_Outline_Small")
    f.Text:SetTextColor(1, 1, 1, 1)
    f.Text:SetPoint("CENTER", 0, 1)

    -- Click to open reputation panel
    f.Bar:SetScript("OnMouseDown", function(self, button)
        if button == "LeftButton" and not InCombatLockdown() then
            ToggleCharacter("ReputationFrame")
        end
    end)

    -- Tooltip
    f.Bar:SetScript("OnEnter", function(self)
        local name, standing, minRep, maxRep, value = GetWatchedFactionInfo()
        if name then
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:AddLine(name, 1, 1, 1)
            local standingLabel = _G["FACTION_STANDING_LABEL" .. standing] or ""
            GameTooltip:AddLine(standingLabel, NORMAL_FONT_COLOR.r, NORMAL_FONT_COLOR.g, NORMAL_FONT_COLOR.b)
            GameTooltip:AddDoubleLine(L["Reputation: "], format("|cFFFFFFFF%s / %s", value - minRep, maxRep - minRep))
            GameTooltip:Show()
        end
    end)
    f.Bar:SetScript("OnLeave", function() GameTooltip:Hide() end)

    dfRepBar = f
    return f
end

-- The tick nils its own OnUpdate once fully rested and never re-shows without this refresh.
local function UpdateDfuiExhaustionTick()
    if not ExhaustionTick or not dfXpBar then return end

    local cfg = GetXpRepConfig() or {}
    local showTick = addon.db and addon.db.profile and addon.db.profile.style
        and addon.db.profile.style.exhaustion_tick
    local exhaustionThreshold = GetXPExhaustion()
    local currXP = UnitXP("player")
    local maxXP = UnitXPMax("player")
    if not maxXP or maxXP == 0 then maxXP = 1 end
    local remainingXP = maxXP - currXP
    local isFullyRested = exhaustionThreshold and exhaustionThreshold >= remainingXP

    if showTick and exhaustionThreshold and exhaustionThreshold > 0 and not isFullyRested then
        local barW = dfXpBar:GetWidth()
        if not barW or barW == 0 then barW = cfg.bar_width or 466 end
        ExhaustionTick:SetParent(dfXpBar)
        ExhaustionTick:SetFrameStrata("MEDIUM")
        ExhaustionTick:SetFrameLevel(GetExhaustionTickLevel(dfXpBar.Bar))
        local tickPos = math.min(((currXP + exhaustionThreshold) / maxXP) * barW, barW)
        tickPos = math.max(tickPos, 0)
        ExhaustionTick:ClearAllPoints()
        ExhaustionTick:SetPoint("CENTER", dfXpBar, "LEFT", tickPos, 0)
        ExhaustionTick:SetScript("OnUpdate", function(self, elapsed)
            if not self.dragonuiTimer then return end
            self.dragonuiTimer = self.dragonuiTimer - elapsed
            if self.dragonuiTimer > 0 then return end
            self.dragonuiTimer = 1
            self:SetFrameLevel(GetExhaustionTickLevel(dfXpBar.Bar))
            local et = GetXPExhaustion()
            if not et or et <= 0 then self:Hide() return end
            local cx = UnitXP("player")
            local mx = UnitXPMax("player")
            if not mx or mx == 0 then return end
            if et >= (mx - cx) then self:Hide() return end
            local bw = dfXpBar:GetWidth()
            if not bw or bw == 0 then return end
            local tp = math.min(((cx + et) / mx) * bw, bw)
            tp = math.max(tp, 0)
            self:ClearAllPoints()
            self:SetPoint("CENTER", dfXpBar, "LEFT", tp, 0)
        end)
        ExhaustionTick.dragonuiTimer = 0
        ExhaustionTick:Show()
    else
        ExhaustionTick:Hide()
        ExhaustionTick:SetScript("OnUpdate", nil)
    end
end

local function UpdateDragonflightUIXPBar()
    if not dfXpBar then return end

    local cfg = GetXpRepConfig() or {}
    local sizeX = cfg.bar_width or 466
    local sizeY = GetXpBarHeight("dragonflightui")
    local markSizeX = 14

    -- Hide the custom XP bar when there's no XP to gain (max level,
    -- XP disabled, etc.).  Uses UnitXPMax — works on any server.
    if not IsXpBarVisible() then
        dfXpBar:Hide()
        return
    end
    dfXpBar:Show()

    local exhaustionStateID = GetRestState()
    local currXP = UnitXP("player")
    local maxXP = UnitXPMax("player")
    if maxXP == 0 then maxXP = 1 end
    local restedXP = GetXPExhaustion() or 0
    local pct = 100 * currXP / maxXP

    -- Set main bar texture based on rested state
    if exhaustionStateID == 1 then
        dfXpBar.Bar.Texture:SetTexture(addon._dir .. "XP\\Rested")
    else
        dfXpBar.Bar.Texture:SetTexture(addon._dir .. "XP\\Main")
    end
    dfXpBar.Bar:SetMinMaxValues(0, maxXP)
    dfXpBar.Bar:SetValue(currXP)

    -- Rested XP background bar
    local showRested = cfg.show_rested_bar ~= false
    if showRested and restedXP and restedXP > 0 then
        dfXpBar.RestedBar:Show()
        dfXpBar.RestedBar:SetMinMaxValues(0, maxXP)
        if (currXP + restedXP) > maxXP then
            dfXpBar.RestedBar:SetValue(maxXP)
            dfXpBar.RestedBarMark:Hide()
        else
            dfXpBar.RestedBar:SetValue(currXP + restedXP)
            local showMark = cfg.show_rested_mark ~= false
            if showMark then
                local bw = dfXpBar:GetWidth()
                if not bw or bw == 0 then bw = sizeX end
                dfXpBar.RestedBarMark:Show()
                dfXpBar.RestedBarMark:ClearAllPoints()
                dfXpBar.RestedBarMark:SetPoint("LEFT", dfXpBar, "LEFT",
                    (currXP + restedXP) / maxXP * bw - markSizeX / 2, 0)
            else
                dfXpBar.RestedBarMark:Hide()
            end
        end
    else
        dfXpBar.RestedBar:Hide()
        dfXpBar.RestedBarMark:Hide()
    end

    -- Text
    local alwaysText = cfg.always_show_text
    if alwaysText then
        dfXpBar.Text:SetDrawLayer("OVERLAY")
        dfXpBar.TextPercent:SetDrawLayer("OVERLAY")
    else
        dfXpBar.Text:SetDrawLayer("HIGHLIGHT")
        dfXpBar.TextPercent:SetDrawLayer("HIGHLIGHT")
    end

    dfXpBar.Text:SetText(string.format(L["XP: %d/%d"], currXP, maxXP))

    local showPercent = cfg.show_xp_percent ~= false
    if showPercent then
        local restedMax = maxXP * 1.5
        local restedPct = (restedMax > 0) and (100 * restedXP / restedMax) or 0
        local percentText = " = " .. format("%.1f%%", pct)
        if restedPct > 0 then
            percentText = percentText .. " (" .. format("%.1f%%", restedPct) .. " Rested)"
        end
        dfXpBar.TextPercent:SetText(percentText)
        dfXpBar.TextPercent:Show()
        -- Offset main text left by half the percent text width so the combined visual is centered
        local percentWidth = dfXpBar.TextPercent:GetStringWidth() or 0
        dfXpBar.Text:ClearAllPoints()
        dfXpBar.Text:SetPoint("CENTER", 0 - percentWidth / 2, 1)
    else
        dfXpBar.TextPercent:Hide()
        -- Reset to normal centering when percentage is off
        dfXpBar.Text:ClearAllPoints()
        dfXpBar.Text:SetPoint("CENTER", 0, 1)
    end
end

local function UpdateDragonflightUIRepBar()
    if not dfRepBar then return end

    local name, standing, minRep, maxRep, value = GetWatchedFactionInfo()
    if not name then
        dfRepBar:Hide()
        return
    end
    dfRepBar:Show()

    local cfg = GetXpRepConfig() or {}

    -- Standing-based texture color
    if standing == 1 or standing == 2 then
        dfRepBar.Bar.Texture:SetTexture(addon._dir .. "Reputation\\RepRed")
    elseif standing == 3 then
        dfRepBar.Bar.Texture:SetTexture(addon._dir .. "Reputation\\RepOrange")
    elseif standing == 4 then
        dfRepBar.Bar.Texture:SetTexture(addon._dir .. "Reputation\\RepYellow")
    else
        dfRepBar.Bar.Texture:SetTexture(addon._dir .. "Reputation\\RepGreen")
    end
    if standing == 4 then
        dfRepBar.Bar.texTop, dfRepBar.Bar.texBottom = 0, 1
    else
        dfRepBar.Bar.texTop, dfRepBar.Bar.texBottom = SHORT_REP_TEXTOP, SHORT_REP_TEXBOTTOM
    end

    dfRepBar.Bar:SetMinMaxValues(0, maxRep - minRep)
    dfRepBar.Bar:SetValue(value - minRep)

    -- Text
    local alwaysText = cfg.always_show_text
    if alwaysText then
        dfRepBar.Text:SetDrawLayer("OVERLAY")
    else
        dfRepBar.Text:SetDrawLayer("HIGHLIGHT")
    end
    dfRepBar.Text:SetText(name .. " " .. (value - minRep) .. " / " .. (maxRep - minRep))
end

local function ApplyRetailUIExpRepBarStyling()
    local cfg = GetXpRepConfig() or {}
    local barW = cfg.bar_width or 466
    local barH = GetXpBarHeight("retailui")
    local ExperienceBarAsset = addon._dir .. "XP\\uiexperiencebar"

    -- === XP BAR ===
    -- No ClearAllPoints: ConnectBarsToEditor/UpdateBarPositions own the anchors; clearing strands it at 0,0.
    if MainMenuExpBar then
        MainMenuExpBar:SetSize(barW, barH)
        MainMenuExpBar:SetFrameLevel(1)

        -- Replace all BACKGROUND textures in-place with ExperienceBar-Background atlas
        -- Clear original anchors first so our sizing takes effect (2-point anchors override SetSize)
        -- Extend 1px left, 2px right so background fully covers the area inside the border
        local bgFound = false
        for _, region in pairs({MainMenuExpBar:GetRegions()}) do
            if region:GetObjectType() == "Texture" and region:GetDrawLayer() == "BACKGROUND" then
                if not bgFound then
                    -- Use the first BACKGROUND texture as our single full-width background
                    region:ClearAllPoints()
                    region:SetPoint("TOPLEFT", MainMenuExpBar, "TOPLEFT", -1, 0)
                    region:SetPoint("BOTTOMRIGHT", MainMenuExpBar, "BOTTOMRIGHT", 2, 0)
                    region:SetTexture(ExperienceBarAsset)
                    region:SetTexCoord(0.00088878125 / 1024, 570 / 1024, 20 / 256, 29 / 256)
                    region:SetAlpha(1) -- RemoveBlizzardFrames sets alpha 0, must restore
                    region:Show()
                    bgFound = true
                else
                    -- Hide extra BACKGROUND textures (only need one)
                    region:Hide()
                end
            end
        end

        -- Clean up old custom background from previous approach
        if MainMenuExpBar._dragonuiBg then
            MainMenuExpBar._dragonuiBg:Hide()
        end

        -- Blizzard's own rested fill stays in use; it only needs the new height.
        if ExhaustionLevelFillBar then
            ExhaustionLevelFillBar:SetHeight(barH)
            ExhaustionLevelFillBar:Show()
        end

        -- Border: MainMenuXPBarTexture0 (noop.lua clears with SetTexture(nil), we re-apply)
        local borderTex = MainMenuXPBarTexture0
        if borderTex then
            borderTex:ClearAllPoints()
            borderTex:SetPoint("TOPLEFT", MainMenuExpBar, "TOPLEFT", -3, 3)
            borderTex:SetPoint("BOTTOMRIGHT", MainMenuExpBar, "BOTTOMRIGHT", 3, -6)
            borderTex:SetDrawLayer("OVERLAY", 1)
            borderTex:SetTexture(ExperienceBarAsset)
            borderTex:SetTexCoord(1 / 1024, 572 / 1024, 1 / 256, 18 / 256)
            borderTex:Show()
        end

        -- Blizzard's fill texture stays; hide the custom one an older version created.
        if MainMenuExpBar._dragonuiTex then
            MainMenuExpBar._dragonuiTex:Hide()
        end

        -- Clean up old custom rested overlay if it exists from previous approach
        if MainMenuExpBar._restedOverlay then
            MainMenuExpBar._restedOverlay:Hide()
        end

        -- XP text: handle visibility (always show vs hover only)
        if MainMenuBarExpText then
            MainMenuBarExpText:SetParent(MainMenuExpBar)
            MainMenuBarExpText:ClearAllPoints()
            MainMenuBarExpText:SetPoint("CENTER", MainMenuExpBar, "CENTER", 0, 2)

            -- Visibility: OVERLAY = always visible, HIGHLIGHT = hover only
            local alwaysText = cfg.always_show_text
            if alwaysText then
                MainMenuBarExpText:SetDrawLayer("OVERLAY", 3)
            else
                MainMenuBarExpText:SetDrawLayer("HIGHLIGHT")
            end
            -- Must Show() to undo the explicit Hide() from init
            MainMenuBarExpText:Show()
        end

        -- Exhaustion tick (safe handler replaces Blizzard's crash-prone OnUpdate)
        if ExhaustionTick then
            local showTick = addon.db and addon.db.profile and addon.db.profile.style
                and addon.db.profile.style.exhaustion_tick
            local exhaustionThreshold = GetXPExhaustion()
            local currXP = UnitXP("player")
            local maxXP = UnitXPMax("player")
            if not maxXP or maxXP == 0 then maxXP = 1 end

            -- Hide tick if rested XP fills the entire remaining bar
            local remainingXP = maxXP - currXP
            local isFullyRested = exhaustionThreshold and exhaustionThreshold >= remainingXP

            if showTick and exhaustionThreshold and exhaustionThreshold > 0 and not isFullyRested then
                ExhaustionTick:SetParent(MainMenuExpBar)
                ExhaustionTick:SetFrameStrata("MEDIUM")
                ExhaustionTick:SetFrameLevel(GetExhaustionTickLevel(MainMenuExpBar))
                -- Position immediately
                local tickPos = math.min(((currXP + exhaustionThreshold) / maxXP) * barW, barW)
                tickPos = math.max(tickPos, 0)
                ExhaustionTick:ClearAllPoints()
                ExhaustionTick:SetPoint("CENTER", MainMenuExpBar, "LEFT", tickPos, 0)
                -- Own timer field: Blizzard's MainMenuExpBar OnEnter/OnLeave/OnUpdate drive ExhaustionTick.timer.
                ExhaustionTick:SetScript("OnUpdate", function(self, elapsed)
                    if not self.dragonuiTimer then return end
                    self.dragonuiTimer = self.dragonuiTimer - elapsed
                    if self.dragonuiTimer > 0 then return end
                    self.dragonuiTimer = 1
                    self:SetFrameLevel(GetExhaustionTickLevel(MainMenuExpBar))
                    local et = GetXPExhaustion()
                    if not et or et <= 0 then
                        self:Hide()
                        return
                    end
                    local cx = UnitXP("player")
                    local mx = UnitXPMax("player")
                    if not mx or mx == 0 then return end
                    -- Hide if fully rested
                    if et >= (mx - cx) then
                        self:Hide()
                        return
                    end
                    local bw = MainMenuExpBar:GetWidth()
                    if not bw or bw == 0 then return end
                    local tp = math.min(((cx + et) / mx) * bw, bw)
                    tp = math.max(tp, 0)
                    self:ClearAllPoints()
                    self:SetPoint("CENTER", MainMenuExpBar, "LEFT", tp, 0)
                end)
                ExhaustionTick.dragonuiTimer = 0
                ExhaustionTick:Show()
            else
                ExhaustionTick:Hide()
                ExhaustionTick:SetScript("OnUpdate", nil)
            end
        end

        -- Hide the status overlay if it was created before (cleanup from old code)
        if MainMenuExpBar.status then
            MainMenuExpBar.status:Hide()
        end

        -- Explicitly set XP bar values: noop kills Blizzard's MainMenuBar
        -- events, so MainMenuExpBar_Update() never runs automatically.
        -- Without this the StatusBar fill is empty (0/0).
        local currXP = UnitXP("player")
        local maxXP = UnitXPMax("player")
        if maxXP and maxXP > 0 then
            MainMenuExpBar:SetMinMaxValues(math.min(0, currXP), maxXP)
            MainMenuExpBar:SetValue(currXP)
        end

        MainMenuExpBar:Show()
    end

    -- === REP BAR ===
    if ReputationWatchBar and ReputationWatchStatusBar then
        ReputationWatchBar:SetSize(barW, barH)
        ReputationWatchBar:SetFrameLevel(1)
        ReputationWatchStatusBar:SetAllPoints(ReputationWatchBar)
        ReputationWatchStatusBar:SetSize(barW, barH)
        -- Enable mouse on the StatusBar so HIGHLIGHT draw layer and OnEnter work.
        -- The StatusBar covers the full area via SetAllPoints, so it receives
        -- mouse events instead of the parent ReputationWatchBar.
        ReputationWatchStatusBar:EnableMouse(true)
        -- DON'T change rep StatusBar fill texture — leave Blizzard default

        -- Extend 1px left, 2px right so background fully covers the area inside the border
        local repBgTex = ReputationWatchStatusBarBackground
        if repBgTex then
            repBgTex:ClearAllPoints()
            repBgTex:SetPoint("TOPLEFT", ReputationWatchStatusBar, "TOPLEFT", -1, 0)
            repBgTex:SetPoint("BOTTOMRIGHT", ReputationWatchStatusBar, "BOTTOMRIGHT", 2, 0)
            repBgTex:SetTexture(ExperienceBarAsset)
            repBgTex:SetTexCoord(0.00088878125 / 1024, 570 / 1024, 20 / 256, 29 / 256)
            repBgTex:SetAlpha(1) -- RemoveBlizzardFrames may set alpha 0, must restore
        end

        -- Border: ReputationXPBarTexture0 (noop.lua clears, we re-apply)
        local repBorder = ReputationXPBarTexture0
        if repBorder then
            repBorder:ClearAllPoints()
            repBorder:SetPoint("TOPLEFT", ReputationWatchStatusBar, "TOPLEFT", -3, 2)
            repBorder:SetPoint("BOTTOMRIGHT", ReputationWatchStatusBar, "BOTTOMRIGHT", 3, -7)
            repBorder:SetDrawLayer("OVERLAY", 1)
            repBorder:SetTexture(ExperienceBarAsset)
            repBorder:SetTexCoord(1 / 1024, 572 / 1024, 1 / 256, 18 / 256)
            repBorder:Show()
        end

        local repBorder2 = ReputationWatchBarTexture0
        if repBorder2 then
            repBorder2:ClearAllPoints()
            repBorder2:SetPoint("TOPLEFT", ReputationWatchStatusBar, "TOPLEFT", -3, 2)
            repBorder2:SetPoint("BOTTOMRIGHT", ReputationWatchStatusBar, "BOTTOMRIGHT", 3, -7)
            repBorder2:SetDrawLayer("OVERLAY", 1)
            repBorder2:SetTexture(ExperienceBarAsset)
            repBorder2:SetTexCoord(1 / 1024, 572 / 1024, 1 / 256, 18 / 256)
            repBorder2:Show()
        end

        -- Hide the status overlay if it was created before (cleanup from old code)
        if ReputationWatchStatusBar.status then
            ReputationWatchStatusBar.status:Hide()
        end

        -- Explicitly set rep bar values: noop kills Blizzard's MainMenuBar
        -- events, so ReputationWatchBar_Update() never runs automatically.
        local fName, _, fMin, fMax, fValue = GetWatchedFactionInfo()
        if fName and fMax and fMax > fMin then
            ReputationWatchStatusBar:SetMinMaxValues(fMin, fMax)
            ReputationWatchStatusBar:SetValue(fValue)
        end

        -- Rep text: handle visibility (always show vs hover only)
        if ReputationWatchStatusBarText then
            ReputationWatchStatusBarText:SetParent(ReputationWatchStatusBar)
            ReputationWatchStatusBarText:ClearAllPoints()
            ReputationWatchStatusBarText:SetPoint("CENTER", ReputationWatchStatusBar, "CENTER", 0, 1)
            local alwaysText = cfg.always_show_text
            if alwaysText then
                ReputationWatchStatusBarText:SetDrawLayer("OVERLAY", 3)
                -- Set the text explicitly with faction name for "always show" mode
                local name, standing, minRep, maxRep, value = GetWatchedFactionInfo()
                if name then
                    local current = value - minRep
                    local maximum = maxRep - minRep
                    ReputationWatchStatusBarText:SetText(format("%s: %d / %d", name, current, maximum))
                end
            else
                ReputationWatchStatusBarText:SetDrawLayer("HIGHLIGHT")
            end
            ReputationWatchStatusBarText:Show()
        end
    end

    -- Re-apply dark mode tint — SetTexture() above resets vertex colors
    if addon.RefreshDarkModeXPRepBars then
        addon.RefreshDarkModeXPRepBars()
    end
end

local function ConnectBarsToEditor()
    if not addon.ActionBarFrames.xpbar or not addon.ActionBarFrames.repbar then return end

    local cfg = GetXpRepConfig() or {}
    local style = GetXpBarStyle()

    if style == "dragonflightui" then
        -- Hide Blizzard bars, show custom bars
        if MainMenuExpBar then
            MainMenuExpBar:SetParent(UIParent)
            MainMenuExpBar:ClearAllPoints()
            MainMenuExpBar:SetPoint("BOTTOM", UIParent, "BOTTOM", 0, -500)
            MainMenuExpBar:SetAlpha(0)
        end
        if ReputationWatchBar then
            ReputationWatchBar:SetParent(UIParent)
            ReputationWatchBar:ClearAllPoints()
            ReputationWatchBar:SetPoint("BOTTOM", UIParent, "BOTTOM", 0, -500)
            ReputationWatchBar:SetAlpha(0)
        end
        if ExhaustionTick then
            -- In DFUI, ExhaustionTick is managed by the tick logic below (if enabled)
            -- Always hide initially; the style-specific tick code will show if needed
            ExhaustionTick:Hide()
            ExhaustionTick:SetScript("OnUpdate", nil)
        end
        if ExhaustionLevelFillBar then ExhaustionLevelFillBar:Hide() end

        -- Create and parent custom bars to their own editor frames
        local xpBar = CreateDragonflightUIXPBar()
        local repBar = CreateDragonflightUIRepBar()

        -- Store references on addon table so dark mode can find them reliably
        addon.DfuiXpBar = xpBar
        addon.DfuiRepBar = repBar

        -- SetParent lifts them to the level-100 editor frame, over the gryphons; retailui-style bars sit at 1.
        xpBar:SetParent(addon.ActionBarFrames.xpbar)
        xpBar:SetScale(cfg.expbar_scale or 1.0)
        xpBar:SetFrameStrata("MEDIUM")
        xpBar:SetFrameLevel(2)
        xpBar.RestedBar:SetFrameLevel(3)
        xpBar.RestedBarMark:SetFrameLevel(3)
        xpBar.Bar:SetFrameLevel(4)

        repBar:SetParent(addon.ActionBarFrames.repbar)
        repBar:SetScale(cfg.repbar_scale or 1.0)
        repBar:SetFrameStrata("MEDIUM")
        repBar:SetFrameLevel(2)
        repBar.Bar:SetFrameLevel(3)

        -- Exhaustion tick for DragonflightUI: delegated to UpdateDfuiExhaustionTick()
        UpdateDfuiExhaustionTick()

        -- Re-apply dark mode tint to newly created bar borders
        if addon.RefreshDarkModeXPRepBars then
            addon.RefreshDarkModeXPRepBars()
        end

    else -- retailui
        -- Hide custom bars if they exist
        if dfXpBar then dfXpBar:Hide() end
        if dfRepBar then dfRepBar:Hide() end

        -- Parent Blizzard XP bar to its own editor frame
        if MainMenuExpBar then
            MainMenuExpBar:SetAlpha(1)
            MainMenuExpBar:ClearAllPoints()
            MainMenuExpBar:SetParent(addon.ActionBarFrames.xpbar)
            MainMenuExpBar:SetPoint("CENTER", addon.ActionBarFrames.xpbar, "CENTER", 0, 0)
            MainMenuExpBar:SetScale(cfg.expbar_scale or 1.0)
            MainMenuExpBar:SetFrameStrata("MEDIUM")
            MainMenuExpBar:SetFrameLevel(1)
            MainMenuExpBar:Show()
        end
        -- Parent Blizzard Rep bar to its own editor frame
        if ReputationWatchBar then
            ReputationWatchBar:SetAlpha(1)
            ReputationWatchBar:ClearAllPoints()
            ReputationWatchBar:SetParent(addon.ActionBarFrames.repbar)
            ReputationWatchBar:SetPoint("CENTER", addon.ActionBarFrames.repbar, "CENTER", 0, 0)
            ReputationWatchBar:SetScale(cfg.repbar_scale or 1.0)
            ReputationWatchBar:SetFrameStrata("MEDIUM")
            ReputationWatchBar:SetFrameLevel(1)
        end

        -- Re-apply styling since noop may have cleared textures
        ApplyRetailUIExpRepBarStyling()
    end
end

-- 3.3.5a StatusBar fill width sticks after SetSize unless SetValue actually changes.
local function NudgeStatusBarFill(bar)
    if not bar then return end
    local v = bar:GetValue()
    local vmin, vmax = bar:GetMinMaxValues()
    if not vmax or vmax <= vmin then return end
    bar:SetValue(vmin)
    bar:SetValue(v)
end

local function UpdateBarPositions()
    local cfg = GetXpRepConfig() or {}
    local style = GetXpBarStyle()
    local barW = cfg.bar_width or 466
    local barH = GetXpBarHeight()

    -- Resize editor frames to match bar dimensions
    if addon.ActionBarFrames.xpbar then
        addon.ActionBarFrames.xpbar:SetSize(barW, barH)
        addon.SetEditorBoxScale(addon.ActionBarFrames.xpbar, cfg.expbar_scale or 1)
    end
    if addon.ActionBarFrames.repbar then
        addon.ActionBarFrames.repbar:SetSize(barW, barH)
        addon.SetEditorBoxScale(addon.ActionBarFrames.repbar, cfg.repbar_scale or 1)
    end

    if style == "dragonflightui" then
        -- Resize root; fixed UV so chrome stretches with SetSize (no UV∝width).
        if dfXpBar then
            dfXpBar:SetSize(barW, barH)
            dfXpBar.Background:SetTexCoord(0, 1, 0, 1)
            dfXpBar.Border:SetTexCoord(0, 1, 0, 1)
            dfXpBar:ClearAllPoints()
            dfXpBar:SetPoint("CENTER", addon.ActionBarFrames.xpbar, "CENTER", 0, 0)
        end
        if dfRepBar then
            dfRepBar:SetSize(barW, barH)
            dfRepBar.Background:SetTexCoord(0, 1, 0, 1)
            dfRepBar.Border:SetTexCoord(0, 1, 0, 1)
            dfRepBar:ClearAllPoints()
            dfRepBar:SetPoint("CENTER", addon.ActionBarFrames.repbar, "CENTER", 0, 0)
        end

        UpdateDragonflightUIXPBar()
        UpdateDragonflightUIRepBar()
        if dfXpBar then
            NudgeStatusBarFill(dfXpBar.Bar)
            NudgeStatusBarFill(dfXpBar.RestedBar)
        end
        NudgeStatusBarFill(dfRepBar and dfRepBar.Bar)

    else -- retailui
        -- Position Blizzard XP bar centered in its editor frame
        if MainMenuExpBar then
            MainMenuExpBar:ClearAllPoints()
            MainMenuExpBar:SetSize(barW, barH)
            MainMenuExpBar:SetScale(cfg.expbar_scale or 1.0)
            MainMenuExpBar:SetPoint("CENTER", addon.ActionBarFrames.xpbar, "CENTER", 0, 0)
            NudgeStatusBarFill(MainMenuExpBar)
        end

        -- Position Blizzard Rep bar centered in its editor frame
        if ReputationWatchBar then
            ReputationWatchBar:ClearAllPoints()
            ReputationWatchBar:SetSize(barW, barH)
            ReputationWatchBar:SetScale(cfg.repbar_scale or 1.0)
            ReputationWatchBar:SetPoint("CENTER", addon.ActionBarFrames.repbar, "CENTER", 0, 0)
            if ReputationWatchStatusBar then
                ReputationWatchStatusBar:SetAllPoints(ReputationWatchBar)
                ReputationWatchStatusBar:SetSize(barW, barH)
                NudgeStatusBarFill(ReputationWatchStatusBar)
            end
        end
    end

    -- ========== XP BAR VISIBILITY ==========
    -- Show/hide the editor container based on whether the player can
    -- gain XP (UnitXPMax > 0).  This works on any server regardless
    -- of the configured level cap.
    if addon.ActionBarFrames.xpbar then
        if IsXpBarVisible() then
            addon.ActionBarFrames.xpbar:Show()
        else
            addon.ActionBarFrames.xpbar:Hide()
        end
    end
end

-- Never the containers: their higher frame level would steal OnEnter from the bars' own hover text.
local function GetXpRepHoverFrames()
    local frames = {}
    if MainMenuExpBar then table.insert(frames, MainMenuExpBar) end
    if ReputationWatchStatusBar then table.insert(frames, ReputationWatchStatusBar) end
    if dfXpBar and dfXpBar.Bar then table.insert(frames, dfXpBar.Bar) end
    if dfRepBar and dfRepBar.Bar then table.insert(frames, dfRepBar.Bar) end
    return frames
end

local function RegisterXpRepVisibility()
    if not (addon.VisibilityFade and addon.ActionBarFrames.xpbar and addon.ActionBarFrames.repbar) then return end
    addon.VisibilityFade.Register("xprepbar", addon.ActionBarFrames.xpbar, {
        frames = { addon.ActionBarFrames.repbar },
        dbTable = GetXpRepConfig,
        hoverFrames = GetXpRepHoverFrames(),
        enableMouse = false,
        -- Plain StatusBars, not secure action buttons — EnableMouse can react live in combat.
        clickThrough = true,
        mouseSafeInCombat = true,
    })
end

local function RefreshXpRepBars()
    local style = GetXpBarStyle()
    ConnectBarsToEditor()
    if style == "dragonflightui" then
        UpdateDragonflightUIXPBar()
        UpdateDragonflightUIRepBar()
    else
        ApplyRetailUIExpRepBarStyling()
    end
    UpdateBarPositions()
    RegisterXpRepVisibility()
    if addon.VisibilityFade then
        addon.VisibilityFade.Update("xprepbar")
    end
end

local function DisableMaxLevelBar()
    if MainMenuBarMaxLevelBar then
        MainMenuBarMaxLevelBar:Hide()
        MainMenuBarMaxLevelBar:EnableMouse(false)
        MainMenuBarMaxLevelBar:SetAlpha(0)
        -- Ensure it never interferes
        MainMenuBarMaxLevelBar:SetFrameLevel(0)
    end
end

local function RemoveBlizzardFrames()
    -- Disable MainMenuBarMaxLevelBar immediately
    DisableMaxLevelBar()
    
    local blizzFrames = {MainMenuBarPerformanceBar, MainMenuBarTexture0, MainMenuBarTexture1, MainMenuBarTexture2,
                         MainMenuBarTexture3, MainMenuBarMaxLevelBar, ReputationXPBarTexture1,
                         ReputationXPBarTexture2, ReputationXPBarTexture3, ReputationWatchBarTexture1,
                         ReputationWatchBarTexture2, ReputationWatchBarTexture3, MainMenuXPBarTexture1,
                         MainMenuXPBarTexture2, MainMenuXPBarTexture3, SlidingActionBarTexture0,
                         SlidingActionBarTexture1, BonusActionBarTexture0, BonusActionBarTexture1,
                         ShapeshiftBarLeft, ShapeshiftBarMiddle, ShapeshiftBarRight, PossessBackground1,
                         PossessBackground2}

    for _, frame in pairs(blizzFrames) do
        if frame then
            frame:SetAlpha(0)
            if frame == MainMenuBarMaxLevelBar then
                frame:EnableMouse(false)
                frame:Hide()
                frame:SetFrameLevel(0)
            end
        end
    end
end

local MIXIN_SETUP_ORDER = { "SetupActionButtons", "SetupActionBar", "SetupActionBarArt", "SetupStatusBars" }

function MainMenuBarMixin:initialize()
    for _, stepName in ipairs(MIXIN_SETUP_ORDER) do
        self[stepName](self)
    end
end

local function CreateActionBarFrames()
    local db = addon.db and addon.db.profile and addon.db.profile.mainbars

    -- Main bar - create a NEW container frame scaled to match the visible bar
    local mainScale = db and db.scale_actionbar or 0.9
    addon.ActionBarFrames.mainbar = addon.CreateUIFrame(
        mainBarFrame:GetWidth()  * mainScale,
        mainBarFrame:GetHeight() * mainScale,
        "MainBar")

    local rightCfg = db and db.right or {}
    local leftCfg  = db and db.left or {}
    local blCfg    = db and db.bottom_left or {}
    local brCfg    = db and db.bottom_right or {}

    local rW, rH  = BarContainerSize(rightCfg.columns or 1,  rightCfg.buttons_shown or 12, GetBarSpacing(db, "right"))
    local lW, lH  = BarContainerSize(leftCfg.columns or 1,   leftCfg.buttons_shown or 12, GetBarSpacing(db, "left"))
    local blW, blH = BarContainerSize(blCfg.columns or 12,   blCfg.buttons_shown or 12, GetBarSpacing(db, "bottom_left"))
    local brW, brH = BarContainerSize(brCfg.columns or 12,   brCfg.buttons_shown or 12, GetBarSpacing(db, "bottom_right"))

    local rScale  = db and db.scale_rightbar     or 0.9
    local lScale  = db and db.scale_leftbar      or 0.9
    local blScale = db and db.scale_bottomleft   or 0.9
    local brScale = db and db.scale_bottomright   or 0.9

    addon.ActionBarFrames.rightbar       = addon.CreateUIFrame(rW * rScale,  rH * rScale,  "RightBar")
    addon.ActionBarFrames.leftbar        = addon.CreateUIFrame(lW * lScale,  lH * lScale,  "LeftBar")
    addon.ActionBarFrames.bottombarleft  = addon.CreateUIFrame(blW * blScale, blH * blScale, "BottomBarLeft")
    addon.ActionBarFrames.bottombarright = addon.CreateUIFrame(brW * brScale, brH * brScale, "BottomBarRight")

    -- Separate XP and Rep bar editor frames (allows independent movement)
    local xpRepWidth = addon.ActionBarFrames.mainbar:GetWidth()
    local cfg = GetXpRepConfig() or {}
    local barH = GetXpBarHeight()
    addon.ActionBarFrames.xpbar = addon.CreateUIFrame(xpRepWidth, barH, "XPBar")
    addon.ActionBarFrames.repbar = addon.CreateUIFrame(xpRepWidth, barH, "RepBar")
end

local function PositionActionBarsToContainers_Initial()
    local mb = addon.db and addon.db.profile and addon.db.profile.mainbars

    if mainBarFrame and addon.ActionBarFrames.mainbar then
        local scale = (mb and mb.scale_actionbar) or 0.9
        local oy = GetMainBarButtonCenterOffsetY() * scale
        mainBarFrame:SetParent(UIParent)
        mainBarFrame:ClearAllPoints()
        mainBarFrame:SetPoint("CENTER", addon.ActionBarFrames.mainbar, "CENTER", 0, oy)
    end

    if MultiBarRight and addon.ActionBarFrames.rightbar then
        MultiBarRight:SetParent(UIParent)
        MultiBarRight:ClearAllPoints()
        MultiBarRight:SetPoint("TOPLEFT", addon.ActionBarFrames.rightbar, "TOPLEFT", 0, 0)
    end

    if MultiBarLeft and addon.ActionBarFrames.leftbar then
        MultiBarLeft:SetParent(UIParent)
        MultiBarLeft:ClearAllPoints()
        MultiBarLeft:SetPoint("TOPLEFT", addon.ActionBarFrames.leftbar, "TOPLEFT", 0, 0)
    end

    if MultiBarBottomLeft and addon.ActionBarFrames.bottombarleft then
        MultiBarBottomLeft:SetParent(UIParent)
        MultiBarBottomLeft:ClearAllPoints()
        MultiBarBottomLeft:SetPoint("CENTER", addon.ActionBarFrames.bottombarleft, "CENTER", 0, 0)
    end

    if MultiBarBottomRight and addon.ActionBarFrames.bottombarright then
        MultiBarBottomRight:SetParent(UIParent)
        MultiBarBottomRight:ClearAllPoints()
        MultiBarBottomRight:SetPoint("CENTER", addon.ActionBarFrames.bottombarright, "CENTER", 0, 0)
    end
end

local function PositionActionBarsToContainers()
    -- Only proceed if not in combat to avoid taint
    if InCombatLockdown() then
        return
    end

    -- Use the initial function for runtime positioning
    PositionActionBarsToContainers_Initial()
end

local function ApplyActionBarPositions()
    -- CRITICAL: Don't touch secure frames during combat to avoid taint
    -- XP/Rep bars are custom frames and can be positioned any time
    local inCombat = InCombatLockdown()

    if not addon.db or not addon.db.profile or not addon.db.profile.widgets then
        return
    end

    local widgets = addon.db.profile.widgets

    -- XP/rep stack offset: up with both bars, down with neither
    local dualBarOffset = GetDualBarVerticalOffset()

    -- Apply mainbar container position (with dual-bar offset if at default)
    -- Skip secure frames (mainbar, action bars) during combat to avoid taint
    if not inCombat and widgets.mainbar and addon.ActionBarFrames.mainbar then
        local config = widgets.mainbar
        if config.anchor then
            local extraY = 0
            if IsWidgetAtDefaultPosition("mainbar") then
                extraY = dualBarOffset
            end
            addon.ActionBarFrames.mainbar:ClearAllPoints()
            addon.ActionBarFrames.mainbar:SetPoint(config.anchor, config.posX, config.posY + extraY)
        end
    end

    -- Apply other bar positions
    -- Secure frames (action bars) are skipped during combat; custom frames
    -- (xpbar, repbar) are always safe to reposition.
    local secureFrames = {
        rightbar = true,
        leftbar = true,
        bottombarleft = true,
        bottombarright = true,
    }

    local barConfigs = {{
        name = "rightbar",
        frame = addon.ActionBarFrames.rightbar,
        config = widgets.rightbar,
        default = {"RIGHT", -10, -70}
    }, {
        name = "leftbar",
        frame = addon.ActionBarFrames.leftbar,
        config = widgets.leftbar,
        default = {"RIGHT", -45, -70}
    }, {
        name = "bottombarleft",
        frame = addon.ActionBarFrames.bottombarleft,
        config = widgets.bottombarleft,
        default = {"BOTTOM", 0, 120}
    }, {
        name = "bottombarright",
        frame = addon.ActionBarFrames.bottombarright,
        config = widgets.bottombarright,
        default = {"BOTTOM", 0, 160}
    }, -- Separate XP and Rep bar positioning
    {
        name = "xpbar",
        frame = addon.ActionBarFrames.xpbar,
        config = widgets.xpbar,
        default = {"BOTTOM", 0, 7}
    },
    {
        name = "repbar",
        frame = addon.ActionBarFrames.repbar,
        config = widgets.repbar,
        -- When XP bar is hidden (max level, etc.), default to XP bar's slot (Y=7)
        default = {"BOTTOM", 0, IsXpBarVisible() and 23 or 7}
    }}

    -- Frames that should receive the dual-bar vertical offset
    local dualBarOffsetFrames = {
        mainbar = true,  -- already handled above, but listed for clarity
        bottombarleft = true,
        bottombarright = true,
        petbar = true,   -- handled by petbar.lua via addon.UpdatePetbarPosition
        vehicleExit = true, -- handled by vehicle.lua via addon.UpdateVehicleExitPosition
    }
    -- Export so SaveUIFramePosition can strip offset before saving
    addon._dualBarOffsetWidgets = dualBarOffsetFrames

    for _, barData in ipairs(barConfigs) do
        -- Skip secure frames during combat to avoid taint
        if inCombat and secureFrames[barData.name] then
            -- skip this frame
        else
            -- Calculate extra Y for this frame (only if at default position)
            local extraY = 0
            if dualBarOffsetFrames[barData.name] and IsWidgetAtDefaultPosition(barData.name) then
                extraY = dualBarOffset
            end

            -- When XP bar is hidden (max level on any server, etc.),
            -- drop the rep bar to the XP bar's Y slot so it doesn't
            -- float above the action bar.
            local xpHiddenRepOverrideY = nil
            if barData.name == "repbar" and not IsXpBarVisible() and IsWidgetAtDefaultPosition("repbar") then
                xpHiddenRepOverrideY = 7  -- XP bar's default Y position
            end

            if barData.frame and barData.config and barData.config.anchor then
                local config = barData.config
                local finalY = xpHiddenRepOverrideY or ResolveDefaultBarY(barData.name, config.posY)
                barData.frame:ClearAllPoints()
                barData.frame:SetPoint(config.anchor, config.posX, finalY + extraY)
            elseif barData.frame then
                -- Apply default position
                local default = barData.default
                local finalY = xpHiddenRepOverrideY or default[3]
                barData.frame:ClearAllPoints()
                barData.frame:SetPoint(default[1], UIParent, default[1], default[2], finalY + extraY)
            end
        end
    end
end

local function NotifyDualBarOffsetChanged()
    -- Re-apply action bar positions (mainbar, bottombarleft, bottombarright)
    ApplyActionBarPositions()
    -- Notify stance bar to update its position
    if addon.UpdateStanceBarPosition then
        addon.UpdateStanceBarPosition()
    end
    -- Notify vehicle exit button to update its position
    if addon.UpdateVehicleExitPosition then
        addon.UpdateVehicleExitPosition()
    end
    -- Notify petbar to update its position
    if addon.UpdatePetbarPosition then
        addon.UpdatePetbarPosition()
    end
end

local function RegisterActionBarFrames()
    -- Register all action bar frames
    local frameRegistrations = {{
        name = "mainbar",
        frame = addon.ActionBarFrames.mainbar,
        blizzardFrame = MainMenuBar,
        configPath = {"widgets", "mainbar"}
    }, {
        name = "rightbar",
        frame = addon.ActionBarFrames.rightbar,
        blizzardFrame = MultiBarRight,
        configPath = {"widgets", "rightbar"}
    }, {
        name = "leftbar",
        frame = addon.ActionBarFrames.leftbar,
        blizzardFrame = MultiBarLeft,
        configPath = {"widgets", "leftbar"}
    }, {
        name = "bottombarleft",
        frame = addon.ActionBarFrames.bottombarleft,
        blizzardFrame = MultiBarBottomLeft,
        configPath = {"widgets", "bottombarleft"}
    }, {
        name = "bottombarright",
        frame = addon.ActionBarFrames.bottombarright,
        blizzardFrame = MultiBarBottomRight,
        configPath = {"widgets", "bottombarright"}
    }, -- Separate XP and Rep bar registration with visibility-aware editor
    {
        name = "xpbar",
        frame = addon.ActionBarFrames.xpbar,
        blizzardFrame = nil,
        configPath = {"widgets", "xpbar"},
        editorVisible = function()
            -- Always editable in editor mode, regardless of current XP state
            return true
        end
    },
    {
        name = "repbar",
        frame = addon.ActionBarFrames.repbar,
        blizzardFrame = nil,
        configPath = {"widgets", "repbar"},
        editorVisible = function()
            -- Always editable in editor mode, regardless of current reputation state
            return true
        end
    }}

    for _, registration in ipairs(frameRegistrations) do
        if registration.frame then
            addon:RegisterEditableFrame({
                name = registration.name,
                frame = registration.frame,
                blizzardFrame = registration.blizzardFrame,
                configPath = registration.configPath,
                editorVisible = registration.editorVisible,
                -- Dual-bar offset, art-style default Y and the rep bar's drop into the XP slot at max level.
                applyPosition = function()
                    addon.ApplyActionBarPositions()
                    if addon.PositionActionBarsToContainers then addon.PositionActionBarsToContainers() end
                end,
            })
        end
    end
end

local function SetupActionBarDragHandlers()
    -- Add drag end handlers to reposition action bars
    for name, frame in pairs(addon.ActionBarFrames) do
        -- Exclude bars that don't need repositioning after drag
        if frame and name ~= "mainbar" then
            frame:HookScript("OnDragStop", function(self)
                PositionActionBarsToContainers()
            end)
        end
    end
end

local function EnsureGryphonsOnTop()
    if not mainBarArt then return end
    local maxLevel = 1
    for _, bar in pairs({MultiBarBottomLeft, MultiBarBottomRight, MultiBarLeft, MultiBarRight, mainBarFrame}) do
        if bar then
            maxLevel = math.max(maxLevel, bar:GetFrameLevel())
        end
    end
    -- Only the bars count: the editor containers sit at level 100 in FULLSCREEN and parent nothing.
    mainBarArt:SetFrameLevel(maxLevel + 15)
    if MainMenuBarLeftEndCap then
        MainMenuBarLeftEndCap:SetDrawLayer('OVERLAY', 7)
    end
    if MainMenuBarRightEndCap then
        MainMenuBarRightEndCap:SetDrawLayer('OVERLAY', 7)
    end
end

local function ApplyMainbarsSystem()
    if MainbarsModule.applied then
        return
    end

    -- CRITICAL: Disable MainMenuBarMaxLevelBar IMMEDIATELY
    if MainMenuBarMaxLevelBar then
        MainMenuBarMaxLevelBar:Hide()
        MainMenuBarMaxLevelBar:EnableMouse(false)
        MainMenuBarMaxLevelBar:SetAlpha(0)
        MainMenuBarMaxLevelBar:SetFrameLevel(0)
    end

    MainMenuBarMixin:initialize()
    addon.MainBar = mainBarFrame
    SetupMainBarPageDriver(mainBarFrame)
    EnsureBonusButtonsClickThrough()

    CreateActionBarFrames()
    ApplyActionBarPositions()
    RegisterActionBarFrames()

    -- Kept invisible until the first PLAYER_ENTERING_WORLD positions them, or they flash on reload.
    local barsToStabilize = {MultiBarBottomLeft, MultiBarBottomRight, MultiBarRight, MultiBarLeft}
    for _, bar in ipairs(barsToStabilize) do
        if bar then bar:SetAlpha(0) end
    end

    -- Set up XP/Rep bar system
    ConnectBarsToEditor()

    -- Force Blizzard bar updates so values/textures are properly initialized
    if MainMenuExpBar_Update then MainMenuExpBar_Update() end
    if ReputationWatchBar_Update then ReputationWatchBar_Update() end

    -- Hook MainMenuBarExpText:SetText to append XP percentage in RetailUI mode.
    -- This intercepts ALL text updates (hover, XP gain, etc.) so percentage
    -- is always present regardless of what Blizzard's TextStatusBar system does.
    if MainMenuBarExpText then
        local updatingXpText = false
        hooksecurefunc(MainMenuBarExpText, "SetText", function(self, text)
            if updatingXpText then return end
            if GetXpBarStyle() ~= "retailui" then return end
            local cfg = GetXpRepConfig() or {}
            if cfg.show_xp_percent == false then return end
            if not text or text == "" then return end

            local currXP = UnitXP("player")
            local maxXP = UnitXPMax("player")
            if not maxXP or maxXP == 0 then return end

            local pct = 100 * currXP / maxXP
            local restedXP = GetXPExhaustion() or 0
            local restedMax = maxXP * 1.5
            local restedPct = (restedMax > 0) and (100 * restedXP / restedMax) or 0
            local percentText = format(" (%.1f%%", pct)
            if restedPct > 0 then
                percentText = percentText .. format(", %.1f%% Rested", restedPct)
            end
            percentText = percentText .. ")"

            updatingXpText = true
            self:SetText(text .. percentText)
            updatingXpText = false
        end)

        -- Prevent Blizzard's TextStatusBar OnLeave from hiding XP text
        -- when "always show text" is enabled. Blizzard calls :Hide() on
        -- the FontString directly, so we must intercept that.
        hooksecurefunc(MainMenuBarExpText, "Hide", function(self)
            if GetXpBarStyle() ~= "retailui" then return end
            local cfg = GetXpRepConfig() or {}
            if cfg.always_show_text then
                self:Show()
            end
        end)
    end

    -- Same fix for rep bar text: prevent Blizzard's OnLeave from hiding it
    if ReputationWatchStatusBarText then
        hooksecurefunc(ReputationWatchStatusBarText, "Hide", function(self)
            if GetXpBarStyle() ~= "retailui" then return end
            local cfg = GetXpRepConfig() or {}
            if cfg.always_show_text then
                self:Show()
            end
        end)
    end

    -- Fix RetailUI rep bar hover text: ensure reputation values are shown on hover.
    -- Hook OnEnter on the StatusBar (not the parent ReputationWatchBar) because
    -- the StatusBar covers the full area via SetAllPoints and receives mouse events.
    --
    -- Text format is always "Faction Name: current / max".
    -- When "always show text" is ON, hover does nothing (text is already visible).
    -- When OFF, hover temporarily shows the text via OVERLAY draw layer.
    if ReputationWatchStatusBar then
        ReputationWatchStatusBar:HookScript("OnEnter", function(self)
            if GetXpBarStyle() ~= "retailui" then return end
            if not ReputationWatchStatusBarText then return end
            local cfg = GetXpRepConfig() or {}
            if cfg.always_show_text then return end -- already visible, no change needed
            local name, standing, minRep, maxRep, value = GetWatchedFactionInfo()
            if name then
                local current = value - minRep
                local maximum = maxRep - minRep
                ReputationWatchStatusBarText:SetText(format("%s: %d / %d", name, current, maximum))
                ReputationWatchStatusBarText:SetDrawLayer("OVERLAY", 3)
                ReputationWatchStatusBarText:Show()
            end
        end)
        ReputationWatchStatusBar:HookScript("OnLeave", function(self)
            if GetXpBarStyle() ~= "retailui" then return end
            if not ReputationWatchStatusBarText then return end
            local cfg = GetXpRepConfig() or {}
            if cfg.always_show_text then return end -- always visible, no change needed
            ReputationWatchStatusBarText:SetDrawLayer("HIGHLIGHT")
        end)
    end

    -- Blizzard's rest text only appends to the XP newbie tip, so the tick alone showed nothing.
    if ExhaustionTick then
        -- The tick overhangs the main bar's buttons; keep its mouse area to the XP bar's height.
        ExhaustionTick:SetHitRectInsets(10, 10, 9, 9)
        ExhaustionTick:HookScript("OnEnter", function(self)
            if IsModuleEnabled() then ShowExhaustionTickTooltip(self) end
        end)
    end
    if MainMenuExpBar then
        MainMenuExpBar:HookScript("OnEnter", function(self)
            if not IsModuleEnabled() then return end
            -- Blizzard's 1s timer would otherwise append its own rest text to our tooltip.
            if ExhaustionTick then ExhaustionTick.timer = nil end
            GameTooltip.canAddRestStateLine = nil
            ShowXpBarTooltip(self)
        end)
    end

    -- Hook Blizzard bar updates to re-apply styling and keep positioning in sync
    -- CRITICAL: MainMenuExpBar_Update resets textures — must re-apply our styling
    if _G.MainMenuExpBar_Update then
        hooksecurefunc('MainMenuExpBar_Update', function()
            local style = GetXpBarStyle()
            if style == "retailui" then
                ApplyRetailUIExpRepBarStyling()
            end
            UpdateBarPositions()
        end)
    end
    if _G.ReputationWatchBar_Update then
    hooksecurefunc('ReputationWatchBar_Update', function()
        local style = GetXpBarStyle()
        if style == "retailui" then
            ApplyRetailUIExpRepBarStyling()
        elseif ReputationWatchBar then
            -- Blizzard re-anchors it to MainMenuBar: an invisible click-eater over the action bar.
            ReputationWatchBar:ClearAllPoints()
            ReputationWatchBar:SetPoint("BOTTOM", UIParent, "BOTTOM", 0, -500)
        end
        UpdateBarPositions()
    end)
    end

    -- Position action bars immediately
    PositionActionBarsToContainers_Initial()

    -- Prevent click-only layer promotion on secondary bars.
    StabilizeSecondaryBarLayering()
    
    if addon.PositionActionBars then
        addon.PositionActionBars()
    elseif addon.PositionActionBarsToContainers then
        addon.PositionActionBarsToContainers()
    end

    -- Set up drag handlers - Execute immediately
    SetupActionBarDragHandlers()

    EnsureGryphonsOnTop()

    -- Store module state
    MainbarsModule.frames.mainBar = mainBarFrame
    MainbarsModule.frames.mainBarArt = mainBarArt
    MainbarsModule.actionBarFrames = addon.ActionBarFrames
    MainbarsModule.applied = true
end

local function InitializeMainbars()
    if not IsModuleEnabled() or MainbarsModule.initialized then
        return
    end

    addon.MainMenuBarMixin = MainMenuBarMixin
    mainBarFrame = CreateFrame('Frame', 'DragonUI_MainActionBar', UIParent, 'DragonUIMainBarTemplate');
    addon.MainBar = mainBarFrame

    mainBarArt = CreateFrame('Frame', 'DragonUI_MainActionBarArt', mainBarFrame);

    -- Mainbars owns the page driver so bonus/stance paging survives with the vehicle module disabled.
    addon.SetupMainBarPageDriver = SetupMainBarPageDriver

    mainBarFrame:SetScale(config.mainbars.scale_actionbar)
    mainBarArt:EnableMouse(false)
    mainBarArt:SetAllPoints(mainBarFrame)
    -- HIGH would draw the gryphons over the windows the panel manager raises to the top of MEDIUM.
    mainBarArt:SetFrameStrata("MEDIUM")
    mainBarArt:SetFrameLevel(mainBarFrame:GetFrameLevel() + 4)

    UpdateGryphonStyle = addon.UpdateGryphonStyle

    local function OnActionPageEvent()
        MainMenuBarPageNumber:SetText(GetActionBarPage())
        EnsureBonusButtonsClickThrough()
    end
    event:Subscribe(OnActionPageEvent, "ACTIONBAR_PAGE_CHANGED", "UPDATE_BONUS_ACTIONBAR", "UPDATE_SHAPESHIFT_FORM")

    -- Also accepts a Y saved with the dual-bar offset baked in, so an editor save doesn't break detection.
    IsWidgetAtDefaultPosition = function(widgetName)
        local known = defaultBottomPositions[widgetName]
        if not known then return false end
        local w = addon.db and addon.db.profile and addon.db.profile.widgets
                  and addon.db.profile.widgets[widgetName]
        if not w then return true end -- No saved position = default
        if w.anchor and w.anchor ~= "BOTTOM" then return false end
        local savedX = w.posX or known.posX
        local savedY = w.posY or known.posY
        -- X must match within ±1
        if math.abs(savedX - known.posX) > 1 then return false end
        local slot = GetXpBarHeight() + 2
        if NearBaseY(savedY, known.posY, slot) then return true end
        return IsNearArtDefaultY(widgetName, savedY, slot)
    end

    addon.GetDualBarVerticalOffset = GetDualBarVerticalOffset
    addon.IsWidgetAtDefaultPosition = IsWidgetAtDefaultPosition
    addon.ResolveWidgetDefaultY = ResolveDefaultBarY
    addon.GetFramedStackDrop = GetFramedStackDrop
    addon.RefreshXpRepBars = RefreshXpRepBars
    addon.UpdateExhaustionTick = RefreshXpRepBars
    addon.ApplyActionBarPositions = ApplyActionBarPositions
    addon.PositionActionBarsToContainers = PositionActionBarsToContainers

    ApplyMainbarsSystem()

    local blizzardBarArtRemoved = false
    xpRepEventFrame = CreateFrame("Frame")
    xpRepEventFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
    xpRepEventFrame:RegisterEvent("UPDATE_EXHAUSTION")
    xpRepEventFrame:RegisterEvent("PLAYER_XP_UPDATE")
    xpRepEventFrame:RegisterEvent("UPDATE_FACTION")
    xpRepEventFrame:RegisterEvent("PLAYER_REGEN_ENABLED")
    xpRepEventFrame:RegisterEvent("PLAYER_LEVEL_UP")
    xpRepEventFrame:SetScript("OnEvent", function(self, event)
        if not IsModuleEnabled() then return end
        local style = GetXpBarStyle()
        if event == "PLAYER_ENTERING_WORLD" then
            -- Must precede the styling below, which restores the alpha it zeroes on the retailui textures.
            if not blizzardBarArtRemoved then
                blizzardBarArtRemoved = true
                RemoveBlizzardFrames()
            end
            ConnectBarsToEditor()
            if style == "dragonflightui" then
                UpdateDragonflightUIXPBar()
                UpdateDragonflightUIRepBar()
            else
                ApplyRetailUIExpRepBarStyling()
            end
            UpdateBarPositions()
            -- The dragonflightui bars draw their own text.
            if style == "dragonflightui" then
                if MainMenuBarExpText then MainMenuBarExpText:Hide() end
                if ReputationWatchBarText then ReputationWatchBarText:Hide() end
            end
            NotifyDualBarOffsetChanged()
        elseif event == "PLAYER_LEVEL_UP" then
            -- Player leveled up — may have reached max level
            if style == "dragonflightui" then
                UpdateDragonflightUIXPBar()
                UpdateDragonflightUIRepBar()
                -- Re-evaluate exhaustion tick: it self-hides when fully rested
                -- (OnUpdate = nil) and won't re-show without an explicit refresh
                UpdateDfuiExhaustionTick()
            else
                ApplyRetailUIExpRepBarStyling()
            end
            UpdateBarPositions()
            -- Bar visibility changed — recalculate dual-bar offset for all frames
            NotifyDualBarOffsetChanged()
        elseif event == "UPDATE_EXHAUSTION" or event == "PLAYER_XP_UPDATE" then
            if style == "dragonflightui" then
                UpdateDragonflightUIXPBar()
                -- Refresh tick — exhaustion amount changed, tick may need to
                -- show/hide or reposition (e.g. became fully rested or woke up)
                UpdateDfuiExhaustionTick()
            else
                ApplyRetailUIExpRepBarStyling()
            end
            UpdateBarPositions()
        elseif event == "UPDATE_FACTION" then
            if style == "dragonflightui" then
                UpdateDragonflightUIRepBar()
            else
                ApplyRetailUIExpRepBarStyling()
            end
            UpdateBarPositions()
            -- Faction watch changed — rep bar visibility may have changed
            NotifyDualBarOffsetChanged()
        elseif event == "PLAYER_REGEN_ENABLED" then
            -- Combat ended: reposition all bars (secure frames were skipped during combat)
            UpdateBarPositions()
            NotifyDualBarOffsetChanged()
        end
    end)

    mainbarsEventFrame = CreateFrame("Frame")
    mainbarsEventFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
    mainbarsEventFrame:RegisterEvent("PLAYER_REGEN_ENABLED")
    mainbarsEventFrame:RegisterEvent("PET_BAR_UPDATE")
    mainbarsEventFrame:RegisterEvent("PET_BAR_UPDATE_COOLDOWN")
    mainbarsEventFrame:RegisterEvent("UNIT_PET")
    mainbarsEventFrame:RegisterEvent("UNIT_EXITED_VEHICLE")
    mainbarsEventFrame:RegisterEvent("UNIT_ENTERED_VEHICLE")
    mainbarsEventFrame:RegisterEvent("PLAYER_LOGIN")
    mainbarsEventFrame:RegisterEvent("UPDATE_SHAPESHIFT_FORMS")
    mainbarsEventFrame:RegisterEvent("UPDATE_SHAPESHIFT_FORM")
    mainbarsEventFrame:SetScript("OnEvent", function(self, event, unitOrAddon)
        if event == "PLAYER_ENTERING_WORLD" then
            RefreshMainBarPageState()

            if IsModuleEnabled() then
                EnsureGryphonsOnTop()
                addon.UpdatePetBarVisibility()
            end

            -- Final reposition and restore bar alpha (hidden during init to prevent flash)
            if not InCombatLockdown() and IsModuleEnabled() then
                ApplyActionBarPositions()
                PositionActionBarsToContainers()
                StabilizeSecondaryBarLayering()
                addon.ApplyAllBarButtonCounts()
            end
            local bars = {MultiBarBottomLeft, MultiBarBottomRight, MultiBarRight, MultiBarLeft}
            for _, bar in ipairs(bars) do
                if bar then bar:SetAlpha(1) end
            end
            if addon.RefreshActionBarVisibility then
                addon.RefreshActionBarVisibility()
            end

            -- Sync Blizzard CVars with DragonUI bar enable/disable settings
            addon.SyncBarCVarsFromProfile()

            self:UnregisterEvent("PLAYER_ENTERING_WORLD")

        elseif event == "PLAYER_LOGIN" then
            -- Set up profile callbacks - Execute immediately
            do
                if addon.db then
                    addon.db.RegisterCallback(MainbarsModule, "OnProfileChanged", function()
                        -- Execute immediately - no timer needed
                        addon.RefreshMainbarsSystem()
                    end)
                    addon.db.RegisterCallback(MainbarsModule, "OnProfileCopied", function()
                        -- Execute immediately - no timer needed
                        addon.RefreshMainbarsSystem()
                    end)
                    addon.db.RegisterCallback(MainbarsModule, "OnProfileReset", function()
                        -- Execute immediately - no timer needed
                        addon.RefreshMainbarsSystem()
                    end)

                    -- Initial refresh
                    addon.RefreshMainbarsSystem()
                end
            end

            self:UnregisterEvent("PLAYER_LOGIN")

        elseif event == "PLAYER_REGEN_ENABLED" then
            QueueFormPageCheck()
            -- Reposition when combat ends - Execute immediately
            if IsModuleEnabled() then
                ApplyActionBarPositions()
                PositionActionBarsToContainers()
                StabilizeSecondaryBarLayering()
                if addon.SetupMainBarPageDriver then
                    addon.SetupMainBarPageDriver(addon.MainBar)
                end
            end

        elseif event == "PET_BAR_UPDATE" or event == "PET_BAR_UPDATE_COOLDOWN" or event == "UNIT_PET" then
            -- Handle pet bar visibility and updates - Execute immediately
            if IsModuleEnabled() and (unitOrAddon == "player" or not unitOrAddon) then
                addon.UpdatePetBarVisibility()
            end

        elseif event == "UNIT_ENTERED_VEHICLE" or event == "UNIT_EXITED_VEHICLE" then
            -- Handle vehicle events that affect pet bar - Execute immediately
            if IsModuleEnabled() and unitOrAddon == "player" then
                addon.UpdatePetBarVisibility()
            end

        elseif event == "UPDATE_SHAPESHIFT_FORMS" then
            if IsPageByForm() then
                SyncMainBarPageCondition()
                QueueFormPageCheck()
            end

        elseif event == "UPDATE_SHAPESHIFT_FORM" then
            QueueFormPageCheck()
        end
    end)

    -- Mark module as initialized
    MainbarsModule.initialized = true
    MainbarsModule.applied = true

end

-- ============================================================================
-- BLIZZARD BAR TOGGLE SYNC (bar enable/disable ↔ Interface Options)
-- ============================================================================
-- In WoW 3.3.5a, bar visibility is controlled via global variables
-- SHOW_MULTI_ACTIONBAR_1..4 and persisted by SetActionBarToggles().
-- We sync DragonUI's actionbars.*_enabled settings bidirectionally.

local syncingBars = false

local secondaryBarButtonPrefixes = {
    bottom_left = "MultiBarBottomLeftButton",
    bottom_right = "MultiBarBottomRightButton",
    right = "MultiBarRightButton",
    left = "MultiBarLeftButton",
}

local function IsEditorModeActive()
    return addon.EditorMode and addon.EditorMode.IsActive and addon.EditorMode:IsActive()
end

local function IsSecondaryBarEnabled(config, barName)
    if not config then return false end
    if config[barName .. "_enabled"] == false then
        return false
    end
    -- Blizzard behavior: left bar (Right Bar 2) depends on right bar.
    if barName == "left" and config.right_enabled == false then
        return false
    end
    return true
end

-- The bar's DragonUI setting; IsShown lags behind it while a toggle is being applied.
function addon.IsSecondaryBarEnabled(barName)
    local config = addon.db and addon.db.profile and addon.db.profile.actionbars
    return config ~= nil and IsSecondaryBarEnabled(config, barName)
end

local function TopInUIParent(frame)
    local top = frame and frame:GetTop()
    if not top then return end
    return top * frame:GetEffectiveScale() / UIParent:GetEffectiveScale()
end

-- How far the row over the bottom bars (stance, totems, pet) drops when the bars under it are off.
function addon.GetBottomRowDrop()
    local config = addon.db and addon.db.profile and addon.db.profile.actionbars
    if not (config and IsWidgetAtDefaultPosition) or IsSecondaryBarEnabled(config, "bottom_right") then
        return 0
    end
    if not IsWidgetAtDefaultPosition("bottombarright") then return 0 end
    local lower
    if IsSecondaryBarEnabled(config, "bottom_left") then
        if not IsWidgetAtDefaultPosition("bottombarleft") then return 0 end
        lower = MultiBarBottomLeft
    else
        if not IsWidgetAtDefaultPosition("mainbar") then return 0 end
        lower = mainBarFrame
    end
    local rightTop, lowerTop = TopInUIParent(MultiBarBottomRight), TopInUIParent(lower)
    if not (rightTop and lowerTop) then return 0 end
    return math.max(0, rightTop - lowerTop)
end

-- Runs once a bar toggle has settled, so the rows read the final state instead of a mid-toggle Show.
local function NotifyBottomRowChanged()
    if addon.UpdateStanceBarPosition then
        addon.UpdateStanceBarPosition()
    end
    if addon.UpdateTotemBarPosition then
        addon.UpdateTotemBarPosition()
    end
    if addon.UpdatePetbarPosition then
        addon.UpdatePetbarPosition()
    end
end

local function SetSecondaryBarButtonsMouseEnabled(barName, enabled)
    if InCombatLockdown() then return end

    local prefix = secondaryBarButtonPrefixes[barName]
    if not prefix then return end

    for i = 1, NUM_ACTIONBAR_BUTTONS do
        local button = _G[prefix .. i]
        if button and button.EnableMouse then
            button:EnableMouse(enabled)
        end
    end
end

local function GetSecondaryBarContainerFrame(barName)
    local frames = addon.ActionBarFrames
    if not frames then return nil end

    local keyMap = {
        bottom_left = "bottombarleft",
        bottom_right = "bottombarright",
        right = "rightbar",
        left = "leftbar",
    }

    local key = keyMap[barName]
    return key and frames[key] or nil
end

local function SetSecondaryBarContainerVisibility(barName, enabled)
    local container = GetSecondaryBarContainerFrame(barName)
    if not container then return end

    if InCombatLockdown() then
        return
    end

    if IsEditorModeActive() then
        -- Only the bars that are on get an overlay; showing the rest made every toggle light up all four.
        if enabled then
            if not container:IsShown() then
                container:Show()
            end
            container:SetAlpha(1)
        else
            container:Hide()
        end
        if container.EnableMouse then
            container:EnableMouse(enabled and true or false)
        end
        return
    end

    if container.EnableMouse then
        container:EnableMouse(false)
    end

    if enabled then
        if not container:IsShown() then
            container:Show()
        end
        container:SetAlpha(1)
    else
        container:SetAlpha(0)
        container:Hide()
    end
end

-- Push DragonUI profile → Blizzard (persistent via SetActionBarToggles)
function addon.SyncBarCVarsFromProfile()
    if syncingBars then return end
    syncingBars = true
    local config = addon.db and addon.db.profile and addon.db.profile.actionbars
    if config then
        local blEnabled = IsSecondaryBarEnabled(config, "bottom_left")
        local brEnabled = IsSecondaryBarEnabled(config, "bottom_right")
        local rEnabled  = IsSecondaryBarEnabled(config, "right")
        local lEnabled  = IsSecondaryBarEnabled(config, "left")

        -- 1/0, not 1/nil — Blizzard's Interface Options checkboxes never reflected the disabled
        -- state because nil likely means "leave this bar's toggle unchanged", not "hide it".
        local bl = blEnabled and 1 or 0
        local br = brEnabled and 1 or 0
        local r  = rEnabled  and 1 or 0
        local l  = lEnabled  and 1 or 0

        -- SetActionBarToggles persists into Blizzard saved variables AND
        -- sets the SHOW_MULTI_ACTIONBAR_* globals AND calls MultiActionBar_Update.
        if SetActionBarToggles then
            -- Blizzard's callers always pass the always-show flag too; left nil it reads as "off".
            local alwaysShow = GetCVar("alwaysShowActionBars") == "1" and "1" or nil
            SetActionBarToggles(bl, br, r, l, alwaysShow)
        end

        -- Alpha isn't forced to 1 on enable — the trailing RefreshActionBarVisibility() call below
        -- applies the fade-correct value; forcing 1 here raced with it and flashed bars visible.
        if not InCombatLockdown() then
            local barMap = {
                { name = "bottom_left",  frame = MultiBarBottomLeft,  enabled = blEnabled },
                { name = "bottom_right", frame = MultiBarBottomRight, enabled = brEnabled },
                { name = "right",        frame = MultiBarRight,       enabled = rEnabled },
                { name = "left",         frame = MultiBarLeft,        enabled = lEnabled },
            }
            for _, bar in ipairs(barMap) do
                SetSecondaryBarContainerVisibility(bar.name, bar.enabled)
                SetSecondaryBarButtonsMouseEnabled(bar.name, bar.enabled)
                if bar.frame then
                    if bar.enabled then
                        bar.frame:Show()
                        if bar.frame.EnableMouse then
                            bar.frame:EnableMouse(true)
                        end
                    else
                        if bar.frame.EnableMouse then
                            bar.frame:EnableMouse(false)
                        end
                        bar.frame:SetAlpha(0)
                        bar.frame:Hide()
                    end
                end
            end
        end

        -- Re-apply DragonUI positioning (Blizzard may have moved things)
        if not InCombatLockdown() and MainbarsModule.applied then
            if addon.PositionActionBarsToContainers then
                addon.PositionActionBarsToContainers()
            end
            addon.ApplyAllBarButtonCounts()
        end
    end
    syncingBars = false

    -- Final visibility pass OUTSIDE the guard so our alpha system is authoritative
    if addon.RefreshActionBarVisibility then
        addon.RefreshActionBarVisibility()
    end
    NotifyBottomRowChanged()
end

-- Pull Blizzard globals → DragonUI profile (called from MultiActionBar_Update hook)
local function SyncBarGlobalsToProfile()
    if syncingBars then return end
    local config = addon.db and addon.db.profile and addon.db.profile.actionbars
    if not config then return end
    config.bottom_left_enabled  = (SHOW_MULTI_ACTIONBAR_1 == 1 or SHOW_MULTI_ACTIONBAR_1 == "1")
    config.bottom_right_enabled = (SHOW_MULTI_ACTIONBAR_2 == 1 or SHOW_MULTI_ACTIONBAR_2 == "1")
    config.right_enabled        = (SHOW_MULTI_ACTIONBAR_3 == 1 or SHOW_MULTI_ACTIONBAR_3 == "1")
    config.left_enabled         = (SHOW_MULTI_ACTIONBAR_4 == 1 or SHOW_MULTI_ACTIONBAR_4 == "1")
    -- MultiActionBar_Update runs on every loading screen; with mainbars off there is no DragonUI_MainActionBar.
    if not InCombatLockdown() and MainbarsModule.applied then
        if addon.PositionActionBarsToContainers then
            addon.PositionActionBarsToContainers()
        end
        addon.ApplyAllBarButtonCounts()
        if addon.RefreshActionBarVisibility then
            addon.RefreshActionBarVisibility()
        end
        NotifyBottomRowChanged()
    end

    -- Rebuild DragonUI's own options panel if it's open on this tab, so a change made via WoW's
    -- native Interface Options shows up immediately instead of only after reopening the panel.
    local Panel = addon.OptionsPanel
    if Panel and Panel.frame and Panel.frame:IsShown() and Panel.currentTab == "actionbars" then
        Panel:SelectTab(Panel.currentTab)
    end
end

-- Hook Blizzard's MultiActionBar_Update to capture changes from Interface Options
if MultiActionBar_Update then
    hooksecurefunc("MultiActionBar_Update", SyncBarGlobalsToProfile)
end

-- ============================================================================
-- ACTION BAR VISIBILITY SYSTEM (hover/combat show/hide)
-- ============================================================================
-- All bars (main + secondary) run on the shared addon.VisibilityFade engine below.

local MICROMENU_BUTTON_NAMES = {
    "CharacterMicroButton",
    "ProfessionMicroButton",
    "SpellbookMicroButton",
    "TalentMicroButton",
    "AchievementMicroButton",
    "QuestLogMicroButton",
    "GuildMicroButton",
    "SocialsMicroButton",
    "PVPMicroButton",
    "LFDMicroButton",
    "CompanionsMicroButton",
    "CollectionsMicroButton",
    "EJMicroButton",
    "StoreMicroButton",
    "PathToAscensionMicroButton",
    "ChallengesMicroButton",
    "MainMenuMicroButton",
    "HelpMicroButton",
}

local BAG_BUTTON_NAMES = {
    "MainMenuBarBackpackButton",
    "CharacterBag0Slot",
    "CharacterBag1Slot",
    "CharacterBag2Slot",
    "CharacterBag3Slot",
    "KeyRingButton",
    "DragonUI_BagsToggle", -- collapse/expand arrow for the small bags + keyring; hover on it must also reveal them
}

local function GetMainBarVisibilityDBTable()
    local ab = addon.db and addon.db.profile and addon.db.profile.actionbars
    if not ab then return nil end
    return {
        show_on_hover = ab.main_show_on_hover,
        show_in_combat = ab.main_show_in_combat,
        hide_in_combat = ab.main_hide_in_combat,
        visibility_logic = ab.main_visibility_logic,
        visibility_shown_alpha = ab.visibility_shown_alpha,
        visibility_hidden_alpha = ab.visibility_hidden_alpha,
        visibility_fade_in_duration = ab.visibility_fade_in_duration,
        visibility_fade_out_duration = ab.visibility_fade_out_duration,
        visibility_fade_out_delay = ab.visibility_fade_out_delay,
    }
end

-- Blizzard hides empty action slots on its own (ActionButton_Update); IsMainSlotShown picks which come back.
local function ReassertMainBarShown()
    if InCombatLockdown() then return end
    -- The fade engine's own triggers (combat, hover) can fire mid-vehicle; never undo its Hide().
    if UnitHasVehicleUI and UnitHasVehicleUI("player") then return end
    if addon.MainBar then addon.MainBar:Show() end
    for i = 1, 12 do
        local btn = _G["ActionButton" .. i]
        if btn and IsMainSlotShown(btn) then btn:Show() end
    end
end

-- Names update_main_bar_background() also protects from being faded — functional bars/buttons that
-- happen to be parented under DragonUI_MainActionBar, not decorative art.
local MAINBAR_PROTECTED_CHILD_NAMES = {
    DragonUI_MainActionBarArt = true,
    MultiBarBottomLeft = true,
    MultiBarBottomRight = true,
    MicroButtonAndBagsBar = true,
    CharacterMicroButton = true,
    SpellbookMicroButton = true,
    TalentMicroButton = true,
    AchievementMicroButton = true,
    bagsFrame = true,
    MainMenuBarBackpackButton = true,
    QuestLogMicroButton = true,
    GuildMicroButton = true,
    SocialsMicroButton = true,
    PVPMicroButton = true,
    LFDMicroButton = true,
    LFGMicroButton = true,
    CompanionsMicroButton = true,
    EJMicroButton = true,
    StoreMicroButton = true,
    MainMenuMicroButton = true,
    HelpMicroButton = true,
    MainMenuExpBar = true,
    ReputationWatchBar = true,
    KeyRingButton = true,
}

local function IsMainBarProtectedChild(name)
    if not name then return false end
    if MAINBAR_PROTECTED_CHILD_NAMES[name] then return true end
    if string.find(name, "ActionButton") or string.find(name, "MicroButton") or string.find(name, "Bag") then
        return true
    end
    return false
end

-- Border/background art also lives as loose regions on DragonUI_MainActionBar and on unnamed child frames
-- (shows up in /fstack only as "table: 0x..."), so walk both — same as update_main_bar_background().
local function CollectMainBarLooseArtRegions(mainBarFrame)
    local regions = {}
    for i = 1, mainBarFrame:GetNumRegions() do
        local region = select(i, mainBarFrame:GetRegions())
        if region and region:GetObjectType() == "Texture" and not region._isDragonUIDivider then
            local texPath = region:GetTexture()
            if texPath and not string.find(texPath, "ICON") then
                table.insert(regions, region)
            end
        end
    end
    for i = 1, mainBarFrame:GetNumChildren() do
        local child = select(i, mainBarFrame:GetChildren())
        local name = child and child:GetName()
        if child and not IsMainBarProtectedChild(name) then
            for j = 1, child:GetNumRegions() do
                local region = select(j, child:GetRegions())
                if region and region:GetObjectType() == "Texture" then
                    table.insert(regions, region)
                end
            end
        end
    end
    return regions
end

local function SyncMainBarVisibility()
    local mainBarFrame = addon.MainBar
    local mainAlphaAnchor = ActionButton1
    if not mainBarFrame or not mainAlphaAnchor or not addon.VisibilityFade then return end
    -- Re-seat once buttons.lua has grown the slots to 37; both read the live slot size.
    SeatBorderArt()
    addon.UpdateGryphonStyle()

    -- Buttons always fade with hover/combat state, regardless of the background toggle.
    local alphaFrames = {}
    for i = 2, 12 do
        local btn = _G["ActionButton" .. i]
        if btn then table.insert(alphaFrames, btn) end
    end

    -- Decorative background art (gryphons, NineSlice border, loose textures) — Hide Main Bar
    -- Art pins all of it to 0 and skips the fade; otherwise it fades with the rest of the bar.
    local backgroundFrames = {}
    if MainMenuBarLeftEndCap then table.insert(backgroundFrames, MainMenuBarLeftEndCap) end
    if MainMenuBarRightEndCap then table.insert(backgroundFrames, MainMenuBarRightEndCap) end
    for _, region in ipairs(CollectMainBarLooseArtRegions(mainBarFrame)) do
        table.insert(backgroundFrames, region)
    end

    local buttonsCfg = addon.db and addon.db.profile and addon.db.profile.buttons
    if buttonsCfg and buttonsCfg.hide_main_bar_background then
        for _, f in ipairs(backgroundFrames) do f:SetAlpha(0) end
    else
        for _, f in ipairs(backgroundFrames) do table.insert(alphaFrames, f) end
    end

    -- Page-turn arrows/page number: only exist when buttons.pages.show is on, independent of the
    -- background toggle above — when shown, they fade with hover/combat like everything else.
    if ActionBarUpButton and ActionBarUpButton:IsShown() then table.insert(alphaFrames, ActionBarUpButton) end
    if ActionBarDownButton and ActionBarDownButton:IsShown() then table.insert(alphaFrames, ActionBarDownButton) end
    if MainMenuBarPageNumber and MainMenuBarPageNumber:IsShown() then table.insert(alphaFrames, MainMenuBarPageNumber) end

    -- Dividers live on DragonUI_MainActionBar, not DragonUI_MainActionBarArt, so they don't inherit its cascade — fade them
    -- explicitly or they're left behind, fully opaque, between buttons that have already faded out.
    if addon.MainBarDividers then
        for _, div in pairs(addon.MainBarDividers) do
            if div.top then table.insert(alphaFrames, div.top) end
            if div.mid then table.insert(alphaFrames, div.mid) end
            if div.bottom then table.insert(alphaFrames, div.bottom) end
        end
    end

    local hoverFrames = { mainBarFrame }
    for i = 1, 12 do
        local btn = _G["ActionButton" .. i]
        if btn then table.insert(hoverFrames, btn) end
    end
    -- Page-turn buttons aren't part of ActionButton1-12 — without this they'd stay clickable
    -- while faded out and invisible.
    if ActionBarUpButton and ActionBarUpButton:IsShown() then table.insert(hoverFrames, ActionBarUpButton) end
    if ActionBarDownButton and ActionBarDownButton:IsShown() then table.insert(hoverFrames, ActionBarDownButton) end

    -- Without its art the bar frame is an invisible rectangle eating world clicks; hover is polled, not moused.
    local artHidden = IsMainBarBackgroundHidden()
    addon.VisibilityFade.Register("main", mainAlphaAnchor, {
        frames = alphaFrames,
        hoverFrames = hoverFrames,
        clickThrough = true,
        noMouseFrame = artHidden and mainBarFrame or nil,
        onVisibilityChange = ReassertMainBarShown,
        dbTable = GetMainBarVisibilityDBTable,
    })
    if not InCombatLockdown() then
        mainBarFrame:EnableMouse(false)
    end
    addon.VisibilityFade.Update("main")
end

-- ============================================================================
-- SHARED VISIBILITY ENGINE — bottom_left, bottom_right, right, left, micro, bag
-- ============================================================================
-- All secondary bars, following the same addon.VisibilityFade pattern as the main bar above.

local MIGRATED_VISIBILITY_BARS = {
    -- bottom_left/right/right/left buttons are SecureActionButtonTemplate (protected EnableMouse,
    -- confirmed via ADDON_ACTION_BLOCKED elsewhere) — mouseSafeInCombat stays unset for those.
    { key = "bottom_left",  frame = function() return MultiBarBottomLeft end,  buttonPrefix = "MultiBarBottomLeftButton",  secondary = true },
    { key = "bottom_right", frame = function() return MultiBarBottomRight end, buttonPrefix = "MultiBarBottomRightButton", secondary = true },
    { key = "right",        frame = function() return MultiBarRight end,       buttonPrefix = "MultiBarRightButton",       secondary = true },
    { key = "left",         frame = function() return MultiBarLeft end,        buttonPrefix = "MultiBarLeftButton",        secondary = true },
    -- Micro menu and bag buttons just open panels — not secure, so EnableMouse can react live in combat.
    { key = "micro", frame = function() return _G.DragonUI_MicroButtonBar end, buttonNames = MICROMENU_BUTTON_NAMES, mouseSafeInCombat = true },
    -- MainMenuBarBackpackButton and KeyRingButton aren't children of DragonUI_BagButtonBar, so their alpha
    -- doesn't cascade from it — fade them explicitly or only the small bag slots ever fade.
    {
        key = "bag", frame = function() return _G.DragonUI_BagButtonBar end, buttonNames = BAG_BUTTON_NAMES,
        mouseSafeInCombat = true,
        extraAlphaFrames = function()
            local frames = {}
            if MainMenuBarBackpackButton then table.insert(frames, MainMenuBarBackpackButton) end
            if KeyRingButton then table.insert(frames, KeyRingButton) end
            if _G.DragonUI_BagsToggle then table.insert(frames, _G.DragonUI_BagsToggle) end
            return frames
        end,
        -- Collapsed bag slots sit stacked under the main backpack button — fading both at once
        -- made it translucent enough mid-fade to reveal them, so snap instead of animating.
        onVisibilityChange = function(shouldShow)
            if addon.RefreshCollapsedSecondaryBagsVisibility then
                addon.RefreshCollapsedSecondaryBagsVisibility(shouldShow)
            end
        end,
        -- Snap the secondary slots invisible at the same moment the main button starts fading,
        -- not after — otherwise they'd stay fully opaque underneath while main fades over them.
        immediateHideCallback = true,
    },
}

local function GetMigratedBarFadePrefix(barKey)
    if barKey == "micro" then return "micro_visibility_" end
    if barKey == "bag" then return "bag_visibility_" end
    return "visibility_"
end

-- Proxies actionbars.<key>_<field> into the field names addon.VisibilityFade expects. Returns nil
-- while a secondary bar is disabled, so VF.Update no-ops and leaves it exactly as already hidden.
local function GetMigratedBarDBTable(barKey, isSecondary)
    return function()
        local ab = addon.db and addon.db.profile and addon.db.profile.actionbars
        if not ab then return nil end
        if isSecondary and not IsSecondaryBarEnabled(ab, barKey) then
            return nil
        end
        local fadePrefix = GetMigratedBarFadePrefix(barKey)
        return {
            always_hidden = ab[barKey .. "_always_hidden"],
            show_on_hover = ab[barKey .. "_show_on_hover"],
            show_in_combat = ab[barKey .. "_show_in_combat"],
            hide_in_combat = ab[barKey .. "_hide_in_combat"],
            visibility_logic = ab[barKey .. "_visibility_logic"],
            visibility_shown_alpha = ab[fadePrefix .. "shown_alpha"],
            visibility_hidden_alpha = ab[fadePrefix .. "hidden_alpha"],
            visibility_fade_in_duration = ab[fadePrefix .. "fade_in_duration"],
            visibility_fade_out_duration = ab[fadePrefix .. "fade_out_duration"],
            visibility_fade_out_delay = ab[fadePrefix .. "fade_out_delay"],
        }
    end
end

local function SyncMigratedBarVisibility(bar)
    local frame = bar.frame()
    if not frame or not addon.VisibilityFade then return end

    if bar.secondary then
        local config = addon.db and addon.db.profile and addon.db.profile.actionbars
        if config then
            local enabled = IsSecondaryBarEnabled(config, bar.key)
            -- Only touch these when enabled/disabled actually flips — SetSecondaryBarContainerVisibility
            -- forces alpha to 1 first, which flashed every bar visible for a moment on any settings change.
            if enabled ~= bar.lastEnabled then
                SetSecondaryBarContainerVisibility(bar.key, enabled)
                SetSecondaryBarButtonsMouseEnabled(bar.key, enabled)
                -- SetSecondaryBarContainerVisibility only touches the DragonUI wrapper, not the raw
                -- Blizzard frame — without this it never hides/shows via WoW's native Interface Options.
                if not InCombatLockdown() then
                    if enabled then
                        frame:Show()
                        if frame.EnableMouse then frame:EnableMouse(true) end
                    else
                        if frame.EnableMouse then frame:EnableMouse(false) end
                        frame:SetAlpha(0)
                        frame:Hide()
                    end
                end
                bar.lastEnabled = enabled
            end
        end
    end

    local hoverFrames = { frame }
    if bar.buttonPrefix then
        for i = 1, 12 do
            local btn = _G[bar.buttonPrefix .. i]
            if btn then table.insert(hoverFrames, btn) end
        end
    elseif bar.buttonNames then
        for _, name in ipairs(bar.buttonNames) do
            local btn = _G[name]
            if btn then table.insert(hoverFrames, btn) end
        end
    end

    addon.VisibilityFade.Register(bar.key, frame, {
        hoverFrames = hoverFrames,
        frames = bar.extraAlphaFrames and bar.extraAlphaFrames(),
        clickThrough = true,
        mouseSafeInCombat = bar.mouseSafeInCombat,
        onVisibilityChange = bar.onVisibilityChange,
        immediateHideCallback = bar.immediateHideCallback,
        dbTable = GetMigratedBarDBTable(bar.key, bar.secondary),
    })
    addon.VisibilityFade.Update(bar.key)
end

local function InitializeMigratedActionBarVisibility()
    for _, bar in ipairs(MIGRATED_VISIBILITY_BARS) do
        SyncMigratedBarVisibility(bar)
    end
end

-- Refresh all bars (called from options or after profile change)
function addon.RefreshActionBarVisibility()
    if InCombatLockdown() then return end
    -- Skip during vehicle — vehicle module handles bar visibility
    if UnitHasVehicleUI and UnitHasVehicleUI("player") then return end

    SyncMainBarVisibility()

    for _, bar in ipairs(MIGRATED_VISIBILITY_BARS) do
        SyncMigratedBarVisibility(bar)
    end
    -- The vehicle drivers own Show/Hide of these bars, so they must learn which ones are turned off.
    if addon.RefreshSecondaryBarDrivers then
        addon.RefreshSecondaryBarDrivers()
    end
end

-- Initialize the main bar's visibility system (called once after all bars exist)
local function InitializeActionBarVisibility()
    if not addon.MainBar then return end

    SyncMainBarVisibility()

    -- Hook Blizzard MultiActionBar_Update to restore our visibility after it re-shows bars
    -- BUT skip during vehicle UI — the vehicle module handles visibility in that case.
    if MultiActionBar_Update then
        hooksecurefunc("MultiActionBar_Update", function()
            -- Never interfere while in a vehicle — vehicle module manages bar hiding
            if UnitHasVehicleUI and UnitHasVehicleUI("player") then return end
            if addon.core and addon.core.ScheduleTimer then
                addon.core:ScheduleTimer(function()
                    if UnitHasVehicleUI and UnitHasVehicleUI("player") then return end
                    if addon.RefreshActionBarVisibility then
                        addon.RefreshActionBarVisibility()
                    end
                end, 0.1)
            end
        end)
    end

    -- Initial visibility pass
    if addon.core and addon.core.ScheduleTimer then
        addon.core:ScheduleTimer(function()
            addon.RefreshActionBarVisibility()
        end, 1)
    end
end

-- ============================================================================
-- INITIALIZATION CONTROL
-- ============================================================================

-- Event frame to handle initialization
local initFrame = CreateFrame("Frame")
initFrame:RegisterEvent("ADDON_LOADED")
initFrame:RegisterEvent("PLAYER_LOGIN")
initFrame:SetScript("OnEvent", function(self, event, addonName)
    if event == "ADDON_LOADED" and addonName == "DragonUI" then
        -- Only initialize if enabled
        InitializeMainbars()
        self:UnregisterEvent("ADDON_LOADED")
    elseif event == "PLAYER_LOGIN" then
        -- Backup check
        InitializeMainbars()
        -- Initialize visibility system after all bars are created
        InitializeActionBarVisibility()
        InitializeMigratedActionBarVisibility()
        self:UnregisterEvent("PLAYER_LOGIN")
    end
end)

-- Global UpdateGryphonStyle function (accessible from RefreshMainbarsSystem)
function addon.UpdateGryphonStyle()
    if not MainMenuBarLeftEndCap or not MainMenuBarRightEndCap then
        return
    end

    local db_style = addon.db and addon.db.profile and addon.db.profile.style
    if not db_style then
        db_style = config.style
    end

    local faction = UnitFactionGroup('player')

    local scale = db_style.gryphonScale or 1
    local offsetX = db_style.gryphonOffsetX or 0
    local offsetY = db_style.gryphonOffsetY or 0

    -- Endcaps are Textures, not Frames: no SetScale. Resize relative to the atlas's native
    -- size (fixed by SetAtlasTexture right before this runs) so repeated calls don't compound.
    -- Left/right offsetX mirrors so a positive value pulls both gryphons inward symmetrically.
    local function ApplyEndCapTransform(baseLeftX, baseLeftY, baseRightX, baseRightY)
        MainMenuBarLeftEndCap:SetSinglePoint('BOTTOMLEFT', baseLeftX + offsetX, baseLeftY + offsetY)
        MainMenuBarRightEndCap:SetSinglePoint('BOTTOMRIGHT', baseRightX - offsetX, baseRightY + offsetY)
        local lw, lh = MainMenuBarLeftEndCap:GetWidth(), MainMenuBarLeftEndCap:GetHeight()
        local rw, rh = MainMenuBarRightEndCap:GetWidth(), MainMenuBarRightEndCap:GetHeight()
        MainMenuBarLeftEndCap:SetWidth(lw * scale)
        MainMenuBarLeftEndCap:SetHeight(lh * scale)
        MainMenuBarRightEndCap:SetWidth(rw * scale)
        MainMenuBarRightEndCap:SetHeight(rh * scale)
    end

    -- Art stem and base offsets (left X, left Y, right X, right Y); any other style shows no end caps.
    local endCapLooks = {
        old = { "gryphon", -85, -22, 84, -22 },
        new = { faction == "Alliance" and "gryphon-thick" or "wyvern-thick", retail = true },
        flying = { "gryphon-flying", -80, -21, 80, -21 },
        forever = { faction == "Alliance" and "gryphon-forever" or "wyvern-forever", forever = true },
    }
    local look = endCapLooks[db_style.gryphons]
    if look then
        local stem = "ui-hud-actionbar-" .. look[1]
        MainMenuBarLeftEndCap:SetAtlasTexture(stem .. "-left", true)
        MainMenuBarRightEndCap:SetAtlasTexture(stem .. "-right", true)
        if look.retail then
            -- Retail's EndCaps (+9,-22 / -8,-22 off its bar) sit 9 in, 6 in and 24 below its slot rings.
            local ringLeft, _, ringRight, ringBottom = SlotRingEdges()
            local capWidth = MainMenuBarLeftEndCap:GetWidth()
            ApplyEndCapTransform(ringLeft + 9 - capWidth, ringBottom - 24, ringRight - 6 + capWidth, ringBottom - 24)
        elseif look.forever then
            -- Forever's edit-mode layout (30 in, 5 up) at our 36/45 slot size: 24 inside the bar's ends, 4 above its middle.
            local ringLeft, ringTop, ringRight, ringBottom = SlotRingEdges()
            local capWidth, capHeight = MainMenuBarLeftEndCap:GetWidth(), MainMenuBarLeftEndCap:GetHeight()
            local barHeight = MainMenuBarLeftEndCap:GetParent():GetHeight()
            local capBottom = (ringBottom + barHeight + ringTop) / 2 + 4 - capHeight / 2
            ApplyEndCapTransform(ringLeft + 24 - capWidth, capBottom, ringRight - 22 + capWidth, capBottom)
        else
            ApplyEndCapTransform(look[2], look[3], look[4], look[5])
        end
    end
    for _, cap in ipairs({ MainMenuBarLeftEndCap, MainMenuBarRightEndCap }) do
        if look then
            cap:Show()
        else
            cap:Hide()
        end
    end

    -- Style refresh Shows endcaps; keep them invisible when background hide is on.
    local buttonsCfg = addon.db and addon.db.profile and addon.db.profile.buttons
    if buttonsCfg and buttonsCfg.hide_main_bar_background then
        MainMenuBarLeftEndCap:SetAlpha(0)
        MainMenuBarRightEndCap:SetAlpha(0)
    end
end

-- ============================================================================
-- BAR SIZE SYSTEM - Grid-based button layout
-- ============================================================================

-- Apply all bar button counts from database
function addon.ApplyAllBarButtonCounts()
    if InCombatLockdown() then return end

    local db = addon.db and addon.db.profile and addon.db.profile.mainbars
    if not db then return end

    -- Main bar: use grid layout from player sub-table
    local playerCfg = db.player or {}
    local mainColumns = playerCfg.columns or 12
    local mainCount = playerCfg.buttons_shown or 12
    local playerSpacing = GetBarSpacing(db, "player")
    -- Auto-compute rows from columns and buttons shown
    local mainRows = math.ceil(mainCount / mainColumns)

    local mainOrder = ResolveBarButtonOrder(playerCfg, "bottom_left", mainRows)

    -- Main bar uses ArrangeActionBarButtons for grid layout
    addon.ArrangeActionBarButtons("ActionButton",
        addon.MainBar, addon.MainBar,
        mainRows, mainColumns, mainCount,
        nil, nil, playerSpacing, mainOrder)

    -- Also apply same layout to BonusActionButtons (vehicle/shapeshift override bar)
    addon.ArrangeActionBarButtons("BonusActionButton",
        nil, addon.MainBar,
        mainRows, mainColumns, mainCount,
        nil, nil, playerSpacing, mainOrder)
    EnsureBonusButtonsClickThrough()

    -- Dividers on visual column boundaries (unchanged when button order changes).
    UpdateMainBarColumnDividers(mainColumns, mainRows, mainCount, mainOrder)

    -- Reposition gryphons to hug the resized main bar
    addon.UpdateGryphonStyle()

    -- NOTE: Container frames (editor overlays) are NOT resized here.
    -- Resizing containers shifts bars depending on their anchor point.
    -- Only DragonUI_MainActionBar (with NineSlice/gryphons) resizes via ArrangeActionBarButtons above.
    -- Containers keep their initial size set by CreateActionBarFrames / PositionActionBars.

    -- Bottom Left bar — use grid layout (no padding)
    -- Pass bar as parentFrame so it gets resized to match buttons.
    -- This ensures CENTER anchoring keeps buttons visually centered.
    local blCfg = db.bottom_left or {}
    local blCols = blCfg.columns or 12
    local blCount = blCfg.buttons_shown or 12
    local blRows = math.ceil(blCount / blCols)
    local blOrder = ResolveBarButtonOrder(blCfg, "bottom_left", blRows)
    if not MultiBarBottomLeft or MultiBarBottomLeft:IsShown() then
        addon.ArrangeActionBarButtons("MultiBarBottomLeftButton",
            MultiBarBottomLeft, MultiBarBottomLeft,
            blRows, blCols, blCount,
            0, 0, GetBarSpacing(db, "bottom_left"), blOrder)
    end

    -- Bottom Right bar — use grid layout (no padding)
    local brCfg = db.bottom_right or {}
    local brCols = brCfg.columns or 12
    local brCount = brCfg.buttons_shown or 12
    local brRows = math.ceil(brCount / brCols)
    local brOrder = ResolveBarButtonOrder(brCfg, "bottom_left", brRows)
    if not MultiBarBottomRight or MultiBarBottomRight:IsShown() then
        addon.ArrangeActionBarButtons("MultiBarBottomRightButton",
            MultiBarBottomRight, MultiBarBottomRight,
            brRows, brCols, brCount,
            0, 0, GetBarSpacing(db, "bottom_right"), brOrder)
    end

    -- Left/Right bars: grid layout via PositionSideBarButtons (respects columns + button order)
    if addon.PositionActionBars then
        addon.PositionActionBars()
    elseif addon.PositionActionBarsToContainers then
        addon.PositionActionBarsToContainers()
    end

    -- Keep overlay sizes in sync with current layout
    if addon.UpdateOverlaySizes then
        addon.UpdateOverlaySizes()
    end
end

-- Public API for options
function addon.RefreshMainbarsSystem()
    if not IsModuleEnabled() then
        addon:ShouldDeferModuleDisable("mainbars", MainbarsModule)
        return
    end

    -- CRITICAL: Don't touch protected frames during combat
    if InCombatLockdown() then
        -- Only update safe things (not frames)
        addon.UpdateGryphonStyle()
        if addon.MainMenuBarMixin and addon.MainMenuBarMixin.update_main_bar_background then
            addon.MainMenuBarMixin:update_main_bar_background()
        end
        return
    end

    -- Apply scales to all action bars (ONLY OUTSIDE COMBAT)
    local db = addon.db and addon.db.profile and addon.db.profile.mainbars
    if not db then
        return
    end

    -- Apply main bar scale
    if addon.MainBar and db.scale_actionbar then
        addon.MainBar:SetScale(db.scale_actionbar)
    end

    -- Apply scales to other bars
    if MultiBarRight and db.scale_rightbar then
        MultiBarRight:SetScale(db.scale_rightbar)
    end

    if MultiBarLeft and db.scale_leftbar then
        MultiBarLeft:SetScale(db.scale_leftbar)
    end

    if MultiBarBottomLeft and db.scale_bottomleft then
        MultiBarBottomLeft:SetScale(db.scale_bottomleft)
    end

    if MultiBarBottomRight and db.scale_bottomright then
        MultiBarBottomRight:SetScale(db.scale_bottomright)
    end

    -- Update gryphon style and background
    addon.UpdateGryphonStyle()
    if addon.MainMenuBarMixin and addon.MainMenuBarMixin.update_main_bar_background then
        addon.MainMenuBarMixin:update_main_bar_background()
    end

    -- Update widget positions if available
    if addon.ActionBarFrames and addon.ApplyActionBarPositions then
        addon.ApplyActionBarPositions()
        if addon.PositionActionBarsToContainers then
            addon.PositionActionBarsToContainers()
        end
    end

    -- Apply bar button counts (show/hide buttons)
    -- This also calls PositionActionBars() at the end for left/right bar orientation
    addon.ApplyAllBarButtonCounts()

    -- Refresh XP/Rep bars (style, sizing, positioning)
    if addon.RefreshXpRepBars then
        addon.RefreshXpRepBars()
    end

    SyncMainBarPageCondition()
end

-- Alias for compatibility
addon.RefreshMainbars = addon.RefreshMainbarsSystem

-- The grid goes first: arranging the bar reads each slot's showgrid. Stance and pet sit by the art too.
function addon.RefreshMainBarArt()
    if not IsModuleEnabled() then return end
    if InCombatLockdown() then
        addon.CombatQueue:Add("mainbars_art", addon.RefreshMainBarArt)
        return
    end
    if addon.RefreshButtonGrid then addon.RefreshButtonGrid() end
    addon.RefreshMainbars()
    NotifyDualBarOffsetChanged()
end
