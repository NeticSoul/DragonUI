-- Copyright (c) 2026 NeticSoul. Licensed under the MIT License; see LICENSE.

local addon = select(2, ...)

-- Blizzard drops state events on empty slots without unchecking or stopping attack flash,
-- so a paged-out cast stays lit and a shapeshifted-out auto-attack keeps flashing red forever.
local function GetFlashTexture(button)
    if button.Flash then
        return button.Flash
    end
    local name = button.GetName and button:GetName()
    return name and _G[name .. "Flash"] or nil
end

local function StopButtonFlash(button)
    local flash = GetFlashTexture(button)
    if button.flashing == 1 or (flash and flash:IsShown()) then
        if type(ActionButton_StopFlash) == "function" then
            ActionButton_StopFlash(button)
        end
        button.flashing = 0
        if flash and flash:IsShown() then
            flash:Hide()
        end
    end
end

local function ShouldButtonFlash(action)
    if not action or not HasAction(action) then
        return false
    end
    return (IsAttackAction(action) and IsCurrentAction(action)) or IsAutoRepeatAction(action) or false
end

local function SyncButtonFlash(button)
    if not button then return end
    if not ShouldButtonFlash(button.action) then
        StopButtonFlash(button)
    end
end

hooksecurefunc("ActionButton_Update", function(button)
    if not button then return end
    local action = button.action
    if action and not HasAction(action) then
        button:SetChecked(0)
    end
    SyncButtonFlash(button)
end)

local flashCleanup = CreateFrame("Frame")
flashCleanup:RegisterEvent("PLAYER_LEAVE_COMBAT")
flashCleanup:RegisterEvent("PLAYER_REGEN_ENABLED")
flashCleanup:RegisterEvent("UPDATE_BONUS_ACTIONBAR")
flashCleanup:RegisterEvent("ACTIONBAR_PAGE_CHANGED")
flashCleanup:SetScript("OnEvent", function()
    if addon.buttons_iterator then
        for button in addon.buttons_iterator() do
            SyncButtonFlash(button)
        end
    else
        for i = 1, NUM_ACTIONBAR_BUTTONS or 12 do
            SyncButtonFlash(_G["ActionButton" .. i])
        end
    end
end)
