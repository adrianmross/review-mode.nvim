-- sqlite3 via its CLI: the plugin already does every byte of I/O through
-- spawned tools (git, gh, glab), so persistence does too — no Lua rock, no
-- FFI, and it runs headless in the fixtures. One process per call; a
-- multi-statement string carries a whole transaction.
local util = require("review_mode.util")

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

--- Run statements; the return is util.system's (nil + err on failure).
function M.run(path, sql)
  return util.system({ "sqlite3", "-batch", "-cmd", BUSY, path, sql }, { raw = true })
end

--- SELECT rows as a list of tables via -json; nil + err on failure.
function M.query(path, sql)
  local out, err = util.system({ "sqlite3", "-batch", "-json", "-cmd", BUSY, path, sql }, { raw = true })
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

return M
