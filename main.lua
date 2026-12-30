local api = require("api")
local michaelClientLib = require("buff_dementia/michael_client")

local SettingsFile = require("buff_dementia/settings_file")

local buff_dementia = {
    name = "Buff Dementia",
    author = "Iridiscent",
    version = "2.4.0",
    desc = "Configurable buff bar"
}

-- Defaults. These keys define what a *profile* holds; the root settings table
-- doubles as the shared profile, so this list must not contain per_character
-- or characters (those live only at the root).
local DEFAULT_SETTINGS = {
    x = 300,
    y = 300,
    icon_size = 36,
    icon_spacing = 2,
    font_size = 11,
    buffs_per_row = 0,
    tracked_icons = {
        { icon_id = 7689, buff_ids = {7689, 7687}, name = "" },
    }
}

local settingsFile = SettingsFile.New("buff_dementia", "Buff Dementia")

-- Bar state
local settingsRoot      -- persisted table: shared profile + per_character + characters
local settings          -- active profile (settingsRoot, or settingsRoot.characters[key])
local characterKey      -- lowercase character name, nil until the player unit resolves
local barWindow
local iconSlots = {}        -- pool: slots past the last tracked group stay hidden
local INACTIVE_ALPHA = 0.3
local updateTimer = 0
local UPDATE_INTERVAL = 200
local nameTimer = 0
local NAME_INTERVAL = 1000
local PIN_SETTLE_MS = 5000
local pinLeft = nil         -- ms the bar is still being pinned, nil = not pinned
local activeBuffs = {}

-- Config state
local settingsWindow
local configGroups = {}
local currentGroupIndex = 1
local suppressNameChange = false
local allBuffs = nil        -- buffs offered in the list, by name; nil until the window opens
local allBuffsById = {}     -- debuffs included, for ids that are tracked already
local ddsData = {}
local filteredBuffs = {}
local buffScrollList
local perRowEditBox
local searchEditBox
local groupDropdown
local groupNameEditBox
local showOnlyMissCB
local perCharCB
local suppressPerCharChange = false
local RefreshConfigUI   -- defined with the config window, needed earlier by OnUpdate
local categoryDropdown
local filteredCountLabel
local pageSize = 50
local buffScrollListWidth = 605

-- Category filter
local CATEGORY_ALL = 1
local CATEGORY_SELECTED = 2
local categories = {"All buffs", "Selected buffs"}
local currentCategory = CATEGORY_ALL

------------------------------------------------------------------------
-- Helpers
------------------------------------------------------------------------

local function FormatTime(timeLeft)
    if timeLeft > 5940000 then
        return string.format("%dh", math.floor(timeLeft / 3600000))
    elseif timeLeft > 60000 then
        return string.format("%dm", math.floor(timeLeft / 60000))
    elseif timeLeft >= 10000 then
        return string.format("%ds", math.floor(timeLeft / 1000))
    else
        return string.format("%.1f", timeLeft / 1000)
    end
end

local function GetBuffIconPath(buffId)
    local path = ddsData[buffId]
    if path then return "game/ui/icon/" .. path end
    return nil
end

local function DeepCopyValue(value)
    if type(value) ~= "table" then return value end
    local copy = {}
    for k, v in pairs(value) do
        copy[k] = DeepCopyValue(v)
    end
    return copy
end

-- Fill in any missing profile keys. Copies defaults so profiles never share a
-- table reference with DEFAULT_SETTINGS.
local function ApplyDefaults(profile)
    for k, v in pairs(DEFAULT_SETTINGS) do
        if profile[k] == nil then
            profile[k] = DeepCopyValue(v)
        end
    end
    return profile
end

-- Extract only the profile keys from a source table, so seeding a character
-- profile from the root never drags per_character/characters along with it.
local function CopyProfile(source)
    local copy = {}
    if type(source) == "table" then
        for k in pairs(DEFAULT_SETTINGS) do
            if source[k] ~= nil then
                copy[k] = DeepCopyValue(source[k])
            end
        end
    end
    return ApplyDefaults(copy)
end

-- The player unit is not always available when the addon loads, and
-- GetUnitInfoById is blocked on current clients, so try the cheap token-based
-- getter first and guard every call. Returns nil while the name is unknown.
local function ResolvePlayerName()
    local ok, name = pcall(function() return api.Unit:UnitName("player") end)
    if ok and type(name) == "string" and name ~= "" then return name end

    local okId, playerId = pcall(function() return api.Unit:GetUnitId("player") end)
    if not okId or not playerId then return nil end

    local okById, byId = pcall(function() return api.Unit:GetUnitNameById(playerId) end)
    if okById and type(byId) == "string" and byId ~= "" then return byId end

    local okInfo, info = pcall(function() return api.Unit:GetUnitInfoById(playerId) end)
    if okInfo and type(info) == "table" and type(info.name) == "string" and info.name ~= "" then
        return info.name
    end

    return nil
end

-- Ids come out as numbers whatever they were saved as
local function DeepCopyGroups(source)
    local copy = {}
    if not source then return copy end
    for _, entry in ipairs(source) do
        local group = {
            icon_id = tonumber(entry.icon_id) or 0,
            buff_ids = {},
            name = entry.name or "",
            show_only_miss = entry.show_only_miss or false
        }
        if entry.buff_ids then
            for _, bid in ipairs(entry.buff_ids) do
                table.insert(group.buff_ids, tonumber(bid) or 0)
            end
        end
        table.insert(copy, group)
    end
    return copy
end

------------------------------------------------------------------------
-- Bar UI
------------------------------------------------------------------------

local function GetTooltipIconPath(buffId)
    if not buffId or buffId <= 0 then return nil end
    local tooltip = api.Ability:GetBuffTooltip(buffId)
    return tooltip and tooltip.path or nil
end

local function PlaceBar()
    barWindow:RemoveAllAnchors()
    barWindow:AddAnchor("TOPLEFT", "UIParent", settings.x, settings.y)
end

