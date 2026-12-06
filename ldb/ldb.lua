--[[
    Notes:
        ldb is a single file, JSON based database for FiveM (server side).

    Use it for:
        Settings and convar replacements, routing bucket config, safezones and other world data,
        whitelists, shop and job configs, and small tables staff edit by hand.

    Don't use it for:
        Large or fast growing tables (logs, transactions, inventories), constantly changing player data,
        money or items you can't afford to lose, data shared between servers, or anything needing joins.
        Secrets (license keys, connection strings) belong in convars, not in these files.

    Usage:
        Internal:   put the ldb folder (or just this file) in your libs, load it from your manifest and use the global LDB
        External:   run the whole folder as a resource and call exports.ldb:ldb_execute({ action = 'select', table_name = 'users' })

    Queries:
        LDB.SELECT({ 'id' }):FROM('users'):WHERE({ job = 'police' }):ORDER_BY('id', 'DESC'):LIMIT(5):EXEC()
        LDB.INSERT():INTO('users'):VALUES({ name = 'john' }):EXEC()
        LDB.UPDATE('users'):SET({ job = 'ems' }):WHERE({ id = 1 }):EXEC()
        LDB.DELETE():FROM('users'):WHERE({ id = 1 }):EXEC()
        LDB.ON_CHANGE('users', function(table_name, action, affected) end) -- '*' for every table

    Where:
        { name = 'john' }               equality, all keys must match
        { age = { '>', 18 } }           operators: = != > < >= <= LIKE IN
        { name = { 'LIKE', 'jo%' } }    % is a wildcard
        { id = { 'IN', { 1, 2, 3 } } }
        function(row) return true end   predicate function
]]

--- @section Config

local config = {
    folder_path = 'database/', -- default folder, falls back to the resource root if missing
    table_folders = {}, -- per table folders, e.g. { safezones = 'data/world/' }
    file_prefix = 'db_', -- files are saved as <folder><prefix><table>.json
    save_interval = 30000, -- ms between autosaves
    id_field = 'id', -- auto increment field added on insert
    pretty_print = true, -- indented JSON, set false for smaller files
    backup_count = 3, -- rolling backups per table, 0 disables
    backup_interval = 600000, -- ms between backup rotations
}

--- @section Initialisation

--- @class ldb_table
--- @field data { next_id: integer, rows: table[], saved_at: integer }
--- @field dirty boolean

--- @type table<string, ldb_table>
local tables = {}
local resource_name = GetCurrentResourceName()
local folder_cache = {}

--- Checks a folder is writable, falling back to the resource root. Cached.
--- @param folder string
--- @return string
local function resolve_folder(folder)
    if folder == '' then
        return ''
    end

    if folder_cache[folder] then
        return folder_cache[folder]
    end

    local normalized = folder:sub(-1) == '/' and folder or folder .. '/'
    local resolved = ''

    if SaveResourceFile(resource_name, normalized .. '.keep', '', -1) then
        resolved = normalized
    else
        print(('[ldb] "%s" folder not found, falling back to resource root'):format(normalized))
    end

    folder_cache[folder] = resolved
    return resolved
end

--- Gets a table's folder: its table_folders entry, else folder_path.
--- @param table_name string
--- @return string
local function get_table_folder(table_name)
    return resolve_folder(config.table_folders[table_name] or config.folder_path)
end

--- @section Helpers

--- Deep copies a value so callers can't mutate cached rows.
--- @param value any
--- @return any
local function deep_copy(value)
    if type(value) ~= 'table' then
        return value
    end

    local copy = {}
    for k, v in pairs(value) do
        copy[k] = deep_copy(v)
    end
    return copy
end

--- Builds a table's file name, with an optional suffix (.tmp, .bak1).
--- @param table_name string
--- @param suffix? string
--- @param folder? string
--- @return string
local function get_file_name(table_name, suffix, folder)
    return ('%s%s%s.json%s'):format(folder or get_table_folder(table_name), config.file_prefix, table_name, suffix or '')
end

--- Decodes file contents, nil if missing or corrupt.
--- @param raw string|nil
--- @return { next_id: integer, rows: table[], saved_at: integer }|nil
local function decode_raw(raw)
    if not raw or raw == '' then
        return nil
    end

    local ok, decoded = pcall(json.decode, raw)
    if not ok or type(decoded) ~= 'table' then
        return nil
    end

    decoded.rows = decoded.rows or {}
    decoded.next_id = decoded.next_id or 1
    decoded.saved_at = decoded.saved_at or 0
    return decoded
