# ldb

Single file, JSON based database for CFX Platforms (server side) with a chained `SELECT / FROM / WHERE` syntax. One JSON file per table, cached in memory, auto saved with verified writes and rolling backups.

**Good for:** settings, routing bucket config, safezones and world data, whitelists, shop and job configs, small tables staff edit.

**Not for:** big or fast growing tables, constantly changing player data, money or items you can't lose, multi server data, joins, secrets (use convars).

## Install

**Internal:** copy the inner `ldb/` folder (e.g. into `libs/`) or just `ldb.lua` into your resource and load it. Nothing else is needed.

```lua
server_script 'libs/ldb/ldb.lua'
```

**Standalone:** put the whole folder in your resources and `ensure ldb`, then use exports.

Create a `database/` folder in the resource that loads `ldb.lua`, otherwise files fall back to the resource root. 

**Never list it under `files {}`.**

## Usage

```lua
local rows = LDB.SELECT({ 'id', 'name' }):FROM('users'):WHERE({ job = 'police' }):ORDER_BY('id', 'DESC'):LIMIT(10):EXEC()
local user = LDB.INSERT():INTO('users'):VALUES({ name = 'john' }):EXEC() -- returns the row with its id
local count = LDB.UPDATE('users'):SET({ job = 'ems' }):WHERE({ id = 1 }):EXEC()
local count = LDB.DELETE():FROM('users'):WHERE({ id = 1 }):EXEC()
```

**Where:** `{ name = 'john' }`, `{ age = { '>', 18 } }` (`= != > < >= <= LIKE IN`), `{ name = { 'LIKE', 'jo%' } }`, `{ id = { 'IN', { 1, 2 } } }`, or `function(row) return true end`.

**Changes:** `LDB.ON_CHANGE('users', function(table_name, action, affected) end)` (`'*'` for all tables). Also broadcast as the `ldb:changed` server event.

**Saving:** automatic every 30s, on resource stop and txAdmin shutdown. `LDB.SAVE()` forces it.

## Exports

Plain tables instead of the chained syntax, since query objects can't cross resources.

```lua
exports.ldb:ldb_execute({ action = 'select', table_name = 'my_table', where = { id = 1 } })
-- optional select keys: fields, order_field, order_direction, limit
-- actions: select, insert (values), update (set), delete
exports.ldb:ldb_on_change('my_table', function(table_name, action, affected) end)
exports.ldb:ldb_save()
```

All resources share the same files, so prefix table names with your resource name.

## Config

Top of `ldb/ldb.lua`: `folder_path`, `table_folders` (per table folders), `file_prefix`, `save_interval`, `id_field`, `pretty_print`, `backup_count`, `backup_interval`.

## Notes

- Store rows as arrays with an `id` field, JSON turns numeric keys into strings.
- Store coordinates as `x`, `y`, `z` numbers and convert to `vector3` on load.
- Cache values you read often and refresh them with `ON_CHANGE`.
- A crash can lose up to `save_interval` of changes. Add `database/` to `.gitignore`.
- `demo.lua` shows settings, safezones, bucket config and the query syntax.
