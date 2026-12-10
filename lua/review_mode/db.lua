-- sqlite3 via its CLI: the plugin already does every byte of I/O through
-- spawned tools (git, gh, glab), so persistence does too — no Lua rock, no
-- FFI, and it runs headless in the fixtures. One process per call; a
-- multi-statement string carries a whole transaction.
local util = require("review_mode.util")
local core = require("review_mode.state")

local state = core.state

local M = {}

function M.available()
  return vim.fn.executable("sqlite3") == 1
end

--- A single-quoted SQL literal; ' is the only escape sqlite needs.
function M.esc(value)
  return "'" .. tostring(value):gsub("'", "''") .. "'"
end

-- Every call is a fresh connection, so every call arms busy_timeout: another
-- process mid-write then makes this one wait up to 5s instead of answering
-- SQLITE_BUSY. Combined with WAL (set once at open, it persists in the db
-- header) readers never block writers and writers never block readers.
-- .timeout is a shell command, not a pragma, so unlike PRAGMA busy_timeout it
-- arms the wait without echoing a row into stdout.
local BUSY = ".timeout 5000"

-- per-path: a db that opened and migrated this session need not be re-checked;
-- ensured_migrations remembers the list so a salvage can re-ensure
local ready, broken, warned = {}, {}, false
local ensured_migrations = {}

-- sqlite3 names a file it cannot read as a db with "not a database" or
-- "malformed"; "no such table" on a migrated path means the file was swapped
-- or deleted under us. Anything else (locked, disk full, a bad statement) is
-- a plain error the caller reports.
local function reopenable_error(err)
  return type(err) == "string"
    and (err:find("not a database") or err:find("malformed") or err:find("no such table")) ~= nil
end

-- A db can go bad after ensure vouched for it (another process swapped or
-- deleted the file). Retry once through ensure, which sets an unreadable file
-- aside and rebuilds. Only fires for an already-ready path, so ensure's own
-- calls (ready not yet set) can never recurse here.
local function salvage(path)
  if not ready[path] then
    return false
  end
  ready[path] = nil
  return M.ensure(path, ensured_migrations[path] or {})
end

--- Run statements; the return is util.system's (nil + err on failure).
function M.run(path, sql)
  local args = { "sqlite3", "-batch", "-cmd", BUSY, path, sql }
  local out, err = util.system(args, { raw = true })
  if not out and reopenable_error(err) and salvage(path) then
    out, err = util.system(args, { raw = true })
  end
  return out, err
end

--- SELECT rows as a list of tables via -json; nil + err on failure.
function M.query(path, sql)
  local args = { "sqlite3", "-batch", "-json", "-cmd", BUSY, path, sql }
  local out, err = util.system(args, { raw = true })
  if not out and reopenable_error(err) and salvage(path) then
    out, err = util.system(args, { raw = true })
  end
  if not out then
    return nil, err
  end
  local ok, decoded = pcall(vim.json.decode, out)
  if not ok or type(decoded) ~= "table" then
    return nil, "sqlite3 did not answer with json"
  end
  return decoded
end

--- The db's schema version (0 on a fresh db); nil when the file cannot be read.
function M.user_version(path)
  local rows = M.query(path, "PRAGMA user_version;")
  return rows and rows[1] and rows[1].user_version or nil
end

--- Versioned schema migrations: migrations[v] brings a v-1 database to v.
--- Each runs in its own transaction with the version bump, so a crash mid-way
--- leaves a known version, never a half-applied one. Returns true, or nil +
--- the migration that failed.
function M.migrate(path, migrations)
  local version = M.user_version(path)
  if not version then
    return nil, "could not read the schema version"
  end
  for v = version + 1, #migrations do
    local ok, err = M.run(path, string.format("BEGIN;\n%s\nPRAGMA user_version = %d;\nCOMMIT;", migrations[v], v))
    if not ok then
      return nil, string.format("migration to schema v%d failed: %s", v, tostring(err))
    end
  end
  return true
end

-- Open ----------------------------------------------------------------------

-- A generic JSON-blob table for stores that keep one document per key; both
-- the session store and the per-repo local-comment db carry it.
M.PAYLOAD_SCHEMA = [=[
CREATE TABLE IF NOT EXISTS payloads (
  review_key TEXT NOT NULL,
  kind TEXT NOT NULL,
  data TEXT NOT NULL,
  PRIMARY KEY (review_key, kind)
) WITHOUT ROWID;
]=]

-- Open ----------------------------------------------------------------------