local function CreateSlot(index)
    local icon = CreateItemIconButton("btwIcon" .. index, barWindow)
    F_SLOT.ApplySlotSkin(icon, icon.back, SLOT_STYLE.BUFF)
    icon:Clickable(false)

    local timeLabel = barWindow:CreateChildWidget("label", "btwTime" .. index, 0, true)
    timeLabel:AddAnchor("CENTER", icon, "CENTER", 0, 0)
    timeLabel.style:SetAlign(ALIGN.CENTER)
    timeLabel.style:SetShadow(true)
    timeLabel.style:SetOutline(true)
    timeLabel.style:SetColor(1, 1, 1, 1)

    return { icon = icon, timeLabel = timeLabel }
end

-- Lays the bar out for the active profile. Widgets are never destroyed by the
-- client, so slots are reused instead of created again.
local function BuildBar()
    local tracked = settings.tracked_icons or {}
    local count = #tracked
    for i = count + 1, #iconSlots do
        iconSlots[i].icon:Show(false)
        iconSlots[i].timeLabel:Show(false)
    end
    if count == 0 then
        barWindow:Show(false)
        return
    end

    local iconSize = settings.icon_size
    local spacing = settings.icon_spacing
    local perRow = settings.buffs_per_row or 0
    if perRow <= 0 then perRow = count end

    for i = 1, count do
        local slot = iconSlots[i]
        if not slot then
            slot = CreateSlot(i)
            iconSlots[i] = slot
        end

        local col = (i - 1) % perRow
        local row = math.floor((i - 1) / perRow)
        slot.icon:SetExtent(iconSize, iconSize)
        slot.icon:RemoveAllAnchors()
        slot.icon:AddAnchor("TOPLEFT", barWindow, col * (iconSize + spacing), row * (iconSize + spacing))

        slot.cachedPath = GetTooltipIconPath(tracked[i].icon_id)
        -- No path draws the empty slot
        F_SLOT.SetIconBackGround(slot.icon, slot.cachedPath)
        slot.icon:SetAlpha(INACTIVE_ALPHA)
        slot.icon:Show(true)

        slot.timeLabel.style:SetFontSize(settings.font_size)
        slot.timeLabel:SetText("")
        slot.timeLabel:Show(false)
    end

    local cols = math.min(count, perRow)
    local rows = math.ceil(count / perRow)
    local barWidth = iconSize * cols + spacing * (cols - 1)
    local barHeight = iconSize * rows + spacing * (rows - 1)
    barWindow:SetExtent(barWidth, barHeight)
    barWindow:Show(true)
end

------------------------------------------------------------------------
-- Profile selection
------------------------------------------------------------------------

-- Which table the bar should be reading right now. Falls back to the root
-- (shared) profile whenever per-character mode is off or the name is still
-- unknown, so the bar is never left without settings.
local function ResolveActiveProfile()
    if not settingsRoot then return settings end
    if not settingsRoot.per_character or not characterKey then return settingsRoot end

    if type(settingsRoot.characters) ~= "table" then
        settingsRoot.characters = {}
    end

    local profile = settingsRoot.characters[characterKey]
    if type(profile) ~= "table" then
        -- First time we see this character: seed from whatever is active now so
        -- the bar looks identical before and after the switch.
        profile = CopyProfile(settings or settingsRoot)
        settingsRoot.characters[characterKey] = profile
    else
        ApplyDefaults(profile)
    end
    return profile
end

-- Point `settings` at the right profile and refresh the bar if it changed.
-- Returns true when a switch actually happened.
local function BindProfile(force)
    local target = ResolveActiveProfile()
    if not target then return false end
    if target == settings and not force then return false end

    settings = ApplyDefaults(target)
    PlaceBar()
    BuildBar()
    updateTimer = UPDATE_INTERVAL -- force an immediate buff check next frame
    return true
end

------------------------------------------------------------------------
-- Per-frame update
------------------------------------------------------------------------

-- With UI scaling on, an anchor set while the client is still loading lands
-- elsewhere and stays there, so it is set again every frame until the world has
-- been live for PIN_SETTLE_MS. Dragging the bar ends the pinning.
local function PinBar(dt)
    PlaceBar()
    -- The player has a screen position only once the world is loaded
    local x = api.Unit:GetUnitScreenPosition("player")
    if type(x) == "number" and x == x and math.abs(x) < math.huge then
        pinLeft = pinLeft - dt
        if pinLeft <= 0 then pinLeft = nil end
    end
end

local function OnUpdate(dt)
    if not barWindow then return end
    settingsFile:Tick(dt)
    if pinLeft then PinBar(dt) end

    updateTimer = updateTimer + dt
    nameTimer = nameTimer + dt
    if updateTimer < UPDATE_INTERVAL then return end
    updateTimer = 0

    -- The character name is usually not readable at load time, so keep trying
    -- once a second until it resolves, then switch to that character's profile.
    if settingsRoot.per_character and not characterKey and nameTimer >= NAME_INTERVAL then
        nameTimer = 0
        local name = ResolvePlayerName()
        if name then
            characterKey = string.lower(name)
            if BindProfile(false) and settingsWindow then
                -- The config window holds a snapshot of the profile that was
                -- active when it opened. Re-snapshot it, or the next edit would
                -- write the shared profile's groups into this character's.
                RefreshConfigUI()
            end
            settingsFile:RequestSave()
        end
    end

    local tracked = settings.tracked_icons
    if not tracked or #tracked == 0 then return end

    -- Mark all entries as stale, then update in-place to avoid table churn
    for _, v in pairs(activeBuffs) do v.timeLeft = -1 end
    local buffCount = api.Unit:UnitBuffCount("player") or 0
    for i = 1, buffCount do
        local buff = api.Unit:UnitBuff("player", i)
        if buff and buff.buff_id then
            local id = math.floor(tonumber(buff.buff_id) or 0)
            local t = buff.timeLeft or 0
            if buff.timeUnit == "sec" then t = t * 1000 end
            local existing = activeBuffs[id]
            if existing == nil then
                activeBuffs[id] = { timeLeft = t, path = buff.path }
            elseif existing.timeLeft == -1 or t < existing.timeLeft then
                existing.timeLeft = t
                existing.path = buff.path
            end
        end
    end
    -- Remove stale entries (buff no longer active)
    for k, v in pairs(activeBuffs) do
        if v.timeLeft == -1 then activeBuffs[k] = nil end
    end

    for i = 1, #tracked do
        local entry = tracked[i]
        local slot = iconSlots[i]
        if not slot then break end

        local lowestTime = nil
        local matchedPath = nil
        if entry.buff_ids then
            for _, bid in ipairs(entry.buff_ids) do
                local info = activeBuffs[bid]
                if info then
                    if lowestTime == nil or info.timeLeft < lowestTime then
                        lowestTime = info.timeLeft
                        matchedPath = info.path
                    end
                end
            end
        end

        if matchedPath and matchedPath ~= slot.cachedPath then
            slot.cachedPath = matchedPath
            F_SLOT.SetIconBackGround(slot.icon, matchedPath)
        end

        if entry.show_only_miss then
            slot.icon:SetAlpha(lowestTime and 0 or INACTIVE_ALPHA)
            slot.timeLabel:SetText("")
            slot.timeLabel:Show(false)
        elseif lowestTime then
            slot.icon:SetAlpha(1)
            slot.timeLabel:SetAlpha(1)
            if lowestTime > 0 then
                slot.timeLabel:SetText(FormatTime(lowestTime))
                slot.timeLabel:Show(true)
            else
                slot.timeLabel:SetText("")
                slot.timeLabel:Show(false)
            end
        else
            slot.icon:SetAlpha(INACTIVE_ALPHA)
            slot.timeLabel:SetText("")
            slot.timeLabel:Show(false)
        end
    end