end

--- Writes a file and reads it back to confirm it landed.
--- @param file_name string
--- @param contents string
--- @return boolean
local function write_verified(file_name, contents)
    return SaveResourceFile(resource_name, file_name, contents, -1) and LoadResourceFile(resource_name, file_name) == contents
end

--- @section Matching

--- Converts a LIKE pattern to a Lua pattern.
--- @param pattern string
--- @return string
local function like_to_pattern(pattern)
    local escaped = tostring(pattern):gsub('[%^%$%(%)%.%[%]%*%+%-%?]', '%%%0')
    escaped = escaped:gsub('%%%%', '.*')
    return '^' .. escaped:gsub('%%', '.*') .. '$'
end

--- @type table<string, fun(value: any, operand: any): boolean>
local operators = {
    ['='] = function(value, operand) return value == operand end,
    ['!='] = function(value, operand) return value ~= operand end,
    ['>'] = function(value, operand) return value ~= nil and value > operand end,
    ['<'] = function(value, operand) return value ~= nil and value < operand end,
    ['>='] = function(value, operand) return value ~= nil and value >= operand end,
    ['<='] = function(value, operand) return value ~= nil and value <= operand end,
    ['LIKE'] = function(value, operand)
        return value ~= nil and tostring(value):lower():find(like_to_pattern(tostring(operand):lower())) ~= nil
    end,
    ['IN'] = function(value, operand)
        for _, item in ipairs(operand) do
            if item == value then
                return true
            end
        end
        return false
    end,
}

--- Checks one field against a condition.
--- @param value any
--- @param condition any
--- @return boolean
local function match_condition(value, condition)
    if type(condition) == 'table' then
        local operator = operators[tostring(condition[1]):upper()]
        if not operator then
            error(('[ldb] unknown operator "%s"'):format(tostring(condition[1])))
        end
        return operator(value, condition[2])
    end

    return value == condition
end

--- Checks a row against a WHERE definition.
--- @param row table
--- @param where table|function|nil
--- @return boolean
local function match_row(row, where)
    if where == nil then
        return true
    end

    if type(where) == 'function' then
        return where(row) == true
    end

    for field, condition in pairs(where) do
        if not match_condition(row[field], condition) then
            return false
        end
    end

    return true
end

--- Copies a row, keeping only the requested fields.
--- @param row table
--- @param fields string[]|nil
--- @return table
local function project_row(row, fields)
    if not fields or fields[1] == '*' then
        return deep_copy(row)
    end

    local result = {}
    for _, field in ipairs(fields) do
        result[field] = deep_copy(row[field])
    end
    return result
end

--- @section Storage

local last_backup = {}

--- Loads and caches a table. Recovery order: newest main/tmp file, backups, legacy root file.
--- @param table_name string
--- @return ldb_table
local function load_table(table_name)
    if tables[table_name] then
        return tables[table_name]
    end

    local data

    for _, suffix in ipairs({ '', '.tmp' }) do
        local candidate = decode_raw(LoadResourceFile(resource_name, get_file_name(table_name, suffix)))
        if candidate and (not data or candidate.saved_at >= data.saved_at) then
            data = candidate
        end
    end

    if not data then
        for i = 1, config.backup_count do
            data = decode_raw(LoadResourceFile(resource_name, get_file_name(table_name, '.bak' .. i)))
            if data then
                print(('[ldb] "%s" was missing or corrupt, recovered from backup %d'):format(table_name, i))
                break
            end
        end
    end

    if not data and get_table_folder(table_name) ~= '' then
        data = decode_raw(LoadResourceFile(resource_name, get_file_name(table_name, '', '')))
    end

    data = data or { next_id = 1, rows = {}, saved_at = 0 }

    tables[table_name] = { data = data, dirty = false }
    return tables[table_name]
end

--- Shifts backups along and stores the current file as .bak1. Skips missing or corrupt files.
--- @param table_name string
local function rotate_backups(table_name)
    if config.backup_count < 1 then
        return
    end

    local now = GetGameTimer()
    if last_backup[table_name] and now - last_backup[table_name] < config.backup_interval then
        return
    end

    local current = LoadResourceFile(resource_name, get_file_name(table_name))
    if not decode_raw(current) then
        return
    end

    for i = config.backup_count, 2, -1 do
        local older = LoadResourceFile(resource_name, get_file_name(table_name, '.bak' .. (i - 1)))
        if older then
            SaveResourceFile(resource_name, get_file_name(table_name, '.bak' .. i), older, -1)
        end
    end

    SaveResourceFile(resource_name, get_file_name(table_name, '.bak1'), current, -1)
    last_backup[table_name] = now