--- Open a db: create its dir and file, WAL it, run pending migrations. A file
--- sqlite cannot open is set aside once (<path>.corrupt-<ts>), the same way a
--- corrupt json store was. Returns false when sqlite3 is missing or the db
--- cannot be brought up — callers degrade to session-only state. The second
--- return is true when the db was (re)created empty this call — a caller that
--- writes incrementally may want to seed it from memory once.
function M.ensure(path, migrations)
  if ready[path] then
    return true
  end
  if broken[path] then
    return false
  end
  if not M.available() then
    broken[path] = true
    if not warned then
      warned = true
      vim.notify("Review Mode: sqlite3 not found; persisted state lasts only for this session", vim.log.levels.WARN)
    end
    return false
  end

  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local existed = vim.uv.fs_stat(path) ~= nil
  local out, err = M.run(path, "PRAGMA journal_mode = WAL;")
  local recreated = false
  if not out and existed then
    local aside = path .. ".corrupt-" .. os.time()
    if vim.uv.fs_rename(path, aside) then
      vim.notify("Review Mode: could not open " .. path .. "; kept it as " .. aside, vim.log.levels.WARN)
      out, err = M.run(path, "PRAGMA journal_mode = WAL;")
      recreated = out ~= nil
    end
  end
  if not out then
    broken[path] = true
    vim.notify("Review Mode store: " .. tostring(err), vim.log.levels.WARN)
    return false
  end

  local migrated, merr = M.migrate(path, migrations)
  if not migrated then
    broken[path] = true
    vim.notify("Review Mode store: " .. tostring(merr), vim.log.levels.WARN)
    return false
  end

  ensured_migrations[path] = migrations
  ready[path] = true
  return true, recreated or not existed
end

-- The session store -----------------------------------------------------------
-- viewed.state_path is honored as before, but read as a base name: the db is
-- <base>.db and a legacy <base>.json is imported once, then renamed .migrated.
function M.store_paths()
  local base = state.config.viewed.state_path or vim.fs.joinpath(vim.fn.stdpath("state"), "review-mode-state")
  base = base:gsub("%.db$", ""):gsub("%.json$", "")
  return base .. ".db", base .. ".json"
end

-- Schema history for the session store. v1: viewed marks; v2: payloads. A
-- schema change is a new entry here; user_version in the db header records
-- where each store is, so old stores upgrade in place instead of drifting.
M.STORE_MIGRATIONS = {
  [1] = [=[
CREATE TABLE IF NOT EXISTS marks (
  review_key TEXT NOT NULL,
  kind TEXT NOT NULL,
  path TEXT NOT NULL,
  value INTEGER NOT NULL DEFAULT 1,
  PRIMARY KEY (review_key, kind, path)
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS hunk_marks (
  review_key TEXT NOT NULL,
  path TEXT NOT NULL,
  hunk_key TEXT NOT NULL,
  PRIMARY KEY (review_key, path, hunk_key)
) WITHOUT ROWID;
]=],
  [2] = M.PAYLOAD_SCHEMA,
}

function M.ensure_store()
  local path = M.store_paths()
  return M.ensure(path, M.STORE_MIGRATIONS)
end

-- Async writes ----------------------------------------------------------------
-- Marks persist on user actions that can come faster than a spawn takes, and
-- order matters: an older whole-entry write landing after a newer one would
-- resurrect deleted rows. A per-path FIFO with one write in flight keeps
-- every write landing in the order it was issued; two queued writes still
-- collapse to nothing more than their SQL, not their order being lost.
local write_queues = {}
local write_running = {}
-- set when an async write's salvage rebuilt the db; the next ensure caller
-- consumes it so it can seed the empty db once
local recreated_pending = {}

local function pump(path)
  local queue = write_queues[path]
  if write_running[path] or not queue or #queue == 0 then
    return
  end
  write_running[path] = true
  local sql = table.remove(queue, 1)
  util.system_async({ "sqlite3", "-batch", "-cmd", BUSY, path, sql }, { raw = true }, function(_, err)
    write_running[path] = false
    if err then
      -- an unreadable db gets the same aside+rebuild as a sync call; replay
      -- this write so the queue's order (and content) is preserved
      if reopenable_error(err) and salvage(path) then
        recreated_pending[path] = true
        table.insert(queue, 1, sql)
      else
        vim.notify("Review Mode store: " .. tostring(err), vim.log.levels.WARN)
      end
    end
    pump(path)
  end)
end

--- Append a write to the db's ordered async queue.
function M.enqueue(path, sql)
  write_queues[path] = write_queues[path] or {}
  table.insert(write_queues[path], sql)
  pump(path)
end

--- Block until the db's write queue is empty — teardown and fixture
--- boundaries, where the next reader must not outrun a write in flight.
function M.drain(path, timeout)
  return vim.wait(timeout or 5000, function()
    return not write_running[path] and #(write_queues[path] or {}) == 0
  end, 50)
end

--- True once if an async write's salvage rebuilt the db since the caller last
--- asked — the signal to seed the empty db from memory.
function M.pop_recreated(path)
  local pending = recreated_pending[path]
  recreated_pending[path] = nil
  return pending
end

-- Payloads --------------------------------------------------------------------

function M.payload_get(path, key, kind)
  local rows = M.query(
    path,
    string.format("SELECT data FROM payloads WHERE review_key = %s AND kind = %s;", M.esc(key), M.esc(kind))
  )
  return rows and rows[1] and rows[1].data or nil
end

--- data is the whole document (already-encoded json); nil deletes the row.
function M.payload_put(path, key, kind, data)
  if data == nil then
    return M.run(
      path,
      string.format("DELETE FROM payloads WHERE review_key = %s AND kind = %s;", M.esc(key), M.esc(kind))
    )
  end
  return M.run(
    path,
    string.format("INSERT OR REPLACE INTO payloads VALUES (%s, %s, %s);", M.esc(key), M.esc(kind), M.esc(data))
  )
end

return M