end

------------------------------------------------------------------------
-- Config: buff data
------------------------------------------------------------------------

-- Loaded when the config window first opens: the bar works without the names
local function InitBuffData()
    local staticBuffList = require("buff_dementia/static_buff_list")
    ddsData = staticBuffList.ddsData
    allBuffs = {}
    allBuffsById = {}
    for _, buff in ipairs(staticBuffList.ALL_BUFFS) do
        buff.lowerName = string.lower(buff.name)
        allBuffsById[buff.id] = buff
        -- The bar reads buffs only, so a debuff would never light up
        if staticBuffList.category[buff.id] ~= "Debuff" then
            table.insert(allBuffs, buff)
        end
    end
    table.sort(allBuffs, function(a, b)
        if a.lowerName ~= b.lowerName then return a.lowerName < b.lowerName end
        return a.id < b.id
    end)
end

local function IsBuffInCurrentGroup(buffId)
    local group = configGroups[currentGroupIndex]
    if not group then return false end
    for _, bid in ipairs(group.buff_ids) do
        if bid == buffId then return true end
    end
    return false
end

local function IsBuffIconForCurrentGroup(buffId)
    local group = configGroups[currentGroupIndex]
    if not group then return false end
    return group.icon_id == buffId
end

local function ToggleBuffInCurrentGroup(buffId)
    local group = configGroups[currentGroupIndex]
    if not group then return end
    for i, bid in ipairs(group.buff_ids) do
        if bid == buffId then
            table.remove(group.buff_ids, i)
            if group.icon_id == buffId then
                group.icon_id = group.buff_ids[1] or 0
            end
            return
        end
    end
    table.insert(group.buff_ids, buffId)
    if not group.icon_id or group.icon_id == 0 then
        group.icon_id = buffId
    end
end

local function SetIconForCurrentGroup(buffId)
    local group = configGroups[currentGroupIndex]
    if not group then return end
    group.icon_id = buffId
    for _, bid in ipairs(group.buff_ids) do
        if bid == buffId then return end
    end
    table.insert(group.buff_ids, buffId)
end

local function SaveConfig(skipRebuild)
    settings.tracked_icons = DeepCopyGroups(configGroups)
    settingsFile:RequestSave()
    if not skipRebuild then
        BuildBar()
        updateTimer = UPDATE_INTERVAL -- force immediate buff check on next frame
    end
end

local CommitChange

------------------------------------------------------------------------
-- Config: scroll list callbacks
------------------------------------------------------------------------

-- Forward declarations
local FillBuffList
local UpdateGroupDropdown
local CreateConfigWindow

local function DataSetFunc(subItem, data, setValue)
    subItem.subItemIcon:Show(setValue)
    subItem.checkmarkIcon:Show(setValue)
    if not setValue then
        -- A row past the end of the list
        subItem.buffId = nil
        subItem.textbox:SetText("")
        subItem.iconBorder:Show(false)
        return
    end

    if subItem.buffId ~= data.id then
        subItem.buffId = data.id
        subItem.textbox:SetText(string.format("%s |cFFFFE4B5[%d]|r", data.name, data.id))
        F_SLOT.SetIconBackGround(subItem.subItemIcon, GetBuffIconPath(data.id) or GetTooltipIconPath(data.id))
    end

    -- Checkmark: tracked in current group?
    if IsBuffInCurrentGroup(data.id) then
        subItem.checkmarkIcon:SetCoords(852, 49, 15, 15)
    else
        subItem.checkmarkIcon:SetCoords(832, 49, 15, 15)
    end

    -- "IC" marker: is this the display icon?
    subItem.iconBorder:Show(IsBuffIconForCurrentGroup(data.id))
end

