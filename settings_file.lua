local api = require("api")

-- An addon's settings in two files of its own: <id>/.data/settings.txt and
-- <id>/.data/settings_backup.txt. Classic Addon Manager carries .data over when
-- it updates an addon. Addons cannot create folders, so .data has to ship with
-- the addon (.data/.gitkeep keeps it in git).
--
-- A write is not atomic: a crash halfway leaves a cut-off file. So every save
-- goes to the file holding the OLDER copy, and the newest good copy is never
-- the one being overwritten. Both carry a save counter; the higher one wins.
--
-- The client's shared addon_settings file is only read, once, to take over
-- settings saved there before an addon had files of its own.

local SettingsFile = {}

local COUNTER_KEY = "save_generation"
-- Ms from the last change to the write
local WRITE_DELAY = 1000
local RETRY_DELAY = 10000

-- Copy of a value as it should be written. Older clients print an integer
-- above 6 digits rounded; such a number goes out as a string of digits, so
-- readers of ids must pass them through tonumber.
local function toStored(value)
    if type(value) == "table" then
        local copy = {}
        for k, v in pairs(value) do copy[k] = toStored(v) end
        return copy
    end
    if type(value) == "number" and value % 1 == 0 and tonumber(tostring(value)) ~= value then
        return string.format("%d", value)
    end
    return value
end

local function readFile(path)
    -- A cut-off file reads as nil; one that parses but fails to run raises
    local ok, data = pcall(function() return api.File:Read(path) end)
    if ok and type(data) == "table" then return data end
    return nil
end

-- `id` is the addon's folder name, `title` is what chat messages call it.
-- The object is built from closures: the addon sandbox has no setmetatable.
function SettingsFile.New(id, title)
    local file = {}
    local folder = id .. "/.data"
    local paths = { folder .. "/settings.txt", folder .. "/settings_backup.txt" }
    local data = nil
    local counter = 0
    local target = 1        -- which of the paths the next save overwrites
    local writeIn = nil     -- ms until the pending write, nil = nothing to write
    local errorShown = false

    -- Returns the settings table, which stays the live one from then on. Call it
    -- from OnLoad: the shared settings are not there yet when the file is run.
    function file:Load()
        data = nil
        for i = 1, #paths do
            local found = readFile(paths[i])
            if found then
                local foundCounter = tonumber(found[COUNTER_KEY]) or 0
                if not data or foundCounter > counter then
                    data = found
                    counter = foundCounter
                    target = 3 - i
                end
            end
        end
        if data then
            data[COUNTER_KEY] = nil
            return data
        end

        data = {}
        for k, v in pairs(api.GetSettings(id) or {}) do
            -- `enabled` belongs to the client's addon list
            if k ~= "enabled" then data[k] = toStored(v) end
        end
        file:RequestSave()
        return data
    end

    function file:RequestSave()
        writeIn = WRITE_DELAY
    end

    -- Writes a pending change now. Never raises, so it is safe in UI handlers.
    function file:Flush()
        if not writeIn then return end
        local ok = pcall(function()
            local stored = toStored(data)
            stored[COUNTER_KEY] = counter + 1
            api.File:Write(paths[target], stored)
        end)
        if ok then
            counter = counter + 1
            target = 3 - target
            writeIn = nil
            errorShown = false
            return
        end
        writeIn = RETRY_DELAY
        if not errorShown then
            errorShown = true
            api.Log:Err(title .. ": could not save settings, will keep trying. Check that the folder " .. folder .. " exists.")
        end
    end

    -- Call every frame with the ms since the last one
    function file:Tick(dt)
        if not writeIn then return end
        writeIn = writeIn - dt
        if writeIn <= 0 then file:Flush() end
    end

    return file
end

return SettingsFile