end

--- Saves a dirty table: temp file, backups, then main file. Retries next pass on failure.
--- @param table_name string
local function save_table(table_name)
    local tbl = tables[table_name]
    if not tbl or not tbl.dirty then
        return
    end

    tbl.data.saved_at = os.time()
    local encoded = json.encode(tbl.data, config.pretty_print and { indent = true } or nil)

    if not write_verified(get_file_name(table_name, '.tmp'), encoded) then
        print(('[ldb] failed to write temp file for "%s", will retry'):format(table_name))
        return
    end

    rotate_backups(table_name)

    if not write_verified(get_file_name(table_name), encoded) then
        print(('[ldb] failed to write "%s", will retry (temp copy is intact)'):format(table_name))
        return
    end

    tbl.dirty = false
end

--- Saves every dirty table, optionally yielding a tick between them.
--- @param stagger? boolean
local function save_all(stagger)
    local names = {}
    for table_name in pairs(tables) do
        names[#names + 1] = table_name
    end

    for _, table_name in ipairs(names) do
        save_table(table_name)
        if stagger then
            Wait(0)
        end
    end
end

--- @section Query Builder

local change_listeners = {}

--- Fires change listeners and the 'ldb:changed' event. Listener errors never break a query.
--- @param table_name string
--- @param action 'insert'|'update'|'delete'
--- @param affected integer
local function notify_change(table_name, action, affected)
    if affected < 1 then
        return
    end

    TriggerEvent('ldb:changed', table_name, action, affected)

    for _, key in ipairs({ table_name, '*' }) do
        for _, callback in ipairs(change_listeners[key] or {}) do
            local ok, err = pcall(callback, table_name, action, affected)
            if not ok then
                print(('[ldb] on_change listener for "%s" errored: %s'):format(key, tostring(err)))
            end
        end
    end
end

--- @class Query
--- @field private action string
--- @field private fields string[]|nil
--- @field private table_name string|nil
--- @field private where_clause table|function|nil
--- @field private set_values table|nil
--- @field private insert_values table|nil
--- @field private order_field string|nil
--- @field private order_direction string
--- @field private limit_count integer|nil
local Query = {}
Query.__index = Query

--- @param action string
--- @return Query
local function new_query(action)
    return setmetatable({ action = action, order_direction = 'ASC' }, Query)
end

--- Sets the table to read from or delete from.
--- @param table_name string
--- @return Query
function Query:FROM(table_name)
    self.table_name = table_name
    return self
end

--- Sets the table to insert into.
--- @param table_name string
--- @return Query
function Query:INTO(table_name)
    self.table_name = table_name
    return self
end

--- Sets the filter, a table of conditions or a predicate function.
--- @param where table|function|nil
--- @return Query
function Query:WHERE(where)
    self.where_clause = where
    return self
end

--- Sets the values applied by an UPDATE.
--- @param values table
--- @return Query
function Query:SET(values)
    self.set_values = values
    return self
end

--- Sets the row added by an INSERT.
--- @param values table
--- @return Query
function Query:VALUES(values)
    self.insert_values = values
    return self
end

--- Sorts SELECT results by a field.
--- @param field string
--- @param direction? 'ASC'|'DESC'
--- @return Query
function Query:ORDER_BY(field, direction)
    self.order_field = field
    self.order_direction = (direction or 'ASC'):upper()
    return self
end

--- Limits the rows returned by a SELECT.
--- @param count integer
--- @return Query
function Query:LIMIT(count)
    self.limit_count = count
    return self
end

--- @private
--- @return table[]
function Query:run_select()
    local rows = load_table(self.table_name).data.rows
    local results = {}

    for _, row in ipairs(rows) do
        if match_row(row, self.where_clause) then
            results[#results + 1] = row
        end
    end

    if self.order_field then
        local field, descending = self.order_field, self.order_direction == 'DESC'
        table.sort(results, function(a, b)
            if descending then
                return a[field] > b[field]
            end
            return a[field] < b[field]
        end)
    end

    local output = {}
    for index, row in ipairs(results) do
        if self.limit_count and index > self.limit_count then
            break
        end
        output[#output + 1] = project_row(row, self.fields)
    end

    return output
end

--- @private
--- @return table
function Query:run_insert()
    local tbl = load_table(self.table_name)
    local row = deep_copy(self.insert_values or {})

    if row[config.id_field] == nil then
        row[config.id_field] = tbl.data.next_id
    end

    if type(row[config.id_field]) == 'number' and row[config.id_field] >= tbl.data.next_id then
        tbl.data.next_id = row[config.id_field] + 1
    end

    tbl.data.rows[#tbl.data.rows + 1] = row
    tbl.dirty = true

    return deep_copy(row)
end

--- @private
--- @return integer
function Query:run_update()
    local tbl = load_table(self.table_name)
    local affected = 0

    for _, row in ipairs(tbl.data.rows) do
        if match_row(row, self.where_clause) then
            for field, value in pairs(self.set_values or {}) do
                row[field] = deep_copy(value)
            end
            affected = affected + 1
        end
    end

    if affected > 0 then
        tbl.dirty = true
    end

    return affected
end

--- @private
--- @return integer
function Query:run_delete()
    local tbl = load_table(self.table_name)
    local kept, removed = {}, 0

    for _, row in ipairs(tbl.data.rows) do
        if match_row(row, self.where_clause) then
            removed = removed + 1
        else
            kept[#kept + 1] = row
        end
    end

    if removed > 0 then
        tbl.data.rows = kept
        tbl.dirty = true
    end

    return removed
end

--- Runs the query. SELECT returns rows, INSERT the new row, UPDATE and DELETE the affected count.
--- @return table[]|table|integer
function Query:EXEC()
    if not self.table_name then
        error('[ldb] no table set, use FROM() or INTO()')
    end

    if self.action == 'select' then
        return self:run_select()
    elseif self.action == 'insert' then
        local row = self:run_insert()
        notify_change(self.table_name, 'insert', 1)
        return row
    elseif self.action == 'update' then
        local affected = self:run_update()
        notify_change(self.table_name, 'update', affected)
        return affected
    elseif self.action == 'delete' then
        local affected = self:run_delete()
        notify_change(self.table_name, 'delete', affected)
        return affected
    end

    error(('[ldb] unknown action "%s"'):format(tostring(self.action)))
end

--- @section Persistence

CreateThread(function()
    while true do
        Wait(config.save_interval)
        save_all(true)
    end
end)

AddEventHandler('onResourceStop', function(stopped_resource)
    if stopped_resource == resource_name then
        save_all()
    end
end)

AddEventHandler('txAdmin:events:serverShuttingDown', function()
    save_all()
end)

--- @section Public API

LDB = {}

--- Starts a SELECT.
--- @param fields? string[] fields to return, nil or { '*' } for all
--- @return Query
function LDB.SELECT(fields)
    local q = new_query('select')
    q.fields = fields
    return q
end

--- Starts an INSERT.
--- @return Query
function LDB.INSERT()
    return new_query('insert')
end

--- Starts an UPDATE.
--- @param table_name string
--- @return Query
function LDB.UPDATE(table_name)
    local q = new_query('update')
    q.table_name = table_name
    return q
end

--- Starts a DELETE.
--- @return Query
function LDB.DELETE()
    return new_query('delete')
end

--- Runs a query from a plain table, used by the export.
--- @param spec ldb_spec
--- @return table[]|table|integer
function LDB.EXECUTE(spec)
    local q = new_query(spec.action)
    q.table_name = spec.table_name
    q.fields = spec.fields
    q.where_clause = spec.where
    q.set_values = spec.set
    q.insert_values = spec.values
    q.order_field = spec.order_field
    q.order_direction = spec.order_direction or 'ASC'
    q.limit_count = spec.limit
    return q:EXEC()
end

--- Runs a callback after an INSERT, UPDATE or DELETE on a table.
--- @param table_name string table name, or '*' for every table
--- @param callback fun(table_name: string, action: 'insert'|'update'|'delete', affected: integer)
function LDB.ON_CHANGE(table_name, callback)
    change_listeners[table_name] = change_listeners[table_name] or {}
    change_listeners[table_name][#change_listeners[table_name] + 1] = callback
end

--- Saves all changed tables now.
function LDB.SAVE()
    save_all()
end

--- @section Exports

exports('ldb_execute', LDB.EXECUTE)
exports('ldb_on_change', LDB.ON_CHANGE)
exports('ldb_save', LDB.SAVE)