local function LayoutSetFunc(frame, rowIndex, colIndex, subItem)
    local rowHeight = 45
    subItem:SetExtent(buffScrollListWidth - 50, rowHeight)

    -- Row background
    local background = subItem:CreateImageDrawable(TEXTURE_PATH.HUD, "background")
    background:SetCoords(453, 145, 230, 23)
    background:AddAnchor("TOPLEFT", subItem, 0, 2)
    background:AddAnchor("BOTTOMRIGHT", subItem, 0, -2)

    -- Buff icon button
    local iconSize = 28
    local subItemIcon = CreateItemIconButton("btwCfgIcon", subItem)
    subItemIcon:SetExtent(iconSize, iconSize)
    subItemIcon:Show(true)
    F_SLOT.ApplySlotSkin(subItemIcon, subItemIcon.back, SLOT_STYLE.BUFF)
    subItemIcon:AddAnchor("LEFT", subItem, 5, 0)
    subItem.subItemIcon = subItemIcon

    -- Icon marker (small gold indicator at top-left corner when buff is the display icon)
    local iconMarker = subItem:CreateChildWidget("label", "iconMarker", 0, true)
    iconMarker:SetExtent(14, 14)
    iconMarker:AddAnchor("BOTTOMRIGHT", subItemIcon, "BOTTOMRIGHT", 2, 2)
    iconMarker.style:SetFontSize(12)
    iconMarker.style:SetColor(1, 0.84, 0, 1)
    iconMarker.style:SetShadow(true)
    iconMarker.style:SetOutline(true)
    iconMarker.style:SetAlign(ALIGN.CENTER)
    iconMarker:SetText("IC")
    iconMarker:Show(false)
    subItem.iconBorder = iconMarker

    -- Click icon to set as display icon for current group
    function subItemIcon:OnClick()
        local buffId = subItem.buffId
        if buffId and configGroups[currentGroupIndex] then
            SetIconForCurrentGroup(buffId)
            CommitChange()
        end
    end
    subItemIcon:SetHandler("OnClick", subItemIcon.OnClick)

    -- Name textbox
    local nameTextbox = subItem:CreateChildWidget("textbox", "nameTextbox", 0, true)
    nameTextbox:AddAnchor("LEFT", subItemIcon, "RIGHT", 5, 0)
    nameTextbox:AddAnchor("RIGHT", subItem, -35, 0)
    nameTextbox.style:SetAlign(ALIGN.LEFT)
    nameTextbox.style:SetFontSize(13)
    ApplyTextColor(nameTextbox, FONT_COLOR.WHITE)
    subItem.textbox = nameTextbox

    -- Checkmark indicator (right side)
    local checkmarkIcon = subItem:CreateImageDrawable(TEXTURE_PATH.HUD, "overlay")
    checkmarkIcon:SetExtent(18, 18)
    checkmarkIcon:AddAnchor("RIGHT", subItem, -8, 0)
    checkmarkIcon:Show(true)
    subItem.checkmarkIcon = checkmarkIcon

    -- Click overlay for toggling buff in current group
    local clickOverlay = subItem:CreateChildWidget("button", "clickOverlay", 0, true)
    clickOverlay:AddAnchor("TOPLEFT", subItem, 40, 0)
    clickOverlay:AddAnchor("BOTTOMRIGHT", subItem, 0, 0)

    function clickOverlay:OnClick()
        local buffId = subItem.buffId
        if buffId and configGroups[currentGroupIndex] then
            ToggleBuffInCurrentGroup(buffId)
            CommitChange()
        end
    end
    clickOverlay:SetHandler("OnClick", clickOverlay.OnClick)
end

------------------------------------------------------------------------
-- Config: fill list with filtered buffs
------------------------------------------------------------------------

-- Buffs of the current group, in the order they were added
local function GetGroupBuffs()
    local result = {}
    local group = configGroups[currentGroupIndex]
    for _, bid in ipairs(group and group.buff_ids or {}) do
        local buff = allBuffsById[bid]
        if not buff then
            local name = string.format("Buff #%d", bid)
            buff = { id = bid, name = name, lowerName = string.lower(name) }
        end
        table.insert(result, buff)
    end
    return result
end

-- Best match first: the exact name, then names starting with the text, then
-- names containing it, shorter ones first.
local function SearchBuffs(source, searchText)
    local result = {}
    local score = {}
    for _, buff in ipairs(source) do
        local name = buff.lowerName
        local from = string.find(name, searchText, 1, true)
        if from then
            if name == searchText then
                score[buff] = 1000
            elseif from == 1 then
                score[buff] = 500
            else
                score[buff] = 200 - string.len(name)
            end
            table.insert(result, buff)
        end
    end
    table.sort(result, function(a, b)
        if score[a] ~= score[b] then return score[a] > score[b] end
        if a.lowerName ~= b.lowerName then return a.lowerName < b.lowerName end
        return a.id < b.id
    end)
    return result
end

FillBuffList = function(pageIndex)
    if not buffScrollList then return end

    local source = currentCategory == CATEGORY_SELECTED and GetGroupBuffs() or allBuffs
    local searchText = string.lower(searchEditBox:GetText() or "")
    filteredBuffs = searchText == "" and source or SearchBuffs(source, searchText)

    -- The page control must not call back: that would fill the list again
    local total = #filteredBuffs
    local pageControl = buffScrollList.pageControl
    buffScrollList.perPageItemCount = pageSize
    pageControl:SetPageByItemCount(total, pageSize, false)
    pageControl:SetCurrentPage(pageIndex, false)
    local first = (pageControl:GetCurrentPageIndex() - 1) * pageSize + 1
    local last = math.min(first + pageSize - 1, total)

    if total > pageSize then
        filteredCountLabel:SetText(string.format("Displayed: %d-%d / %d", first, last, total))
    else
        filteredCountLabel:SetText(string.format("Displayed: %d", total))
    end

    -- InsertRowData leaves the drawing to UpdateView; InsertData redraws the
    -- visible rows for every row it adds
    buffScrollList:DeleteAllDatas()
    for i = first, last do
        buffScrollList:InsertRowData(i, 1, filteredBuffs[i])
    end
    buffScrollList:UpdateView()
end

------------------------------------------------------------------------
-- Config: group dropdown
------------------------------------------------------------------------

UpdateGroupDropdown = function()
    if not groupDropdown then return end
    local items = {}
    for i = 1, #configGroups do
        local group = configGroups[i]
        local buffCount = group.buff_ids and #group.buff_ids or 0
        local groupName = "Group " .. i
        if group.name and group.name ~= "" then
            groupName = group.name
        elseif group.icon_id and group.icon_id > 0 then
            local buff = allBuffsById[group.icon_id]
            if buff then groupName = buff.name end
        end
        table.insert(items, string.format("%s (%d)", groupName, buffCount))
    end
    if #items == 0 then
        table.insert(items, "(no groups)")
    end
    groupDropdown.dropdownItem = items
    if currentGroupIndex > #configGroups then
        currentGroupIndex = #configGroups
    end
    if currentGroupIndex < 1 then currentGroupIndex = 1 end
    groupDropdown:Select(math.max(currentGroupIndex, 1))
end

-- Name and checkbox of the current group
local function RefreshGroupControls()
    local group = configGroups[currentGroupIndex]
    suppressNameChange = true
    groupNameEditBox:SetText(group and group.name or "")
    suppressNameChange = false
    showOnlyMissCB:SetChecked(group and group.show_only_miss or false, false)
