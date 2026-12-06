--[[
    Notes:
        Example usage of ldb: settings, safezones and routing bucket config.
        Load it after ldb.lua in the same resource (uncomment 'demo.lua' in the fxmanifest).

    Commands:
        add_safezone <name> <radius>   saves a safezone at your position
        remove_safezone <name>
        db_demo                        prints a tour of the query syntax
]]

--- @section Settings

local settings_cache = {}

--- Rebuilds the settings cache.
local function refresh_settings()
    settings_cache = {}

    for _, row in ipairs(LDB.SELECT():FROM('settings'):EXEC()) do
        settings_cache[row.key] = row.value
    end
end

--- Reads a setting from the cache.
---@param key string
---@param default any
---@return any
local function get_setting(key, default)
    local value = settings_cache[key]
    if value == nil then
        return default
    end
    return value
end

--- Updates a setting, creating it if missing.
---@param key string
---@param value any
local function set_setting(key, value)
    local updated = LDB.UPDATE('settings'):SET({ value = value }):WHERE({ key = key }):EXEC()

    if updated == 0 then
        LDB.INSERT():INTO('settings'):VALUES({ key = key, value = value }):EXEC()
    end
end

--- Adds default settings on first run.
local function seed_settings()
    if #LDB.SELECT():FROM('settings'):LIMIT(1):EXEC() > 0 then
        return
    end

    set_setting('max_players', 48)
    set_setting('pvp_enabled', true)
    set_setting('default_weather', 'CLEAR')
end

LDB.ON_CHANGE('settings', refresh_settings)
seed_settings()
refresh_settings()

--- @section Safezones

local safezones = {}

--- Rebuilds the safezone list.
local function refresh_safezones()
    safezones = {}

    for _, row in ipairs(LDB.SELECT():FROM('safezones'):EXEC()) do
        safezones[#safezones + 1] = {
            name = row.name,
            coords = vector3(row.x, row.y, row.z),
            radius = row.radius,
        }
    end
end

--- Returns the safezone a position is inside, if any.
---@param coords vector3
---@return safezone|nil
local function get_safezone_at(coords)
    for _, zone in ipairs(safezones) do
        if #(coords - zone.coords) <= zone.radius then
            return zone
        end
    end
    return nil
end

LDB.ON_CHANGE('safezones', refresh_safezones)
refresh_safezones()

RegisterCommand('add_safezone', function(source, args)
    local name, radius = args[1], tonumber(args[2])
    if source == 0 or not name or not radius then
        print('usage: add_safezone <name> <radius> (run in game)')
        return
    end

    local coords = GetEntityCoords(GetPlayerPed(source))

    LDB.INSERT():INTO('safezones'):VALUES({
        name = name,
        x = coords.x,
        y = coords.y,
        z = coords.z,
        radius = radius,
    }):EXEC()

    print(('[demo] safezone "%s" saved (%d total)'):format(name, #safezones))
end, true)

RegisterCommand('remove_safezone', function(_, args)
    local removed = LDB.DELETE():FROM('safezones'):WHERE({ name = args[1] }):EXEC()
    print(('[demo] removed %d safezone(s)'):format(removed))
end, true)

--- @section Routing Buckets

--- Saves config for a routing bucket.
---@param name string
---@param max_players integer
---@param weather_types string[]
local function create_bucket_config(name, max_players, weather_types)
    LDB.INSERT():INTO('buckets'):VALUES({
        name = name,
        max_players = max_players,
        weather_types = weather_types,
    }):EXEC()
end

if #LDB.SELECT():FROM('buckets'):LIMIT(1):EXEC() == 0 then
    create_bucket_config('main_world', 48, { 'CLEAR', 'RAIN', 'FOGGY' })
    create_bucket_config('arena', 16, { 'EXTRASUNNY' })
end

--- @section Query Syntax

RegisterCommand('db_demo', function()
    print('pvp_enabled setting:', get_setting('pvp_enabled', false))

    local arena = LDB.SELECT({ 'name', 'max_players' }):FROM('buckets'):WHERE({ name = 'arena' }):EXEC()
    print('arena bucket:', json.encode(arena))

    local big = LDB.SELECT():FROM('buckets'):WHERE({ max_players = { '>=', 16 } }):ORDER_BY('max_players', 'DESC'):LIMIT(5):EXEC()
    print('buckets with 16+ players:', #big)

    local like = LDB.SELECT():FROM('buckets'):WHERE({ name = { 'LIKE', 'main%' } }):EXEC()
    local inside = LDB.SELECT():FROM('buckets'):WHERE({ name = { 'IN', { 'arena', 'main_world' } } }):EXEC()
    print('LIKE main%:', #like, 'IN list:', #inside)

    local rainy = LDB.SELECT():FROM('buckets'):WHERE(function(row)
        for _, weather in ipairs(row.weather_types or {}) do
            if weather == 'RAIN' then
                return true
            end
        end
        return false
    end):EXEC()
    print('buckets that can rain:', #rainy)
end, true)

--- @section External Usage

--[[
    Run the ldb folder as its own resource.
    Query objects can't cross resources, so exports take a plain table instead of the chained syntax:

    exports.ldb:ldb_execute({ action = 'insert', table_name = 'my_table', values = { name = 'john' } })
    local rows = exports.ldb:ldb_execute({
        action = 'select',
        table_name = 'my_table',
        fields = { 'id', 'name' },            -- optional
        where = { name = { 'LIKE', 'jo%' } }, -- optional
        order_field = 'id',                   -- optional
        order_direction = 'DESC',             -- optional
        limit = 10,                           -- optional
    })
    exports.ldb:ldb_execute({ action = 'update', table_name = 'my_table', set = { name = 'jane' }, where = { id = 1 } })
    exports.ldb:ldb_execute({ action = 'delete', table_name = 'my_table', where = { id = 1 } })

    exports.ldb:ldb_on_change('my_table', function(table_name, action, affected) end)
    exports.ldb:ldb_save()

    Tip: prefix table names with your resource name, every resource shares the same files.
]]