end

CommitChange = function()
    SaveConfig()
    UpdateGroupDropdown()
    if currentCategory == CATEGORY_SELECTED then
        FillBuffList(buffScrollList:GetCurrentPageIndex())
    else
        -- Same buffs, only the marks changed: keep the page and the scroll
        buffScrollList:UpdateView()
    end
end

------------------------------------------------------------------------
-- Config: open window (refresh from saved settings)
------------------------------------------------------------------------

-- Reload every control from the active profile. Used both when opening the
-- window and when the active profile changes underneath it.
RefreshConfigUI = function()
    configGroups = DeepCopyGroups(settings.tracked_icons)
    currentGroupIndex = 1
    currentCategory = CATEGORY_ALL
    UpdateGroupDropdown()
    categoryDropdown:Select(CATEGORY_ALL)
    searchEditBox:SetText("")
    RefreshGroupControls()
    perRowEditBox:SetText(string.format("%d", settings.buffs_per_row or 0))
    suppressPerCharChange = true
    perCharCB:SetChecked(settingsRoot.per_character, false)
    suppressPerCharChange = false
    FillBuffList(1)
end

local function OpenConfigWindow()
    if not allBuffs then InitBuffData() end
    if not settingsWindow then
        CreateConfigWindow()
    end
    RefreshConfigUI()
    settingsWindow:Show(true)
end

------------------------------------------------------------------------
-- Config: create the settings window
------------------------------------------------------------------------

CreateConfigWindow = function()
    settingsWindow = api.Interface:CreateWindow("btwSettingsWindow", "Buff Dementia Settings", 0, 0)
    settingsWindow:AddAnchor("CENTER", "UIParent", 0, 0)
    settingsWindow:SetExtent(680, 680)
    settingsWindow:Show(false)

    local leftPad = 40
    local rowY = 50

    -- Group label
    local groupLabel = settingsWindow:CreateChildWidget("label", "btwGroupLabel", 0, true)
    groupLabel:AddAnchor("TOPLEFT", settingsWindow, leftPad, rowY)
    groupLabel:SetExtent(50, 20)
    groupLabel:SetText("Icon:")
    groupLabel.style:SetFontSize(12)
    ApplyTextColor(groupLabel, FONT_COLOR.DARK_GRAY)

    -- Group dropdown
    groupDropdown = api.Interface:CreateComboBox(settingsWindow)
    groupDropdown:AddAnchor("LEFT", groupLabel, "RIGHT", 8, 0)
    groupDropdown:SetWidth(200)
    groupDropdown:SetHeight(28)
    groupDropdown.dropdownItem = {"(no groups)"}
    groupDropdown:Select(1)

    function groupDropdown:SelectedProc()
        local idx = self:GetSelectedIndex()
        if idx and idx >= 1 and idx <= #configGroups then
            currentGroupIndex = idx
            RefreshGroupControls()
            FillBuffList(1)
        end
    end

    -- New Group button
    local newBtn = settingsWindow:CreateChildWidget("button", "btwNewGroupBtn", 0, true)
    api.Interface:ApplyButtonSkin(newBtn, BUTTON_BASIC.DEFAULT)
    newBtn:SetExtent(60, 26)
    newBtn:SetText("New")
    newBtn:AddAnchor("LEFT", groupDropdown, "RIGHT", 12, 0)
    function newBtn:OnClick()
        table.insert(configGroups, { icon_id = 0, buff_ids = {}, name = "", show_only_miss = false })
        currentGroupIndex = #configGroups
        RefreshGroupControls()
        CommitChange()
    end
    newBtn:SetHandler("OnClick", newBtn.OnClick)

    -- Delete Group button
    local delBtn = settingsWindow:CreateChildWidget("button", "btwDelGroupBtn", 0, true)
    api.Interface:ApplyButtonSkin(delBtn, BUTTON_BASIC.DEFAULT)
    delBtn:SetExtent(60, 26)
    delBtn:SetText("Delete")
    delBtn:AddAnchor("LEFT", newBtn, "RIGHT", 8, 0)
    function delBtn:OnClick()
        if #configGroups > 0 then
            table.remove(configGroups, currentGroupIndex)
            if currentGroupIndex > #configGroups then
                currentGroupIndex = #configGroups
            end
            if currentGroupIndex < 1 then currentGroupIndex = 1 end
            RefreshGroupControls()
            CommitChange()
        end
    end
    delBtn:SetHandler("OnClick", delBtn.OnClick)

    -- Move Up button
    local upBtn = settingsWindow:CreateChildWidget("button", "btwUpBtn", 0, true)
    api.Interface:ApplyButtonSkin(upBtn, BUTTON_BASIC.DEFAULT)
    upBtn:SetExtent(60, 26)
    upBtn:SetText("Up")
    upBtn:AddAnchor("LEFT", delBtn, "RIGHT", 8, 0)
    function upBtn:OnClick()
        if currentGroupIndex > 1 then
            local tmp = configGroups[currentGroupIndex]
            configGroups[currentGroupIndex] = configGroups[currentGroupIndex - 1]
            configGroups[currentGroupIndex - 1] = tmp
            currentGroupIndex = currentGroupIndex - 1
            CommitChange()
        end
    end
    upBtn:SetHandler("OnClick", upBtn.OnClick)

    -- Move Down button
    local downBtn = settingsWindow:CreateChildWidget("button", "btwDownBtn", 0, true)
    api.Interface:ApplyButtonSkin(downBtn, BUTTON_BASIC.DEFAULT)
    downBtn:SetExtent(60, 26)
    downBtn:SetText("Dn")
    downBtn:AddAnchor("LEFT", upBtn, "RIGHT", 8, 0)
    function downBtn:OnClick()
        if currentGroupIndex < #configGroups then
            local tmp = configGroups[currentGroupIndex]
            configGroups[currentGroupIndex] = configGroups[currentGroupIndex + 1]
            configGroups[currentGroupIndex + 1] = tmp
            currentGroupIndex = currentGroupIndex + 1
            CommitChange()
        end
    end
    downBtn:SetHandler("OnClick", downBtn.OnClick)

    rowY = rowY + 40

    -- Category filter label
    local categoryLabel = settingsWindow:CreateChildWidget("label", "btwCategoryLabel", 0, true)
    categoryLabel:AddAnchor("TOPLEFT", settingsWindow, leftPad, rowY)
    categoryLabel:SetExtent(50, 20)
    categoryLabel:SetText("Show:")
    categoryLabel.style:SetFontSize(12)
    ApplyTextColor(categoryLabel, FONT_COLOR.DARK_GRAY)

    -- Category dropdown
    categoryDropdown = api.Interface:CreateComboBox(settingsWindow)
    categoryDropdown:AddAnchor("LEFT", categoryLabel, "RIGHT", 8, 0)
    categoryDropdown:SetWidth(140)
    categoryDropdown:SetHeight(28)
    categoryDropdown.dropdownItem = categories
    categoryDropdown:Select(currentCategory)

    function categoryDropdown:SelectedProc()
        local idx = self:GetSelectedIndex()
        if idx and idx ~= currentCategory then
            currentCategory = idx
            searchEditBox:SetText("")
            FillBuffList(1)
        end
    end

    -- Search label
    local searchLabel = settingsWindow:CreateChildWidget("label", "btwSearchLabel", 0, true)
    searchLabel:AddAnchor("LEFT", categoryDropdown, "RIGHT", 20, 0)
    searchLabel:SetExtent(55, 20)
    searchLabel:SetText("Search:")
    searchLabel.style:SetFontSize(12)
    ApplyTextColor(searchLabel, FONT_COLOR.DARK_GRAY)

    -- Search edit box
    searchEditBox = W_CTRL.CreateEdit("btwSearchEdit", settingsWindow)
    searchEditBox:SetExtent(180, 28)
    searchEditBox:AddAnchor("LEFT", searchLabel, "RIGHT", 5, 0)
    searchEditBox.style:SetFontSize(FONT_SIZE.LARGE)
    searchEditBox.style:SetAlign(ALIGN.LEFT)

    function searchEditBox:OnTextChanged()
        local text = self:GetText()
        -- Auto-switch to "All buffs" when typing a search
        if text ~= "" and currentCategory == CATEGORY_SELECTED then
            currentCategory = CATEGORY_ALL
            categoryDropdown:Select(CATEGORY_ALL)
        end
        FillBuffList(1)
    end
    searchEditBox:SetHandler("OnTextChanged", searchEditBox.OnTextChanged)

    -- Per Row label
    local perRowLabel = settingsWindow:CreateChildWidget("label", "btwPerRowLabel", 0, true)
    perRowLabel:AddAnchor("LEFT", searchEditBox, "RIGHT", 20, 0)
    perRowLabel:SetExtent(55, 20)
    perRowLabel:SetText("Per Row:")
    perRowLabel.style:SetFontSize(12)
    ApplyTextColor(perRowLabel, FONT_COLOR.DARK_GRAY)

    -- Per Row edit box
    perRowEditBox = W_CTRL.CreateEdit("btwPerRowEdit", settingsWindow)
    perRowEditBox:SetExtent(50, 28)
    perRowEditBox:AddAnchor("LEFT", perRowLabel, "RIGHT", 5, 0)
    perRowEditBox.style:SetFontSize(FONT_SIZE.LARGE)
    perRowEditBox.style:SetAlign(ALIGN.CENTER)
    perRowEditBox:SetText(tostring(settings.buffs_per_row or 0))

    function perRowEditBox:OnTextChanged()
        local value = math.max(math.floor(tonumber(self:GetText()) or 0), 0)
        if value == settings.buffs_per_row then return end
        settings.buffs_per_row = value
        SaveConfig()
    end
    perRowEditBox:SetHandler("OnTextChanged", perRowEditBox.OnTextChanged)

    rowY = rowY + 40

    -- Add by ID
    local addByIdLabel = settingsWindow:CreateChildWidget("label", "btwAddByIdLabel", 0, true)
    addByIdLabel:AddAnchor("TOPLEFT", settingsWindow, leftPad, rowY)
    addByIdLabel:SetExtent(65, 20)
    addByIdLabel:SetText("Add by ID:")
    addByIdLabel.style:SetFontSize(12)
    ApplyTextColor(addByIdLabel, FONT_COLOR.DARK_GRAY)

    local addByIdEditBox = W_CTRL.CreateEdit("btwAddByIdEdit", settingsWindow)
    addByIdEditBox:SetExtent(80, 28)
    addByIdEditBox:AddAnchor("LEFT", addByIdLabel, "RIGHT", 5, 0)
    addByIdEditBox.style:SetFontSize(FONT_SIZE.LARGE)
    addByIdEditBox.style:SetAlign(ALIGN.CENTER)

    local addByIdBtn = settingsWindow:CreateChildWidget("button", "btwAddByIdBtn", 0, true)
    api.Interface:ApplyButtonSkin(addByIdBtn, BUTTON_BASIC.DEFAULT)
    addByIdBtn:SetExtent(60, 26)
    addByIdBtn:SetText("Add")
    addByIdBtn:AddAnchor("LEFT", addByIdEditBox, "RIGHT", 8, 0)

    function addByIdBtn:OnClick()
        local text = addByIdEditBox:GetText()
        local buffId = tonumber(text)
        if not buffId or buffId <= 0 then return end
        buffId = math.floor(buffId)

        if #configGroups == 0 then
            table.insert(configGroups, { icon_id = 0, buff_ids = {}, show_only_miss = false })
            currentGroupIndex = 1
        end

        local group = configGroups[currentGroupIndex]
        for _, bid in ipairs(group.buff_ids) do
            if bid == buffId then
                addByIdEditBox:SetText("")
                return
            end
        end
        table.insert(group.buff_ids, buffId)
        if group.icon_id == 0 then
            group.icon_id = buffId
        end

        addByIdEditBox:SetText("")
        CommitChange()
    end
    addByIdBtn:SetHandler("OnClick", addByIdBtn.OnClick)

    -- Icon Name label + edit box
    local iconNameLabel = settingsWindow:CreateChildWidget("label", "btwIconNameLabel", 0, true)
    iconNameLabel:AddAnchor("LEFT", addByIdBtn, "RIGHT", 20, 0)
    iconNameLabel:SetExtent(70, 20)
    iconNameLabel:SetText("Icon Name:")
    iconNameLabel.style:SetFontSize(12)
    ApplyTextColor(iconNameLabel, FONT_COLOR.DARK_GRAY)

    groupNameEditBox = W_CTRL.CreateEdit("btwGroupNameEdit", settingsWindow)
    groupNameEditBox:SetExtent(180, 28)
    groupNameEditBox:AddAnchor("LEFT", iconNameLabel, "RIGHT", 5, 0)
    groupNameEditBox.style:SetFontSize(FONT_SIZE.LARGE)
    groupNameEditBox.style:SetAlign(ALIGN.LEFT)

    function groupNameEditBox:OnTextChanged()
        if suppressNameChange then return end
        local group = configGroups[currentGroupIndex]
        if not group then return end
        group.name = groupNameEditBox:GetText() or ""
        SaveConfig(true)
        UpdateGroupDropdown()
    end
    groupNameEditBox:SetHandler("OnTextChanged", groupNameEditBox.OnTextChanged)

    -- Print Buffs button
    local printBtn = settingsWindow:CreateChildWidget("button", "btwPrintBuffsBtn", 0, true)
    api.Interface:ApplyButtonSkin(printBtn, BUTTON_BASIC.DEFAULT)
    printBtn:SetExtent(80, 26)
    printBtn:SetText("Print Buffs")
    printBtn:AddAnchor("LEFT", groupNameEditBox, "RIGHT", 12, 0)
    function printBtn:OnClick()
        local buffCount = api.Unit:UnitBuffCount("player") or 0
        api.Log:Info("--- Player Buffs (" .. buffCount .. ") ---")
        for i = 1, buffCount do
            local buff = api.Unit:UnitBuff("player", i)
            if buff and buff.buff_id then
                local buffId = tonumber(buff.buff_id) or 0
                local id = string.format("%d", buffId)
                local known = allBuffsById[buffId]
                local name = (known and known.name) or "Unknown"
                api.Log:Info(name .. " [" .. id .. "]")
            end
        end
        api.Log:Info("--- End of Buffs ---")
    end
    printBtn:SetHandler("OnClick", printBtn.OnClick)

    -- "Show only if miss" checkbox (anchored later to hint row)
    showOnlyMissCB = api.Interface:CreateWidget("checkbutton", "btwShowOnlyMissCB", settingsWindow)
    showOnlyMissCB:SetExtent(18, 17)

    local cbStates = {
        { "SetNormalBackground",          0,  0 },
        { "SetHighlightBackground",       0,  0 },
        { "SetPushedBackground",          0,  0 },
        { "SetDisabledBackground",        0, 17 },
        { "SetCheckedBackground",        18,  0 },
        { "SetDisabledCheckedBackground", 18, 17 },
    }
    for _, s in ipairs(cbStates) do
        local bg = showOnlyMissCB:CreateImageDrawable("ui/button/check_button.dds", "background")
        bg:SetExtent(18, 17)
        bg:AddAnchor("CENTER", showOnlyMissCB, 0, 0)
        bg:SetCoords(s[2], s[3], 18, 17)
        showOnlyMissCB[s[1]](showOnlyMissCB, bg)
    end

    function showOnlyMissCB:OnCheckChanged()
        local g = configGroups[currentGroupIndex]
        local checked = self:GetChecked() and true or false
        if not g or g.show_only_miss == checked then return end
        g.show_only_miss = checked
        CommitChange()
    end
    showOnlyMissCB:SetHandler("OnCheckChanged", showOnlyMissCB.OnCheckChanged)

    local missLabel = settingsWindow:CreateChildWidget("label", "btwMissLabel", 0, true)
    missLabel:AddAnchor("LEFT", showOnlyMissCB, "RIGHT", -25, 0)
    missLabel:SetExtent(180, 20)
    missLabel:SetText("Show only when not buffed")
    missLabel.style:SetFontSize(11)
    ApplyTextColor(missLabel, FONT_COLOR.DARK_GRAY)

    rowY = rowY + 35

    -- Hint label (above list)
    local hintLabel = settingsWindow:CreateChildWidget("label", "btwHintLabel", 0, true)
    hintLabel:SetText("Click row = toggle buff  |  Click icon = set display icon")
    hintLabel.style:SetFontSize(11)
    ApplyTextColor(hintLabel, FONT_COLOR.DARK_GRAY)
    hintLabel.style:SetAlign(ALIGN.LEFT)
    hintLabel:AddAnchor("TOPLEFT", settingsWindow, leftPad, rowY)
    hintLabel:SetExtent(350, 16)

    -- Anchor checkbox + label on same row as hint
    showOnlyMissCB:AddAnchor("LEFT", hintLabel, "RIGHT", 12, 0)

    rowY = rowY + 22

    -- Per-character settings toggle (own row, below the hint)
    perCharCB = api.Interface:CreateWidget("checkbutton", "btwPerCharCB", settingsWindow)
    perCharCB:SetExtent(18, 17)
    for _, s in ipairs(cbStates) do
        local bg = perCharCB:CreateImageDrawable("ui/button/check_button.dds", "background")
        bg:SetExtent(18, 17)
        bg:AddAnchor("CENTER", perCharCB, 0, 0)
        bg:SetCoords(s[2], s[3], 18, 17)
        perCharCB[s[1]](perCharCB, bg)
    end
    perCharCB:AddAnchor("TOPLEFT", settingsWindow, leftPad, rowY)

    function perCharCB:OnCheckChanged()
        if suppressPerCharChange then return end
        settingsRoot.per_character = self:GetChecked() and true or false
        if settingsRoot.per_character and not characterKey then
            local name = ResolvePlayerName()
            if name then characterKey = string.lower(name) end
        end
        BindProfile(true)
        settingsFile:RequestSave()
        RefreshConfigUI()
    end
    perCharCB:SetHandler("OnCheckChanged", perCharCB.OnCheckChanged)

    local perCharLabel = settingsWindow:CreateChildWidget("label", "btwPerCharLabel", 0, true)
    -- Left-aligned label, so the offset is a real gap after the checkbox.
    -- (missLabel above uses a negative offset only because it is center-aligned.)
    perCharLabel:AddAnchor("LEFT", perCharCB, "RIGHT", 6, 0)
    perCharLabel:SetExtent(420, 20)
    perCharLabel:SetText("Per-character settings (each character keeps its own bar and groups)")
    perCharLabel.style:SetAlign(ALIGN.LEFT)
    perCharLabel.style:SetFontSize(11)
    ApplyTextColor(perCharLabel, FONT_COLOR.DARK_GRAY)

    rowY = rowY + 24

    -- Buff scroll list
    buffScrollList = W_CTRL.CreatePageScrollListCtrl("btwBuffScrollList", settingsWindow)
    buffScrollList:SetWidth(buffScrollListWidth)
    buffScrollList:AddAnchor("TOPLEFT", settingsWindow, leftPad, rowY)
    buffScrollList:AddAnchor("BOTTOMRIGHT", settingsWindow, -15, -40)
    buffScrollList:InsertColumn("", buffScrollListWidth - 5, 0, DataSetFunc, nil, nil, LayoutSetFunc)
    buffScrollList:InsertRows(10, false)
    buffScrollList:SetColumnHeight(1)

    function buffScrollList:OnPageChangedProc(curPageIdx)
        FillBuffList(curPageIdx)
    end

    -- Count label (below list, left)
    filteredCountLabel = settingsWindow:CreateChildWidget("label", "btwCountLabel", 0, true)
    filteredCountLabel:SetText("Displayed: 0")
    ApplyTextColor(filteredCountLabel, FONT_COLOR.BLACK)
    filteredCountLabel.style:SetAlign(ALIGN.LEFT)
    filteredCountLabel.style:SetFontSize(11)
    filteredCountLabel:AddAnchor("BOTTOMLEFT", settingsWindow, leftPad, -12)

    -- Donate label (below list, right)
    local donateLabel = settingsWindow:CreateChildWidget("label", "btwDonateLabel", 0, true)
    donateLabel:SetText("Accepting donations in gold to mail nickname: Iridiscent")
    ApplyTextColor(donateLabel, FONT_COLOR.DARK_GRAY)
    donateLabel.style:SetAlign(ALIGN.RIGHT)
    donateLabel.style:SetFontSize(11)
    donateLabel:AddAnchor("BOTTOMRIGHT", settingsWindow, -10, -12)

    -- On hide: clear list data
    function settingsWindow:OnHide()
        if buffScrollList then
            buffScrollList:DeleteAllDatas()
        end
    end
    settingsWindow:SetHandler("OnHide", settingsWindow.OnHide)
end

------------------------------------------------------------------------
-- Lifecycle
------------------------------------------------------------------------

local function OnLoad()
    settingsRoot = settingsFile:Load()

    -- The root table doubles as the shared profile
    ApplyDefaults(settingsRoot)
    if settingsRoot.per_character == nil then settingsRoot.per_character = false end
    if type(settingsRoot.characters) ~= "table" then settingsRoot.characters = {} end
    settingsRoot.tracked_icons = DeepCopyGroups(settingsRoot.tracked_icons)
    for _, profile in pairs(settingsRoot.characters) do
        profile.tracked_icons = DeepCopyGroups(profile.tracked_icons)
    end

    -- Start on the shared profile, then switch if per-character is enabled and
    -- the name happens to be readable already. OnUpdate retries otherwise.
    settings = settingsRoot
    characterKey = nil
    if settingsRoot.per_character then
        local name = ResolvePlayerName()
        if name then characterKey = string.lower(name) end
    end
    settings = ApplyDefaults(ResolveActiveProfile())

    -- Create bar window
    barWindow = api.Interface:CreateEmptyWindow("buffDementiaBar")
    barWindow:Show(true)
    barWindow:Clickable(true)
    barWindow:EnableDrag(true)
    PlaceBar()
    pinLeft = PIN_SETTLE_MS

    function barWindow:OnDragStart()
        pinLeft = nil
        barWindow:StartMoving()
        api.Cursor:ClearCursor()
        api.Cursor:SetCursorImage(CURSOR_PATH.MOVE, 0, 0)
    end

    function barWindow:OnDragStop()
        barWindow:StopMovingOrSizing()
        api.Cursor:ClearCursor()
        local px, py = barWindow:GetOffset()
        settings.x = px
        settings.y = py
        settingsFile:RequestSave()
    end

    barWindow:SetHandler("OnDragStart", barWindow.OnDragStart)
    barWindow:SetHandler("OnDragStop", barWindow.OnDragStop)

    BuildBar()

    -- Register ESC menu
    michaelClientLib:initializeMichaelClient()
    local configMenu = ADDON:GetContent(UIC.SYSTEM_CONFIG_FRAME)
    configMenu.michaelClient:AddAddon("Buff Dementia", function()
        OpenConfigWindow()
    end)

    api.On("UPDATE", OnUpdate)
    api.Log:Info("Buff Dementia loaded.")
end

local function OnUnload()
    api.On("UPDATE", function() end)
    settingsFile:Flush()

    -- Free bar icon widgets
    for i = 1, #iconSlots do
        api.Interface:Free(iconSlots[i].timeLabel)
        api.Interface:Free(iconSlots[i].icon)
    end
    iconSlots = {}

    if barWindow then
        barWindow:Show(false)
        api.Interface:Free(barWindow)
        barWindow = nil
    end

    if settingsWindow then
        settingsWindow:Show(false)
        api.Interface:Free(settingsWindow)
        settingsWindow = nil
    end
    buffScrollList = nil
    searchEditBox = nil
    groupDropdown = nil
    groupNameEditBox = nil
    showOnlyMissCB = nil
    perCharCB = nil
    suppressPerCharChange = false
    categoryDropdown = nil
    filteredCountLabel = nil
    settingsRoot = nil
    settings = nil
    characterKey = nil
    configGroups = {}
    filteredBuffs = {}
    allBuffs = nil
    allBuffsById = {}
    ddsData = {}
    activeBuffs = {}

    api.Log:Info("Buff Dementia unloaded.")
end

buff_dementia.OnLoad = OnLoad
buff_dementia.OnUnload = OnUnload
return buff_dementia
